// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// Centralizes the contract for automated/screenshot launches that may exercise real preference
/// mutation paths in memory but must not write them to disk. Scripts set the explicit flag and use
/// an isolated bundle identifier; recognizing mutating hooks here is a second line of defense for
/// ad-hoc captures launched outside those scripts.
enum LaunchEnvironment {
    static let suppressPersistenceKey = "MONITORFLUX_SUPPRESS_PERSISTENCE"

    static func isUITest(_ environment: [String: String]) -> Bool {
        environment["MONITORFLUX_TEST"] == "1"
    }

    static func usesSafeMode(_ environment: [String: String]) -> Bool {
        isUITest(environment) || environment["MONITORFLUX_SAFE_MODE"] == "1"
    }

    private static let persistenceMutatingHooks = [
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
    ]

    static func suppressesPersistence(_ environment: [String: String]) -> Bool {
        isUITest(environment) || environment[suppressPersistenceKey] == "1"
            || persistenceMutatingHooks.contains { environment[$0] != nil }
    }
}
