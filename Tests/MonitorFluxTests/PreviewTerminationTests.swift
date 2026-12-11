// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import XCTest
@testable import MonitorFlux

@MainActor
final class PreviewTerminationTests: XCTestCase {
    func testQuitRestoresTheLiveValueFromAHeldPreview() {
        let sink = WriteSink()
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler, fakeDDCWrite: sink.write) { store in
            let display = configurePreview(store)
            store.previewHardwareSchedule(atMinute: 22 * 60)
            spin(until: { !scheduler.hasActiveCommand })
            XCTAssertEqual(sink.values, [80])

            let completion = QuitCompletion()
            XCTAssertTrue(store.prepareForTermination(restoringPreview: completion.record))
            XCTAssertEqual(completion.count, 0)
            spin(in: .modalPanel, until: { completion.count == 1 })

            XCTAssertEqual(sink.values, [80, 30])
            XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 30)
            XCTAssertNil(store.schedulePreviewMinute)
        }
    }

    func testQuitUsesTheLatestLiveValueAfterFocusLossAlreadyQueuedARestore() {
        let sink = WriteSink(holdPreview: true)
        withSafeAppStore(fakeDDCWrite: sink.write) { store in
            let display = configurePreview(store)
            store.previewHardwareSchedule(atMinute: 22 * 60)
            spin(until: { sink.values == [80] })
            store.clearSchedulePreview()
            store.setUnifiedBrightness(0.62, for: display)

            let completion = QuitCompletion()
            XCTAssertTrue(store.prepareForTermination(restoringPreview: completion.record))
            sink.release.signal()
            spin(in: .modalPanel, until: { completion.count == 1 })

            XCTAssertEqual(sink.values, [80, 62])
            XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 62)
        }
    }

    func testAcceptedRestoreDoesNotWriteAgainAtQuit() {
        let sink = WriteSink()
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler, fakeDDCWrite: sink.write) { store in
            _ = configurePreview(store)
            store.previewHardwareSchedule(atMinute: 22 * 60)
            spin(until: { !scheduler.hasActiveCommand })
            store.clearSchedulePreview()
            spin(until: { !scheduler.hasActiveCommand })

            XCTAssertFalse(store.prepareForTermination(restoringPreview: {
                XCTFail("an accepted restoration needs no deferred quit")
            }))
            XCTAssertEqual(sink.values, [80, 30])
        }
    }

    func testQuitRestoresPreviewContrastThroughItsOwnControl() {
        let sink = WriteSink(kind: .contrast)
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler, fakeDDCWrite: sink.write) { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            store.updateDisplayPreferences(for: display) { preferences in
                preferences.scheduleContrast = true
                preferences.dayContrast = 75
                preferences.sunsetContrast = 75
                preferences.nightContrast = 75
                preferences.hardwareContrast = 44
            }
            store.previewHardwareSchedule(atMinute: 22 * 60)
            spin(until: { !scheduler.hasActiveCommand })
            let completion = QuitCompletion()
            XCTAssertTrue(store.prepareForTermination(restoringPreview: completion.record))
            spin(in: .modalPanel, until: { completion.count == 1 })

            XCTAssertEqual(sink.values, [75, 44])
        }
    }

    func testQuitSkipsARouteMissingFromTheFreshInventory() {
        let sink = WriteSink()
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler, fakeDDCWrite: sink.write) { store in
            _ = configurePreview(store)
            store.previewHardwareSchedule(atMinute: 22 * 60)
            spin(until: { !scheduler.hasActiveCommand })
            unsetenv("MONITORFLUX_FAKE_DISPLAYS")
            let completion = QuitCompletion()
            XCTAssertTrue(store.prepareForTermination(restoringPreview: completion.record))
            XCTAssertEqual(completion.count, 0, "never reply synchronously from applicationShouldTerminate")
            spin(until: { completion.count == 1 })

            XCTAssertEqual(sink.values, [80])
        }
    }

    func testQuitDoesNotRestoreAPreviewThatWasOnlyQueued() {
        let sink = WriteSink()
        let scheduler = DDCWriteScheduler(interval: 0)
        let workerEntered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        withSafeAppStore(scheduler: scheduler, fakeDDCWrite: { kind, value, display in
            if kind == .contrast {
                workerEntered.signal()
                _ = release.wait(timeout: .now() + 3)
            } else {
                sink.write(kind, value, display)
            }
        }) { store in
            let display = configurePreview(store)
            store.setHardwareContrast(55, for: display)
            XCTAssertEqual(workerEntered.wait(timeout: .now() + 1), .success)
            store.previewHardwareSchedule(atMinute: 22 * 60)
            XCTAssertEqual(scheduler.pendingCount, 1)

            let completion = QuitCompletion()
            XCTAssertTrue(store.prepareForTermination(restoringPreview: completion.record))
            release.signal()
            spin(in: .modalPanel, until: { completion.count == 1 })

            XCTAssertTrue(sink.values.isEmpty)
        }
    }

    func testWakeNotificationRevokesPendingQuitRestorationInModalMode() {
        let sink = WriteSink(holdPreview: true)
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler, fakeDDCWrite: sink.write) { store in
            _ = configurePreview(store)
            store.previewHardwareSchedule(atMinute: 22 * 60)
            spin(until: { sink.values == [80] })
            let completion = QuitCompletion()
            XCTAssertTrue(store.prepareForTermination(restoringPreview: completion.record, previewRestoreTimeout: 3))

            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
            spin(in: .modalPanel, until: { completion.count == 1 })
            sink.release.signal()
            spin(until: { !scheduler.hasActiveCommand })
            XCTAssertEqual(sink.values, [80])
        }
    }

    func testQuitAbandonsRestorationOnTopologyChangeOrDeadline() {
        for topologyChange in [true, false] {
            let sink = WriteSink(holdPreview: true)
            let scheduler = DDCWriteScheduler(interval: 0)
            withSafeAppStore(scheduler: scheduler, fakeDDCWrite: sink.write) { store in
                _ = configurePreview(store)
                store.previewHardwareSchedule(atMinute: 22 * 60)
                spin(until: { sink.values == [80] })
                let completion = QuitCompletion()
                XCTAssertTrue(store.prepareForTermination(
                    restoringPreview: completion.record, previewRestoreTimeout: topologyChange ? 2 : 0.05
                ))
                if topologyChange {
                    store.scheduleDisplayRefresh()
                }
                spin(in: .modalPanel, until: { completion.count == 1 })
                sink.release.signal()
                spin(until: { !scheduler.hasActiveCommand })
                XCTAssertEqual(completion.count, 1)
                XCTAssertEqual(sink.values, [80])
            }
        }
    }

    private func configurePreview(_ store: AppStore) -> DisplayInfo {
        let display = store.displays.first { $0.key == "mock-display-0" }!
        store.updateDisplayPreferences(for: display) { preferences in
            preferences.dimmingMode = .hardware
            preferences.scheduleBrightness = true
            preferences.dayBrightness = 80
            preferences.sunsetBrightness = 80
            preferences.nightBrightness = 80
            preferences.hardwareBrightness = 30
        }
        return display
    }

    private func spin(
        in mode: RunLoop.Mode = .default, until condition: () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: mode, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(condition(), "condition not reached", file: file, line: line)
    }

    @MainActor
    private final class QuitCompletion {
        private(set) var count = 0
        func record() { count += 1 }
    }

    private final class WriteSink: @unchecked Sendable {
        let release = DispatchSemaphore(value: 0)
        private let kind: DDCControlKind
        private let holdPreview: Bool
        private let lock = NSLock()
        private var recorded: [Int] = []

        init(kind: DDCControlKind = .brightness, holdPreview: Bool = false) {
            self.kind = kind
            self.holdPreview = holdPreview
        }

        var values: [Int] { lock.withLock { recorded } }

        func write(_ kind: DDCControlKind, _ value: Int, _ display: DisplayInfo) {
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(display.key, "mock-display-0")
            XCTAssertEqual(kind, self.kind)
            lock.withLock { recorded.append(value) }
            if holdPreview, value == 80 {
                _ = release.wait(timeout: .now() + 3)
            }
        }
    }
}
