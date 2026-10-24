// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

final class LaunchEnvironmentTests: XCTestCase {
    func testUITestModeImpliesSafeModeAndSuppressedPersistence() {
        let environment = ["MONITORFLUX_TEST": "1", "MONITORFLUX_SAFE_MODE": "0"]
        XCTAssertTrue(LaunchEnvironment.isUITest(environment))
        XCTAssertTrue(LaunchEnvironment.usesSafeMode(environment))
        XCTAssertTrue(LaunchEnvironment.suppressesPersistence(environment))
    }

    func testOnlyExplicitUITestFlagEnablesTestPresentation() {
        for value in ["0", "", "true"] {
            XCTAssertFalse(LaunchEnvironment.isUITest(["MONITORFLUX_TEST": value]))
            XCTAssertFalse(LaunchEnvironment.usesSafeMode(["MONITORFLUX_TEST": value]))
        }
        XCTAssertFalse(LaunchEnvironment.isUITest(["MONITORFLUX_SAFE_MODE": "1"]))
        XCTAssertTrue(LaunchEnvironment.usesSafeMode(["MONITORFLUX_SAFE_MODE": "1"]))
    }

    func testExplicitContractSuppressesPersistence() {
        XCTAssertTrue(LaunchEnvironment.suppressesPersistence([
            LaunchEnvironment.suppressPersistenceKey: "1"
        ]))
        XCTAssertFalse(LaunchEnvironment.suppressesPersistence([
            LaunchEnvironment.suppressPersistenceKey: "0"
        ]))
    }

    func testAutomatedAndMutatingCaptureHooksSuppressPersistence() {
        for key in [
            "MONITORFLUX_ZOOM_STEP",
            "MONITORFLUX_FAKE_DISPLAYS",
            "MONITORFLUX_LOCATION_DEMO",
            "MONITORFLUX_DOCK_ON_AFTER",
            "MONITORFLUX_DOCK_OFF_AFTER",
            "MONITORFLUX_DISMISS_HINT_AFTER",
            "MONITORFLUX_SNAPSHOT",
            "MONITORFLUX_SHOW_ONBOARDING",
            "MONITORFLUX_SHORTCUT_WARNING_DEMO",
            "MONITORFLUX_APPEARANCE",
            "MONITORFLUX_LOCATION_RECOVERY_DEMO",
            "MONITORFLUX_CORRUPT_PREFERENCES_DEMO",
            "MONITORFLUX_POPUP_SCROLL_TO_LAST",
            "MONITORFLUX_NATIVE_BRIGHTNESS_FAILURE_DEMO",
            "MONITORFLUX_DDC_FAILURE_DEMO",
            "MONITORFLUX_HARDWARE_PREVIEW_DEMO",
        ] {
            XCTAssertTrue(
                LaunchEnvironment.suppressesPersistence([key: "fixture"]),
                "Expected \(key) to suppress persistence"
            )
        }
    }

    func testInteractiveSafeModeRemainsPersistent() {
        XCTAssertFalse(LaunchEnvironment.suppressesPersistence([
            "MONITORFLUX_SAFE_MODE": "1"
        ]))
    }
}
