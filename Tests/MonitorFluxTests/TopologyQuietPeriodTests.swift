// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import MonitorFlux

/// Records each requested topology quiet period and holds it until `fire(_:)`, so a test decides
/// exactly when each 400 ms / 1.5 s deadline elapses (inject via `withSafeAppStore`).
@MainActor
final class HeldRefreshSleeper {
    private(set) var requested: [Duration] = []
    private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]

    var sleep: @MainActor (Duration) async -> Void {
        { [unowned self] delay in
            let index = requested.count
            requested.append(delay)
            await withCheckedContinuation { waiting[index] = $0 }
        }
    }

    func fire(_ index: Int) { waiting.removeValue(forKey: index)?.resume() }
    func fireAll() { for index in waiting.keys.sorted() { fire(index) } }
}

/// F-02 (audit 2026-10-23): an explicit refresh must not open the topology barrier before an
/// outstanding wake (1.5 s) or hotplug (400 ms) quiet period has elapsed. The quiet-period sleep
/// is injected and held, so each deadline fires only when the test says so. The barrier
/// (`topologyIsSettling`) and the DDC route fence gate every hardware replay; one case also
/// counts fake LUT writes through the injected gamma service.
@MainActor
final class TopologyQuietPeriodTests: XCTestCase {
    private let probeToken = DDCConnectionToken(generation: 99, routingID: 7, effectiveID: 7, persistentKey: "probe")

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 2,
                      file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(condition(), "condition not reached", file: file, line: line)
    }

    /// Let any runnable main-actor work (a resumed refresh task) execute.
    private func drainMainQueue() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// While the barrier is held no route is valid, so any DDC submission is dropped before it
    /// can reach a backend.
    private func assertDDCFenced(_ scheduler: DDCWriteScheduler, file: StaticString = #filePath, line: UInt = #line) {
        scheduler.schedule(key: .init(connection: probeToken, control: "brightness"),
                           operation: { XCTFail("DDC entered during quiet period", file: file, line: line) },
                           completion: { _ in })
        XCTAssertEqual(scheduler.pendingCount, 0, file: file, line: line)
        XCTAssertFalse(scheduler.hasActiveCommand, file: file, line: line)
    }

    func testExplicitRefreshHonorsOutstandingWakeQuietPeriod() {
        let sleeper = HeldRefreshSleeper()
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler, displayRefreshSleep: sleeper.sleep) { store in
            store.scheduleDisplayRefresh(afterWake: true)
            spin(until: { sleeper.requested.count == 1 })
            XCTAssertEqual(sleeper.requested, [.milliseconds(1_500)])

            store.refreshDisplays()
            store.refreshDisplays()
            drainMainQueue()
            XCTAssertTrue(store.topologyIsSettling, "explicit refresh joins the pending wake pass")
            XCTAssertEqual(sleeper.requested.count, 1, "joining schedules no second pass")
            assertDDCFenced(scheduler)

            sleeper.fire(0)
            spin(until: { !store.topologyIsSettling })
            store.prepareForTermination()
        }
    }

    func testExplicitRefreshHonorsOutstandingHotplugQuietPeriod() {
        let sleeper = HeldRefreshSleeper()
        withSafeAppStore(displayRefreshSleep: sleeper.sleep) { store in
            store.scheduleDisplayRefresh()
            spin(until: { sleeper.requested.count == 1 })
            XCTAssertEqual(sleeper.requested, [.milliseconds(400)])
            store.refreshDisplays()
            drainMainQueue()
            XCTAssertTrue(store.topologyIsSettling)
            sleeper.fire(0)
            spin(until: { !store.topologyIsSettling })
            store.prepareForTermination()
        }
    }

    func testExplicitRefreshOutsideQuietPeriodCompletesPromptly() {
        let sleeper = HeldRefreshSleeper()
        withSafeAppStore(displayRefreshSleep: sleeper.sleep) { store in
            store.refreshDisplays()
            XCTAssertFalse(store.topologyIsSettling, "no pending quiet period: refresh settles synchronously")
            store.scheduleDisplayRefresh()
            spin(until: { sleeper.requested.count == 1 })
            sleeper.fire(0)
            spin(until: { !store.topologyIsSettling })
            // After the scheduled pass has run, the next explicit refresh is prompt again.
            store.refreshDisplays()
            XCTAssertFalse(store.topologyIsSettling)
            XCTAssertEqual(sleeper.requested.count, 1)
        }
    }

    func testSleepRevokesAnAlreadyScheduledRefreshAndBlocksNewRefreshes() {
        let sleeper = HeldRefreshSleeper()
        let scheduler = DDCWriteScheduler(interval: 0)
        let notifications = NSWorkspace.shared.notificationCenter
        withSafeAppStore(scheduler: scheduler, displayRefreshSleep: sleeper.sleep) { store in
            store.scheduleDisplayRefresh()
            spin(until: { sleeper.requested == [.milliseconds(400)] })
            notifications.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
            drainMainQueue()

            sleeper.fire(0)
            drainMainQueue()
            XCTAssertTrue(store.topologyIsSettling, "an old deadline must not reopen the barrier during sleep")
            store.refreshDisplays()
            store.scheduleDisplayRefresh()
            drainMainQueue()
            XCTAssertTrue(store.topologyIsSettling)
            XCTAssertEqual(sleeper.requested.count, 1)
            assertDDCFenced(scheduler)

            notifications.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            spin(until: { sleeper.requested.count == 2 })
            XCTAssertEqual(sleeper.requested.last, .milliseconds(1_500))
            sleeper.fire(1)
            spin(until: { !store.topologyIsSettling })
            store.prepareForTermination()
        }
    }

    func testSystemAndDisplaySleepEachRequireTheirWake() {
        let wakes: [Notification.Name] = [
            NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
        ]
        let notifications = NSWorkspace.shared.notificationCenter
        for firstWake in wakes {
            let sleeper = HeldRefreshSleeper()
            withSafeAppStore(displayRefreshSleep: sleeper.sleep) { store in
                notifications.post(name: NSWorkspace.willSleepNotification, object: nil)
                notifications.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                spin(until: { store.topologyIsSettling })

                notifications.post(name: firstWake, object: nil)
                store.refreshDisplays()
                drainMainQueue()
                XCTAssertTrue(store.topologyIsSettling)
                XCTAssertTrue(sleeper.requested.isEmpty)

                let finalWake = wakes.first { $0 != firstWake }!
                notifications.post(name: finalWake, object: nil)
                spin(until: { sleeper.requested == [.milliseconds(1_500)] })
                sleeper.fire(0)
                spin(until: { !store.topologyIsSettling })
                store.prepareForTermination()
            }
        }
    }

    func testExplicitRefreshDuringQuietPeriodStillWaitsForHeldDDCWork() {
        let sleeper = HeldRefreshSleeper()
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler, displayRefreshSleep: sleeper.sleep) { store in
            scheduler.replaceValidConnections([probeToken])
            let entered = expectation(description: "old backend entered")
            let gate = DispatchSemaphore(value: 0)
            scheduler.schedule(key: .init(connection: probeToken, control: "brightness"), operation: {
                entered.fulfill()
                gate.wait()
            }, completion: { _ in XCTFail("pre-topology completion must be ignored") })
            wait(for: [entered], timeout: 2)

            store.scheduleDisplayRefresh()
            store.refreshDisplays()
            spin(until: { sleeper.requested.count == 1 })
            sleeper.fire(0)
            drainMainQueue()
            XCTAssertTrue(store.topologyIsSettling, "deadline passed but the entered DDC call has not drained")
            gate.signal()
            spin(until: { !store.topologyIsSettling })
            store.prepareForTermination()
        }
    }

    func testOverlappingCallbacksExtendTheDeadlineForExplicitRefresh() {
        let sleeper = HeldRefreshSleeper()
        withSafeAppStore(displayRefreshSleep: sleeper.sleep) { store in
            store.scheduleDisplayRefresh(afterWake: true)
            store.scheduleDisplayRefresh()  // a hotplug callback during wake keeps the wake window
            store.refreshDisplays()
            spin(until: { sleeper.requested.count == 2 })
            XCTAssertEqual(sleeper.requested, [.milliseconds(1_500), .milliseconds(1_500)])

            sleeper.fire(0)
            drainMainQueue()
            XCTAssertTrue(store.topologyIsSettling, "the superseded deadline cannot settle")
            sleeper.fire(1)
            spin(until: { !store.topologyIsSettling })
            store.prepareForTermination()
        }
    }

    func testPreferenceReplacementDuringWakeQuietPeriodDoesNotOpenBarrier() {
        let sleeper = HeldRefreshSleeper()
        withSafeAppStore(displayRefreshSleep: sleeper.sleep) { store in
            store.scheduleDisplayRefresh(afterWake: true)
            store.resetAllSettingsToDefaults()
            spin(until: { sleeper.requested.count == 1 })
            drainMainQueue()
            XCTAssertTrue(store.topologyIsSettling)
            sleeper.fire(0)
            spin(until: { !store.topologyIsSettling })
            store.prepareForTermination()
        }
    }

    func testRefreshAfterTerminationNeverReopensBarrier() {
        let sleeper = HeldRefreshSleeper()
        withSafeAppStore(displayRefreshSleep: sleeper.sleep) { store in
            store.scheduleDisplayRefresh()
            store.refreshDisplays()
            spin(until: { sleeper.requested.count == 1 })
            store.prepareForTermination()
            store.refreshDisplays()
            sleeper.fire(0)
            drainMainQueue()
            store.refreshDisplays()
            XCTAssertTrue(store.topologyIsSettling, "termination is terminal for the barrier")
        }
    }

    func testNoGammaWriteBeforeWakeDeadlineEvenWithExplicitRefreshAndEdits() {
        final class CountingLUT {
            var writes = 0
            lazy var io = GammaTableIO(
                resetColorSync: {},
                read: { _ in GammaTables(red: [0, 0.4, 1], green: [0, 0.3, 1], blue: [0, 0.2, 1]) },
                write: { [unowned self] _, _ in writes += 1 },
                profileIdentifier: { _ in "stable" }
            )
        }
        let lut = CountingLUT()
        let sleeper = HeldRefreshSleeper()
        withSafeAppStore(gammaService: GammaTemperatureService(io: lut.io),
                         displayRefreshSleep: sleeper.sleep) { store in
            store.scheduleDisplayRefresh(afterWake: true)
            store.refreshDisplays()
            store.updateGlobalPreferences { $0.colorMode = .manual; $0.manualTemperature = 3500 }
            store.refreshDisplays()
            spin(until: { sleeper.requested.count == 1 })
            drainMainQueue()
            XCTAssertEqual(lut.writes, 0, "no gamma output before the wake deadline")

            sleeper.fire(0)
            spin(until: { !store.topologyIsSettling })
            XCTAssertGreaterThan(lut.writes, 0, "the settled pass applies the edited warmth")
            store.prepareForTermination()
        }
    }
}
