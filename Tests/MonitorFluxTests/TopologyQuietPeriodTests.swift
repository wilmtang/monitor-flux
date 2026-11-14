// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

/// F-02 (audit 2026-10-23): an explicit refresh must not open the topology barrier before an
/// outstanding wake (1.5 s) or hotplug (400 ms) quiet period has elapsed. Safe mode suppresses
/// the hardware writes themselves; the barrier (`topologyIsSettling`) and the DDC route fence
/// are what gate every gamma/DDC/backlight/shade replay, so those are asserted directly.
@MainActor
final class TopologyQuietPeriodTests: XCTestCase {
    private let probeToken = DDCConnectionToken(generation: 99, routingID: 7, effectiveID: 7, persistentKey: "probe")

    /// While the barrier is held no route is valid, so any DDC submission is dropped before it
    /// can reach a backend.
    private func assertDDCFenced(_ scheduler: DDCWriteScheduler, file: StaticString = #filePath, line: UInt = #line) {
        scheduler.schedule(key: .init(connection: probeToken, control: "brightness"),
                           operation: { XCTFail("DDC entered during quiet period", file: file, line: line) },
                           completion: { _ in })
        XCTAssertEqual(scheduler.pendingCount, 0, file: file, line: line)
        XCTAssertFalse(scheduler.hasActiveCommand, file: file, line: line)
    }

    private func check(after seconds: Double, _ body: @escaping @MainActor () -> Void) -> XCTestExpectation {
        let reached = expectation(description: "check at \(seconds)s")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated { body() }
            reached.fulfill()
        }
        return reached
    }

    func testExplicitRefreshHonorsOutstandingWakeQuietPeriod() {
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler) { store in
            store.scheduleDisplayRefresh(afterWake: true)
            store.refreshDisplays()
            XCTAssertTrue(store.topologyIsSettling, "explicit refresh must join the pending wake pass")
            assertDDCFenced(scheduler)
            let pastHotplugWindow = check(after: 0.7) {
                XCTAssertTrue(store.topologyIsSettling, "wake window is 1.5 s, not the 400 ms hotplug window")
                self.assertDDCFenced(scheduler)
                // A second explicit request in the window still joins the same pass.
                store.refreshDisplays()
                XCTAssertTrue(store.topologyIsSettling)
            }
            let pastWakeWindow = check(after: 1.9) {
                XCTAssertFalse(store.topologyIsSettling, "the pending pass settles once at its deadline")
            }
            wait(for: [pastHotplugWindow, pastWakeWindow], timeout: 4, enforceOrder: true)
            store.prepareForTermination()
        }
    }

    func testExplicitRefreshHonorsOutstandingHotplugQuietPeriod() {
        withSafeAppStore { store in
            store.scheduleDisplayRefresh()
            store.refreshDisplays()
            XCTAssertTrue(store.topologyIsSettling)
            let inside = check(after: 0.2) { XCTAssertTrue(store.topologyIsSettling) }
            let after = check(after: 0.75) { XCTAssertFalse(store.topologyIsSettling) }
            wait(for: [inside, after], timeout: 3, enforceOrder: true)
            store.prepareForTermination()
        }
    }

    func testExplicitRefreshOutsideQuietPeriodCompletesPromptly() {
        withSafeAppStore { store in
            store.refreshDisplays()
            XCTAssertFalse(store.topologyIsSettling, "no pending quiet period: refresh settles synchronously")
            store.scheduleDisplayRefresh()
            let settled = check(after: 0.75) { XCTAssertFalse(store.topologyIsSettling) }
            wait(for: [settled], timeout: 3)
            // After the scheduled pass has run, the next explicit refresh is prompt again.
            store.refreshDisplays()
            XCTAssertFalse(store.topologyIsSettling)
        }
    }

    func testExplicitRefreshDuringQuietPeriodStillWaitsForHeldDDCWork() {
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler) { store in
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
            let pastDeadline = check(after: 0.7) {
                XCTAssertTrue(store.topologyIsSettling, "deadline passed but the entered DDC call has not drained")
                gate.signal()
            }
            let drained = check(after: 1.0) {
                XCTAssertFalse(store.topologyIsSettling, "settles once DDC quiesces after the deadline")
            }
            wait(for: [pastDeadline, drained], timeout: 3, enforceOrder: true)
            store.prepareForTermination()
        }
    }

    func testOverlappingCallbacksExtendTheDeadlineForExplicitRefresh() {
        withSafeAppStore { store in
            store.scheduleDisplayRefresh()
            let extend = check(after: 0.3) {
                store.scheduleDisplayRefresh()
                store.refreshDisplays()
                XCTAssertTrue(store.topologyIsSettling)
            }
            // 0.55 s is past the first callback's deadline but inside the second one's.
            let inside = check(after: 0.55) { XCTAssertTrue(store.topologyIsSettling) }
            let after = check(after: 1.0) { XCTAssertFalse(store.topologyIsSettling) }
            wait(for: [extend, inside, after], timeout: 3, enforceOrder: true)
            store.prepareForTermination()
        }
    }

    func testPreferenceReplacementDuringWakeQuietPeriodDoesNotOpenBarrier() {
        withSafeAppStore { store in
            store.scheduleDisplayRefresh(afterWake: true)
            store.resetAllSettingsToDefaults()
            XCTAssertTrue(store.topologyIsSettling)
            let inside = check(after: 0.7) { XCTAssertTrue(store.topologyIsSettling) }
            let after = check(after: 1.9) { XCTAssertFalse(store.topologyIsSettling) }
            wait(for: [inside, after], timeout: 4, enforceOrder: true)
            store.prepareForTermination()
        }
    }

    func testRefreshAfterTerminationNeverReopensBarrier() {
        withSafeAppStore { store in
            store.scheduleDisplayRefresh()
            store.refreshDisplays()
            store.prepareForTermination()
            store.refreshDisplays()
            XCTAssertTrue(store.topologyIsSettling)
            let after = check(after: 0.75) {
                store.refreshDisplays()
                XCTAssertTrue(store.topologyIsSettling, "termination is terminal for the barrier")
            }
            wait(for: [after], timeout: 3)
        }
    }
}
