// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.
// Audit evidence for d22353a, not part of the normal SwiftPM test target.
// See ../codebase-audit-2026-10-23.md for isolated execution and proof limits.

import AppKit
import CoreGraphics
import Combine
import XCTest
@testable import MonitorFlux

// Characterization probes: these assert observed behavior, including defects, not desired fixes.
@MainActor
final class AuditRevalidationTests: XCTestCase {
    private let token = DDCConnectionToken(generation: 99, routingID: 7, effectiveID: 7, persistentKey: "probe")

    private func throttle(_ scheduler: DDCWriteScheduler) {
        scheduler.replaceValidConnections([token])
        let key = DDCWriteKey(connection: token, control: "brightness")
        let done = expectation(description: "first completed")
        scheduler.schedule(key: key, operation: {}, completion: { _ in done.fulfill() })
        wait(for: [done], timeout: 2)
        scheduler.schedule(key: key, operation: {}, completion: { _ in })
        XCTAssertFalse(scheduler.hasActiveCommand)
        XCTAssertEqual(scheduler.pendingCount, 1)
    }

    func testF01GenericIdleCallbackIsStrandedByInvalidation() {
        let scheduler = DDCWriteScheduler(interval: 10)
        throttle(scheduler)
        var oldIdle = false
        scheduler.whenIdle { oldIdle = true }
        scheduler.replaceValidConnections([])
        var newIdle = false
        scheduler.whenIdle { newIdle = true }
        XCTAssertFalse(oldIdle, "observed defect: old callback stranded even though scheduler is idle")
        XCTAssertTrue(newIdle)
    }

    func testF01AppStoreInvalidatesBeforeRegisteringIdleBarrier() {
        let scheduler = DDCWriteScheduler(interval: 10)
        withSafeAppStore(scheduler: scheduler) { store in
            throttle(scheduler)
            store.refreshDisplays()
            XCTAssertFalse(store.topologyIsSettling, "the claimed app deadlock does not reproduce")
            XCTAssertEqual(scheduler.pendingCount, 0)
        }
    }

    func testF02ExplicitRefreshBypassesWakeQuietPeriod() {
        withSafeAppStore { store in
            store.scheduleDisplayRefresh(afterWake: true)
            XCTAssertTrue(store.topologyIsSettling)
            store.refreshDisplays()
            XCTAssertFalse(store.topologyIsSettling, "explicit refresh releases barrier before 1.5 seconds")
            store.prepareForTermination()
        }
    }

    func testF02RepeatedDirectRefreshHonorsOnlyNewestRevision() {
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler) { store in
            scheduler.replaceValidConnections([token])
            let entered = expectation(description: "backend entered")
            let done = expectation(description: "callbacks drained")
            let gate = DispatchSemaphore(value: 0)
            scheduler.schedule(key: .init(connection: token, control: "brightness"), operation: {
                entered.fulfill(); gate.wait()
            }, completion: { _ in XCTFail("invalid completion") })
            wait(for: [entered], timeout: 2)
            store.refreshDisplays()
            scheduler.whenIdle { XCTAssertTrue(store.topologyIsSettling, "older closure cannot settle") }
            store.refreshDisplays()
            scheduler.whenIdle {
                XCTAssertFalse(store.topologyIsSettling, "newest closure settles")
                done.fulfill()
            }
            gate.signal()
            wait(for: [done], timeout: 2)
        }
    }

    func testF03NeutralApplyRetainsParkedRestoreButExplicitRestoreClearsIt() {
        for explicit in [false, true] {
            let fake = AuditGammaIO()
            let service = GammaTemperatureService(io: fake.io)
            let a = display(8, "a"), b = display(7, "b"), child = display(7, "b", master: 8)
            let warm = preferences([a, b])
            _ = service.apply(displays: [a, b], preferences: warm)
            _ = service.apply(displays: [a, child], preferences: warm)
            if explicit { service.restoreIfWritten(displays: [a, child]) }
            else { _ = service.apply(displays: [a, child], preferences: off) }
            fake.writes.removeAll()
            _ = service.apply(displays: [a, b], preferences: off)
            XCTAssertEqual(fake.writes, explicit ? [] : [b.id])
        }
    }

    func testF03NewSessionDropsFailedParkedRestore() {
        let fake = AuditGammaIO()
        let service = GammaTemperatureService(io: fake.io)
        let a = display(8, "a"), b = display(7, "b"), child = display(7, "b", master: 8)
        let warm = preferences([a, b])
        _ = service.apply(displays: [a, b], preferences: warm)
        _ = service.apply(displays: [a, child], preferences: warm)
        _ = service.apply(displays: [a, child], preferences: off)
        fake.failedIDs = [b.id]
        XCTAssertTrue(service.apply(displays: [a, b], preferences: off).contains("restore failed"))
        XCTAssertEqual(service.debugState.baselineCount, 1)
        var masterOnly = warm
        masterOnly.displayPreferences[b.key]?.colorEnabled = false
        _ = service.apply(displays: [a, b], preferences: masterOnly)
        XCTAssertEqual(fake.resets, 2)
        XCTAssertEqual(service.debugState.baselineCount, 1, "only A remains after reset; B's failed restore was discarded")
        fake.failedIDs = []
        fake.writes.removeAll()
        _ = service.apply(displays: [a, b], preferences: off)
        XCTAssertEqual(fake.writes, [a.id], "B is no longer retried; fake reset deliberately has no success guarantee")
    }

    func testF08SeedingPublishesLegacyGammaBeforeBuiltInNormalization() throws {
        try withSafeAppStore(backend: AuditBacklight()) { store in
            let builtIn = try XCTUnwrap(store.displays.first(where: \.isBuiltIn))
            store.updateGlobalPreferences { p in
                p.displayPreferences[builtIn.key]?.dimmingMode = .automatic
                p.displayPreferences[builtIn.key]?.gammaBrightness = 37
                p.displayPreferences["mock-display-0"] = nil
            }
            var values: [Int] = []
            let observation = store.$preferences.dropFirst().sink { p in
                values.append(p.displayPreferences[builtIn.key]!.gammaBrightness)
            }
            store.refreshDisplays()
            withExtendedLifetime(observation) {}
            XCTAssertEqual(values, [37, 100], "intermediate published color signature precedes normalization")
        }
    }

    func testF06InvalidStoredTimezoneSurvivesNormalization() {
        var p = AppPreferences.defaults
        p.locationTimeZoneID = "Invalid/Zone"
        XCTAssertEqual(p.normalized().locationTimeZoneID, "Invalid/Zone")
    }

    func testF07SupersededCorruptBytesRemainAfterResolvingCurrentIncident() throws {
        let suite = "MonitorFluxTests.Audit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("first invalid".utf8), forKey: PreferencesStore.preferencesKey)
        let first = try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)
        defaults.set(Data("second invalid".utf8), forKey: PreferencesStore.preferencesKey)
        let second = try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)
        PreferencesStore.resolveCorruptRecovery(identifier: second.identifier, defaults: defaults)
        XCTAssertEqual(defaults.data(forKey: "MonitorFlux.preferences.v1.corrupt.\(first.identifier)"), first.data)
        XCTAssertNil(defaults.data(forKey: "MonitorFlux.preferences.v1.corrupt.\(second.identifier)"))
    }

    private func display(_ id: CGDirectDisplayID, _ key: String, master: CGDirectDisplayID? = nil) -> DisplayInfo {
        DisplayInfo(id: id, name: key, persistentID: key, frameDescription: "test", isBuiltIn: false, mirrorMaster: master)
    }
    private var off: AppPreferences {
        var p = AppPreferences.defaults; p.colorMode = .off; return p
    }
    private func preferences(_ displays: [DisplayInfo]) -> AppPreferences {
        var p = AppPreferences.defaults
        p.colorMode = .manual; p.manualTemperature = 3500
        for d in displays { p.displayPreferences[d.key] = DisplayPreferences() }
        return p
    }
}

private final class AuditGammaIO {
    enum Failure: Error { case write }
    var writes: [CGDirectDisplayID] = []
    var failedIDs: Set<CGDirectDisplayID> = []
    var resets = 0
    lazy var io = GammaTableIO(
        resetColorSync: { [unowned self] in resets += 1 },
        read: { _ in GammaTables(red: [0, 0.4, 1], green: [0, 0.3, 1], blue: [0, 0.2, 1]) },
        write: { [unowned self] _, id in
            writes.append(id)
            if failedIDs.contains(id) { throw Failure.write }
        },
        profileIdentifier: { _ in "stable-profile" }
    )
}

private struct AuditBacklight: NativeBrightnessControlling {
    func canControl(_ display: CGDirectDisplayID) -> Bool { true }
    func brightness(of display: CGDirectDisplayID) -> Float? { 0.5 }
    func setBrightness(_ value: Float, for display: CGDirectDisplayID) -> Bool {
        XCTFail("safe-mode probe attempted backlight write"); return false
    }
}
