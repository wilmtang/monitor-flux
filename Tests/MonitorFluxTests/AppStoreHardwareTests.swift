// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import Combine
import CoreGraphics
import XCTest
@testable import MonitorFlux

@MainActor
final class AppStoreHardwareTests: XCTestCase {
    func testSuppressedPersistenceKeepsLoginItemChangesInMemory() throws {
        var changes: [Bool] = []
        try withSafeAppStore(loginItemWriter: { changes.append($0) }) { store in
            store.setStartAtLogin(true)
            XCTAssertTrue(store.preferences.startAtLogin)
            store.resetAllSettingsToDefaults()
            XCTAssertFalse(store.preferences.startAtLogin)

            var imported = AppPreferences.defaults
            imported.startAtLogin = true
            let applied = try store.importPreferences(from: PreferencesStore.exportData(imported))
            XCTAssertTrue(applied)
            XCTAssertTrue(store.preferences.startAtLogin)
            XCTAssertTrue(changes.isEmpty)
        }
    }

    func testLiveWarmthTimerAdvancesWithoutSavingPreferencesAndStopsForPreview() {
        withSafeAppStore { store in
            configureCurrentWarmthFade(store)
            let preferences = store.preferences
            let initial = store.currentTemperature
            let advanced = expectation(description: "warmth advances before the next minute tick")
            var didAdvance = false
            let changes = store.$currentTemperature.dropFirst().sink { temperature in
                if temperature != initial, !didAdvance {
                    didAdvance = true
                    advanced.fulfill()
                }
            }
            wait(for: [advanced], timeout: 3.5)
            changes.cancel()
            XCTAssertEqual(store.preferences, preferences, "automatic fades must never persist intermediate warmth")

            store.previewScheduleColor(atMinute: 12 * 60)
            let previewChanged = expectation(description: "held preview receives no live timer updates")
            previewChanged.isInverted = true
            let previewChanges = store.$currentTemperature.dropFirst().sink { _ in previewChanged.fulfill() }
            wait(for: [previewChanged], timeout: 2.5)
            previewChanges.cancel()
            XCTAssertEqual(store.schedulePreviewMinute, 12 * 60)
            store.clearSchedulePreview()
            store.prepareForTermination()
        }
    }

    func testTerminationCancelsPendingWarmthTimer() {
        withSafeAppStore { store in
            configureCurrentWarmthFade(store)
            let changed = expectation(description: "no warmth callbacks after termination")
            changed.isInverted = true
            let changes = store.$currentTemperature.dropFirst().sink { _ in changed.fulfill() }
            store.prepareForTermination()
            wait(for: [changed], timeout: 2.5)
            changes.cancel()
        }
    }

    private func configureCurrentWarmthFade(_ store: AppStore) {
        let now = Date()
        let calendar = Calendar.current
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        store.updateGlobalPreferences { p in
            p.colorMode = .clock
            p.scheduleSource = .manualTimes
            p.coolStartMinutes = (minute + 1440 - 600) % 1440
            p.sunsetStartMinutes = (minute + 1440 - 1) % 1440
            p.warmStartMinutes = (minute + 600) % 1440
            p.dayTemperature = 6500
            p.sunsetTemperature = 3100
            p.transitionMinutes = 45
        }
    }

    func testPreviewRestoresManualBrightnessAndContrastWithoutChangingScheduleTargets() {
        withSafeAppStore { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            store.updateDisplayPreferences(for: display) { p in
                p.dimmingMode = .hardware
                p.scheduleBrightness = true; p.scheduleContrast = true
                p.dayBrightness = 80; p.sunsetBrightness = 80; p.nightBrightness = 80
                p.dayContrast = 80; p.sunsetContrast = 80; p.nightContrast = 80
            }
            store.applyScheduledHardware()
            store.setUnifiedBrightness(0.3, for: display)
            store.setHardwareContrast(20, for: display)

            store.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
            store.clearSchedulePreview()
            store.applyScheduledHardware()

            XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 30)
            XCTAssertEqual(store.displayPreferences(for: display).hardwareContrast, 20)
            XCTAssertEqual(store.displayPreferences(for: display).dayBrightness, 80)
        }
    }

    func testPreviewRestoresExactHybridAndSoftwareComponentsRatherThanRoundedPosition() {
        withSafeAppStore { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            for mode in [DimmingMode.automatic, .software] {
                store.updateDisplayPreferences(for: display) { p in
                    p.dimmingMode = mode
                    p.scheduleBrightness = true
                    p.dayBrightness = 80; p.sunsetBrightness = 80; p.nightBrightness = 80
                    p.hardwareBrightness = 23; p.gammaBrightness = 33
                }
                store.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
                store.clearSchedulePreview()

                XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 23)
                XCTAssertEqual(store.displayPreferences(for: display).gammaBrightness, 33)
            }
        }
    }

    func testColorResetEndsPreviewWithoutRestoringOldDimming() {
        withSafeAppStore { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            for mode in [ColorMode.clock, .manual, .off] {
                store.updateGlobalPreferences { $0.colorMode = mode }
                store.updateDisplayPreferences(for: display) { p in
                    p.dimmingMode = .automatic
                    p.scheduleBrightness = true
                    p.gammaBrightness = 33
                    p.hardwareBrightness = 23
                }
                store.previewHardwareSchedule(atMinute: 22 * 60)
                store.disableColorAndRestore()

                let drained = expectation(description: "previously deferred preview restoration would run")
                DispatchQueue.main.async { drained.fulfill() }
                wait(for: [drained], timeout: 1)
                XCTAssertNil(store.schedulePreviewMinute)
                XCTAssertNil(store.currentTemperature)
                XCTAssertEqual(store.preferences.colorMode, .off)
                XCTAssertEqual(store.displayPreferences(for: display).gammaBrightness, 100)
                XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 23)
                XCTAssertTrue(store.displayPreferences(for: display).scheduleBrightness)
            }
        }
    }

    func testColorResetEndsPreviewWithAlreadyNeutralPreferences() {
        withSafeAppStore { store in
            store.updateGlobalPreferences { $0.colorMode = .off }
            let preferences = store.preferences
            store.previewHardwareSchedule(atMinute: 22 * 60)
            let previewMessage = store.colorMessage

            store.disableColorAndRestore()

            XCTAssertNil(store.schedulePreviewMinute)
            XCTAssertEqual(store.preferences, preferences)
            XCTAssertNotEqual(store.colorMessage, previewMessage)
        }
    }

    func testColorResetSupersedesAnAlreadyQueuedSoftwareRestore() {
        withSafeAppStore { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            store.updateGlobalPreferences { $0.colorMode = .clock }
            store.updateDisplayPreferences(for: display) { p in
                p.dimmingMode = .software
                p.scheduleBrightness = true
                p.gammaBrightness = 33
            }
            store.previewHardwareSchedule(atMinute: 22 * 60)
            store.updateGlobalPreferences { $0.colorMode = .manual }
            store.disableColorAndRestore()

            let drained = expectation(description: "deferred preview restoration has run")
            DispatchQueue.main.async { drained.fulfill() }
            wait(for: [drained], timeout: 1)
            XCTAssertEqual(store.displayPreferences(for: display).gammaBrightness, 100)
        }
    }

    func testInactivePhaseEditDuringPreviewKeepsTheHeldManualOverride() {
        withSafeAppStore { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            store.updateGlobalPreferences { $0.transitionMinutes = 0 }
            store.updateDisplayPreferences(for: display) { p in
                p.dimmingMode = .hardware
                p.scheduleBrightness = true
                p.dayBrightness = 80; p.sunsetBrightness = 80; p.nightBrightness = 80
            }
            store.applyScheduledHardware()
            store.setUnifiedBrightness(0.3, for: display)
            store.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
            let inactive: WritableKeyPath<DisplayPreferences, Int> =
                ColorSchedule.currentPhase(preferences: store.preferences) == .bedtime
                    ? \.dayBrightness : \.nightBrightness
            store.setScheduledTarget(40, keyPath: inactive, for: display)
            store.clearSchedulePreview()

            XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 30)
        }
    }

    func testManualAdjustmentEndsPreviewBeforeAcceptingTheNewValue() {
        withSafeAppStore { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            store.updateDisplayPreferences(for: display) { p in
                p.dimmingMode = .hardware; p.scheduleBrightness = true
            }
            store.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
            store.setUnifiedBrightness(0.37, for: display)
            store.clearSchedulePreview()

            XCTAssertNil(store.schedulePreviewMinute)
            XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 37)
        }
    }

    func testOptingIntoBlackDoesNotApplyAnOldBelowFloorValue() {
        withSafeAppStore { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            store.updateDisplayPreferences(for: display) { $0.gammaBrightness = 0 }

            store.setDimToBlack(true, for: display)

            XCTAssertTrue(store.displayPreferences(for: display).dimToBlack)
            XCTAssertEqual(store.displayPreferences(for: display).gammaBrightness, 15)
            store.setUnifiedBrightness(0, for: display)
            XCTAssertEqual(store.displayPreferences(for: display).gammaBrightness, 0)
        }
    }

    func testImportedScheduleDoesNotTakeOverVirtualDisplayBrightness() throws {
        try withSafeAppStore(mockDisplayCount: 3) { store in
            let virtual = try XCTUnwrap(store.displays.first { $0.key == "mock-display-2" })
            XCTAssertTrue(virtual.isVirtual)
            var imported = store.preferences
            var saved = store.displayPreferences(for: virtual)
            saved.gammaBrightness = 73
            saved.scheduleBrightness = true
            saved.dayBrightness = 41
            saved.sunsetBrightness = 41
            saved.nightBrightness = 41
            imported.displayPreferences[virtual.key] = saved
            _ = try store.importPreferences(from: PreferencesStore.exportData(imported))

            XCTAssertFalse(store.isBrightnessScheduled(virtual))
            XCTAssertEqual(store.unifiedBrightness(for: virtual), 0.73)
            XCTAssertTrue(store.displayPreferences(for: virtual).scheduleBrightness)
            store.setUnifiedBrightness(0.52, for: virtual)
            store.reapplySchedule(for: virtual, control: .brightness)
            XCTAssertEqual(store.unifiedBrightness(for: virtual), 0.52)
        }
    }

    func testFailedNativeReadKeepsLastKnownLevelAndExposesRecovery() {
        let backend = ReadTestBacklight()
        withSafeAppStore(backend: backend) { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            XCTAssertEqual(store.nativeBrightnessValue(for: display), 0.2, accuracy: 0.0001)
            backend.level = nil

            store.refreshNativeBrightness()

            XCTAssertEqual(store.nativeBrightnessValue(for: display), 0.2, accuracy: 0.0001)
            XCTAssertNotNil(store.nativeBrightnessFailures[display.id])
            backend.level = 0.7
            store.refreshNativeBrightness()
            XCTAssertEqual(store.nativeBrightnessValue(for: display), 0.7, accuracy: 0.0001)
            XCTAssertNil(store.nativeBrightnessFailures[display.id])
        }
    }

    func testFailedNativeReadNeverRetainsARecycledRoutesLevel() {
        let backend = ReadTestBacklight()
        withSafeAppStore(backend: backend) { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            let staleOwner = DisplayInfo(id: display.id, name: "Previous owner", persistentID: "previous-owner",
                                         frameDescription: "test", isBuiltIn: false)
            store.setNativeBrightness(0.9, for: staleOwner)
            backend.level = nil

            store.refreshNativeBrightness()

            XCTAssertNil(store.nativeBrightness[display.id])
            XCTAssertNotNil(store.nativeBrightnessFailures[display.id])
        }
    }

    func testPreviewStartedDuringBarrierIsDiscardedWhenRefreshEndsIt() {
        let sleeper = HeldRefreshSleeper()
        withSafeAppStore(displayRefreshSleep: sleeper.sleep) { store in
            let display = store.displays.first { $0.key == "mock-display-0" }!
            store.updateDisplayPreferences(for: display) { p in
                p.dimmingMode = .hardware
                p.scheduleBrightness = true
                p.dayBrightness = 80; p.sunsetBrightness = 80; p.nightBrightness = 80
            }
            store.applyScheduledHardware()
            store.setUnifiedBrightness(0.3, for: display)

            // A preview begun while the barrier is held captures live targets but writes nothing;
            // the refresh that ends it must discard that capture, not leave it for the next preview.
            store.scheduleDisplayRefresh()
            store.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
            store.refreshDisplays()
            XCTAssertNil(store.schedulePreviewMinute)
            // End the held 400 ms quiet period deterministically, then let the settled pass run.
            let deadline = Date().addingTimeInterval(2)
            while sleeper.requested.isEmpty, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertEqual(sleeper.requested, [.milliseconds(400)])
            sleeper.fireAll()
            while store.topologyIsSettling, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertFalse(store.topologyIsSettling)

            store.setUnifiedBrightness(0.5, for: display)
            store.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
            store.clearSchedulePreview()
            XCTAssertEqual(store.displayPreferences(for: display).hardwareBrightness, 50,
                           "the new preview restores the value live when it began, not a stale capture")
            store.prepareForTermination()
        }
    }

    func testTerminationInvalidatesDelayedTopologyReplay() {
        withSafeAppStore { store in
            store.scheduleDisplayRefresh()
            store.prepareForTermination()
            let drained = expectation(description: "delayed refresh cannot replay after termination")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                XCTAssertTrue(store.topologyIsSettling)
                drained.fulfill()
            }
            wait(for: [drained], timeout: 2)
        }
    }

    func testNewDisplayCallbackKeepsBarrierClosedWhenOldDDCBecomesIdle() {
        let scheduler = DDCWriteScheduler(interval: 0)
        withSafeAppStore(scheduler: scheduler) { store in
            let token = DDCConnectionToken(generation: 99, routingID: 7, effectiveID: 7, persistentKey: "test")
            scheduler.replaceValidConnections([token])
            let entered = expectation(description: "old backend entered")
            let oldDrained = expectation(description: "old backend drained")
            let newestSettled = expectation(description: "newest quiet period settled")
            let gate = DispatchSemaphore(value: 0)
            scheduler.schedule(key: .init(connection: token, control: "brightness"), operation: {
                entered.fulfill()
                gate.wait()
            }, completion: { _ in XCTFail("old topology completion must be ignored") })
            wait(for: [entered], timeout: 2)

            store.scheduleDisplayRefresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                XCTAssertTrue(store.topologyIsSettling)
                store.scheduleDisplayRefresh()
                scheduler.whenIdle {
                    XCTAssertTrue(store.topologyIsSettling, "old idle callback cannot release the new barrier")
                    oldDrained.fulfill()
                }
                gate.signal()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    XCTAssertFalse(store.topologyIsSettling)
                    newestSettled.fulfill()
                }
            }
            wait(for: [oldDrained, newestSettled], timeout: 3)
        }
    }
}

/// Exercise the real store integration with in-memory preferences and mock displays. Every
/// store remains in safe mode even after the temporary process environment is restored.
/// A `gammaService` passed here MUST be built with fake `GammaTableIO`: the store is allowed to
/// drive it in safe mode.
@MainActor
func withSafeAppStore(
    mockDisplayCount: Int = 2,
    backend: any NativeBrightnessControlling = UnavailableTestBacklight(),
    scheduler: DDCWriteScheduler? = nil,
    gammaService: GammaTemperatureService? = nil,
    gammaRestoreRetry: GammaRecoveryScheduler? = nil,
    displayRefreshSleep: (@MainActor (Duration) async -> Void)? = nil,
    placeIndexLoader: (@Sendable () -> PlaceIndex)? = nil,
    fakeDDCWrite: (@Sendable (DDCControlKind, Int, DisplayInfo) throws -> Void)? = nil,
    loginItemWriter: @escaping (Bool) -> Void = { _ in XCTFail("safe stores must never change login items") },
    _ body: (AppStore) throws -> Void
) rethrows {
    _ = NSApplication.shared
    let overrides = ["MONITORFLUX_SAFE_MODE": "1", "MONITORFLUX_SUPPRESS_PERSISTENCE": "1",
                     "MONITORFLUX_FAKE_DISPLAYS": String(mockDisplayCount)]
    let previous = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("MONITORFLUX_") }
    for key in previous.keys { unsetenv(key) }
    for (key, value) in overrides { setenv(key, value, 1) }
    let defaults = UserDefaults.standard
    let previousArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    var preferences = AppPreferences.defaults
    preferences.colorMode = .off
    preferences.keyboardControlEnabled = false
    preferences.followBuiltInBrightness = false
    defaults.setVolatileDomain(
        [PreferencesStore.preferencesKey: try! JSONEncoder().encode(preferences)],
        forName: UserDefaults.argumentDomain
    )
    defer {
        defaults.setVolatileDomain(previousArguments, forName: UserDefaults.argumentDomain)
        for key in overrides.keys { unsetenv(key) }
        for (key, value) in previous { setenv(key, value, 1) }
    }
    // Non-throwing in this helper's signature so `rethrows` stays tied to `body`.
    var refreshSleep: (@MainActor (Duration) async throws -> Void)?
    if let displayRefreshSleep {
        refreshSleep = { duration in await displayRefreshSleep(duration) }
    }
    try body(AppStore(nativeBrightnessBackend: backend, ddcWriteScheduler: scheduler,
                      gammaService: gammaService, gammaRestoreRetry: gammaRestoreRetry,
                      allowsSafeModeGammaIO: gammaService != nil,
                      displayRefreshSleep: refreshSleep, placeIndexLoader: placeIndexLoader,
                      fakeDDCWrite: fakeDDCWrite, loginItemWriter: loginItemWriter))
}

struct UnavailableTestBacklight: NativeBrightnessControlling {
    func canControl(_ display: CGDirectDisplayID) -> Bool { false }
    func brightness(of display: CGDirectDisplayID) -> Float? { nil }
    func setBrightness(_ value: Float, for display: CGDirectDisplayID) -> Bool {
        XCTFail("safe-mode test attempted a backlight write")
        return false
    }
}

private final class ReadTestBacklight: NativeBrightnessControlling, @unchecked Sendable {
    var level: Float? = 0.2
    func canControl(_ display: CGDirectDisplayID) -> Bool { true }
    func brightness(of display: CGDirectDisplayID) -> Float? { level }
    func setBrightness(_ value: Float, for display: CGDirectDisplayID) -> Bool {
        XCTFail("safe-mode test attempted a backlight write")
        return false
    }
}
