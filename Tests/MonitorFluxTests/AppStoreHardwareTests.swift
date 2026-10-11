// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import CoreGraphics
import XCTest
@testable import MonitorFlux

@MainActor
final class AppStoreHardwareTests: XCTestCase {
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
@MainActor
func withSafeAppStore(
    backend: any NativeBrightnessControlling = UnavailableTestBacklight(),
    scheduler: DDCWriteScheduler? = nil,
    _ body: (AppStore) throws -> Void
) rethrows {
    _ = NSApplication.shared
    let overrides = ["MONITORFLUX_SAFE_MODE": "1", "MONITORFLUX_SUPPRESS_PERSISTENCE": "1",
                     "MONITORFLUX_FAKE_DISPLAYS": "2"]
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
    try body(AppStore(nativeBrightnessBackend: backend, ddcWriteScheduler: scheduler))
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
