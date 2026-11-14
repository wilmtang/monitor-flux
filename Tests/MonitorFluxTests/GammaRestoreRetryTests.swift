// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation
import XCTest
@testable import MonitorFlux

/// F-05 (audit 2026-10-23): a failed restore after output turns neutral gets a prompt, bounded
/// retry. The store runs in safe mode with an injected gamma service whose LUT I/O is fake, and
/// an injected recovery clock, so no real gamma, DDC, or backlight is touched.
@MainActor
final class GammaRestoreRetryTests: XCTestCase {
    private final class FakeLUT {
        var failWrites = false
        var writes: [CGDirectDisplayID] = []
        var resets = 0
        var profiles: [CGDirectDisplayID: String] = [:]
        lazy var io = GammaTableIO(
            resetColorSync: { [unowned self] in resets += 1 },
            read: { _ in GammaTables(red: [0, 0.4, 1], green: [0, 0.3, 1], blue: [0, 0.2, 1]) },
            write: { [unowned self] _, id in
                writes.append(id)
                if failWrites { throw GammaTemperatureError.coreGraphicsFailure(-1) }
            },
            profileIdentifier: { [unowned self] id in profiles[id, default: "stable"] }
        )
    }

    /// Recovery clock whose sleeps either complete instantly (advancing `now`) or are held
    /// until the test resumes them.
    @MainActor
    private final class RecoveryClock {
        var now = ContinuousClock.now
        var sleeps = 0
        var hold = false
        var held: [CheckedContinuation<Void, Never>] = []
        var onSleep: ((Int) -> Void)?

        private(set) var scheduler: GammaRecoveryScheduler!

        init() {
            scheduler = GammaRecoveryScheduler(
                interval: .milliseconds(500),
                window: .seconds(10),
                sleep: { [unowned self] delay in
                    sleeps += 1
                    onSleep?(sleeps)
                    if hold {
                        await withCheckedContinuation { held.append($0) }
                    }
                    now = now.advanced(by: delay)
                    await Task.yield()
                },
                now: { [unowned self] in now }
            )
        }

        func resumeHeld() {
            let pending = held
            held.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private func spin(_ seconds: TimeInterval) {
        let done = expectation(description: "spin")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 2)
    }

    private func warmThenFailingOff(_ store: AppStore, _ fake: FakeLUT) {
        store.updateGlobalPreferences { $0.colorMode = .manual; $0.manualTemperature = 3500 }
        XCTAssertFalse(fake.writes.isEmpty, "fixture must actually adjust some displays")
        fake.failWrites = true
        fake.writes.removeAll()
        store.updateGlobalPreferences { $0.colorMode = .off }
        XCTAssertTrue(store.colorMessage.contains("restore failed"), "no false success")
    }

    func testFailedRestoreAfterOffRetriesUntilSuccessWithoutTopologyEvent() {
        let fake = FakeLUT(), clock = RecoveryClock()
        let service = GammaTemperatureService(io: fake.io)
        withSafeAppStore(gammaService: service, gammaRestoreRetry: clock.scheduler) { store in
            let succeeded = expectation(description: "third retry succeeds")
            clock.onSleep = { count in
                if count == 3 { fake.failWrites = false; succeeded.fulfill() }
            }
            warmThenFailingOff(store, fake)
            XCTAssertFalse(service.pendingRestoreOwners.isEmpty)
            wait(for: [succeeded], timeout: 2)
            spin(0.3)

            XCTAssertEqual(clock.sleeps, 3, "success ends the episode")
            XCTAssertTrue(service.pendingRestoreOwners.isEmpty)
            XCTAssertEqual(store.colorMessage, "Off")
            XCTAssertEqual(fake.resets, 1, "retries never issue another global reset")
            store.prepareForTermination()
        }
    }

    func testRepeatedFailuresExpireAtFixedDeadlineAndExplicitRetryRearms() {
        let fake = FakeLUT(), clock = RecoveryClock()
        let service = GammaTemperatureService(io: fake.io)
        withSafeAppStore(gammaService: service, gammaRestoreRetry: clock.scheduler) { store in
            let expired = expectation(description: "window spent")
            clock.onSleep = { if $0 == 20 { expired.fulfill() } }
            warmThenFailingOff(store, fake)
            wait(for: [expired], timeout: 3)
            spin(0.3)
            XCTAssertEqual(clock.sleeps, 20, "10 s window at 500 ms, then it stops")

            // Later reconciles (the minute timer, a clock change) must not restart the window.
            NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
            spin(0.3)
            XCTAssertEqual(clock.sleeps, 20)
            XCTAssertTrue(store.colorMessage.contains("restore failed"))

            // Pressing "Turn off warmth & reset colors" again is an explicit retry: one attempt
            // now plus one fresh bounded window, even though preferences are already neutral.
            let writesBefore = fake.writes.count
            let rearmed = expectation(description: "explicit retry window spent")
            clock.onSleep = { if $0 == 40 { rearmed.fulfill() } }
            store.disableColorAndRestore()
            XCTAssertGreaterThan(fake.writes.count, writesBefore, "explicit retry attempts immediately")
            wait(for: [rearmed], timeout: 3)
            spin(0.3)
            XCTAssertEqual(clock.sleeps, 40)

            fake.failWrites = false
            store.disableColorAndRestore()
            XCTAssertEqual(store.colorMessage, "Off")
            XCTAssertTrue(service.pendingRestoreOwners.isEmpty)
            spin(0.2)
            XCTAssertEqual(clock.sleeps, 40, "nothing owed: no episode")
            store.prepareForTermination()
        }
    }

    func testHealthyActiveOutputIsNotAPendingRestore() {
        let fake = FakeLUT(), clock = RecoveryClock()
        let service = GammaTemperatureService(io: fake.io)
        withSafeAppStore(gammaService: service, gammaRestoreRetry: clock.scheduler) { store in
            store.updateGlobalPreferences { $0.colorMode = .manual; $0.manualTemperature = 3500 }
            XCTAssertTrue(service.pendingRestoreOwners.isEmpty, "active baselines are not owed restores")
            store.disableColorAndRestore()
            store.disableColorAndRestore()
            spin(0.3)
            XCTAssertEqual(clock.sleeps, 0)
            XCTAssertEqual(store.colorMessage, "Off")
        }
    }

    func testTopologyChangeAndTerminationCancelTheEpisode() {
        let fake = FakeLUT(), clock = RecoveryClock()
        clock.hold = true
        let service = GammaTemperatureService(io: fake.io)
        withSafeAppStore(gammaService: service, gammaRestoreRetry: clock.scheduler) { store in
            let sleeping = expectation(description: "episode sleeping")
            clock.onSleep = { if $0 == 1 { sleeping.fulfill() } }
            warmThenFailingOff(store, fake)
            wait(for: [sleeping], timeout: 2)

            let writes = fake.writes.count
            store.scheduleDisplayRefresh()
            clock.resumeHeld()
            spin(0.1)
            XCTAssertEqual(fake.writes.count, writes, "a canceled episode never checks the old topology")

            // The settled reconcile retries once and arms one fresh window for the surviving owner.
            let rearmed = expectation(description: "fresh episode after settle")
            clock.onSleep = { if $0 == 2 { rearmed.fulfill() } }
            wait(for: [rearmed], timeout: 2)
            XCTAssertGreaterThan(fake.writes.count, writes)

            let beforeTermination = fake.writes.count
            store.prepareForTermination()
            clock.resumeHeld()
            spin(0.1)
            XCTAssertEqual(fake.writes.count, beforeTermination, "termination cancels the episode")
        }
    }

    func testRetryRebindsOwnershipAndNeverWritesAReplacedProfilesBaseline() {
        let fake = FakeLUT(), clock = RecoveryClock()
        clock.hold = true
        let service = GammaTemperatureService(io: fake.io)
        withSafeAppStore(gammaService: service, gammaRestoreRetry: clock.scheduler) { store in
            let sleeping = expectation(description: "episode sleeping")
            clock.onSleep = { if $0 == 1 { sleeping.fulfill() } }
            warmThenFailingOff(store, fake)
            wait(for: [sleeping], timeout: 2)

            for display in store.displays { fake.profiles[display.id] = "replaced" }
            fake.failWrites = false
            fake.writes.removeAll()
            clock.resumeHeld()
            spin(0.2)

            XCTAssertTrue(fake.writes.isEmpty, "old-profile baselines are fenced, not restored")
            XCTAssertTrue(service.pendingRestoreOwners.isEmpty)
            XCTAssertEqual(clock.sleeps, 1, "nothing owed after the rebind: the episode ends")
            store.prepareForTermination()
        }
    }
}
