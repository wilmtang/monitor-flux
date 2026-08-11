// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

final class PreferencesMigrationTests: XCTestCase {
    func testDisplayPreferencesDecodeLegacyHardwareKeys() throws {
        let json = """
        {
          "colorEnabled": true,
          "ddcDisplayIndex": 2,
          "brightness": 42,
          "contrast": 63
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(DisplayPreferences.self, from: json)

        XCTAssertEqual(preferences.hardwareBrightness, 42)
        XCTAssertEqual(preferences.hardwareContrast, 63)
        XCTAssertEqual(preferences.gammaBrightness, 100)
    }

    func testAppPreferencesDecodeKeepsModeWhenNoLegacyGamma() throws {
        let json = """
        {
          "colorMode": "clock",
          "dayTemperature": 6400,
          "nightTemperature": 3300
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(AppPreferences.self, from: json)

        // No legacy `gammaEnabled` key → mode is left exactly as stored.
        XCTAssertEqual(preferences.colorMode, .clock)
        XCTAssertEqual(preferences.dayTemperature, 6400)
        XCTAssertEqual(preferences.nightTemperature, 3300)
    }

    func testLegacyGammaDisabledMigratesToOff() throws {
        // The old warmth master (`gammaEnabled`) is gone; a stored `false` folds into Off so an
        // upgrading user who had warmth suppressed stays suppressed, whatever their mode was.
        let json = """
        {
          "gammaEnabled": false,
          "colorMode": "clock"
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(AppPreferences.self, from: json)

        XCTAssertEqual(preferences.colorMode, .off)
    }

    func testLegacyGammaEnabledLeavesModeAlone() throws {
        let json = """
        {
          "gammaEnabled": true,
          "colorMode": "manual"
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(AppPreferences.self, from: json)

        XCTAssertEqual(preferences.colorMode, .manual)
    }

    func testAppPreferencesDecodeAddsSunsetDefaults() throws {
        // Legacy payloads predate the three-phase model and omit the sunset keys.
        let json = """
        {
          "colorMode": "clock",
          "dayTemperature": 6400,
          "nightTemperature": 3000
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(AppPreferences.self, from: json)

        XCTAssertEqual(preferences.sunsetTemperature, 3400)
        XCTAssertEqual(preferences.sunsetStartMinutes, 20 * 60)
        XCTAssertEqual(preferences.nightTemperature, 3000)
    }

    func testAppPreferencesDecodeAddsFollowSunsetDefaults() throws {
        // Payloads from before the f.lux-style Follow-sunset model omit both new keys; they
        // must land on f.lux's values (9 h lead, sunrise mornings), and an out-of-range
        // stored lead must clamp instead of resolving a nonsense day.
        let legacy = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.bedtimeLeadMinutes, 9 * 60)
        XCTAssertEqual(legacy.morningStart, .sunrise)

        let clamped = try JSONDecoder().decode(
            AppPreferences.self,
            from: Data(#"{"bedtimeLeadMinutes": 8000, "morningStart": "wakeTime"}"#.utf8)
        )
        XCTAssertEqual(clamped.bedtimeLeadMinutes, ControlRanges.bedtimeLeadMinutes.upperBound)
        XCTAssertEqual(clamped.morningStart, .wakeTime)
    }

    func testNewPreferencesDefaultsAreBackwardCompatible() throws {
        // Older payloads omit the volume / keyboard-control / dock fields entirely.
        let displayPreferences = try JSONDecoder().decode(DisplayPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(displayPreferences.hardwareVolume, 50)

        let appPreferences = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        XCTAssertFalse(appPreferences.keyboardControlEnabled)
        XCTAssertFalse(appPreferences.followBuiltInBrightness)
        XCTAssertFalse(appPreferences.syncContrastAcrossDisplays)
        // Show in Dock defaults OFF — a menu-bar-first app is an accessory by default, and
        // payloads saved before the field existed keep their no-Dock-icon behavior on upgrade.
        XCTAssertFalse(appPreferences.showInDock)
        XCTAssertFalse(appPreferences.fineAdjustmentsEnabled)
        XCTAssertFalse(appPreferences.hideNoExternalsHint)
        XCTAssertEqual(appPreferences.scheduleSource, .manualTimes)
        XCTAssertEqual(appPreferences.fontSizeStep, AppPreferences.defaultFontSizeStep)
        XCTAssertEqual(appPreferences.popupBackdropOpacity, AppPreferences.defaultPopupBackdropOpacity)
    }

    func testMediaBindingsSavedBeforeOptionExistedStillDecode() throws {
        // Media bindings persisted before the `option` field must decode with option = false.
        // A synthesized decoder would throw on the missing key — and because `decodeHotkeys`
        // falls back to the legacy format on any error, that would silently wipe every custom
        // shortcut the user recorded.
        let json = """
        {
          "hotkeys": {
            "contrastUp": {"media": {"_0": {"keyCode": 2, "control": true, "shift": false, "command": false}}}
          }
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(AppPreferences.self, from: json)

        XCTAssertEqual(
            preferences.hotkeys["contrastUp"],
            .media(MediaKeyShortcut(keyCode: MediaKey.brightnessUp, control: true))
        )
        XCTAssertEqual(preferences.hotkeys["contrastUp"]?.asMedia?.option, false)
    }

    func testOptionMediaBindingAndSyncSettingsRoundTrip() throws {
        var prefs = AppPreferences()
        prefs.fineAdjustmentsEnabled = true
        prefs.followBuiltInBrightness = true
        prefs.syncContrastAcrossDisplays = true
        prefs.hotkeys["brightnessUpFine"] = .media(
            MediaKeyShortcut(keyCode: MediaKey.brightnessUp, shift: true, option: true)
        )

        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: data)

        XCTAssertTrue(decoded.fineAdjustmentsEnabled)
        XCTAssertTrue(decoded.followBuiltInBrightness)
        XCTAssertTrue(decoded.syncContrastAcrossDisplays)
        XCTAssertEqual(
            decoded.hotkeys["brightnessUpFine"],
            .media(MediaKeyShortcut(keyCode: MediaKey.brightnessUp, shift: true, option: true))
        )
    }

    func testLegacySoftwareDimmingOptInSeedsAutomaticMode() throws {
        // Pre-dimming-mode payloads gated software dimming behind `gammaControlsEnabled`.
        // An explicit true (non-DDC panels, or hand-enabled) becomes Automatic, keeping the
        // stored software-brightness value live.
        let json = """
        {
          "gammaControlsEnabled": true,
          "gammaBrightness": 80
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(DisplayPreferences.self, from: json)

        XCTAssertEqual(preferences.dimmingMode, .automatic)
        XCTAssertEqual(preferences.gammaBrightness, 80)
    }

    func testLegacyDisabledSoftwareDimmingResetsStaleGammaValue() throws {
        // With the gate gone the value is the state: a sub-100 gamma that sat inert behind
        // `gammaControlsEnabled: false` must not start dimming the screen on upgrade. The
        // mode stays unset so the per-display-kind default applies.
        let json = """
        {
          "gammaControlsEnabled": false,
          "gammaBrightness": 60
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(DisplayPreferences.self, from: json)

        XCTAssertNil(preferences.dimmingMode)
        XCTAssertEqual(preferences.gammaBrightness, 100)
    }

    func testExplicitDimmingModeWinsOverLegacyGate() throws {
        let json = """
        {
          "dimmingMode": "hardware",
          "gammaControlsEnabled": true,
          "gammaBrightness": 80
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(DisplayPreferences.self, from: json)

        XCTAssertEqual(preferences.dimmingMode, .hardware)
        XCTAssertEqual(preferences.gammaBrightness, 80)
    }

    func testDimmingModeDefaultsUnsetAndRoundTrips() throws {
        // Fresh payloads carry neither key: the mode stays unset (resolved per display kind)
        // and the floor stays at the safety default.
        let empty = try JSONDecoder().decode(DisplayPreferences.self, from: Data("{}".utf8))
        XCTAssertNil(empty.dimmingMode)
        XCTAssertFalse(empty.dimToBlack)

        var preferences = DisplayPreferences()
        preferences.dimmingMode = .software
        preferences.dimToBlack = true

        let data = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(DisplayPreferences.self, from: data)
        XCTAssertEqual(decoded.dimmingMode, .software)
        XCTAssertTrue(decoded.dimToBlack)

        // The legacy gate is decode-only — new payloads must not re-encode it.
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(keys["gammaControlsEnabled"])
    }

    func testDimmingModeResolutionIsBinaryOnTheBuiltIn() {
        // Externals: unset defaults to Automatic (hybrid); explicit choices stick.
        XCTAssertEqual(DimmingMode.resolved(nil, isBuiltIn: false), .automatic)
        XCTAssertEqual(DimmingMode.resolved(.hardware, isBuiltIn: false), .hardware)
        XCTAssertEqual(DimmingMode.resolved(.software, isBuiltIn: false), .software)
        XCTAssertEqual(DimmingMode.resolved(.automatic, isBuiltIn: false), .automatic)

        // Built-in: defaults to its real backlight. Only an explicit .software choice (the
        // Advanced toggle) dims in software; unset, .hardware, and a legacy-migrated .automatic
        // (from the old gammaControlsEnabled gate, which couldn't see the display kind) all
        // resolve to hardware — the built-in never silently starts in software. Never hybrid.
        XCTAssertEqual(DimmingMode.resolved(nil, isBuiltIn: true), .hardware)
        XCTAssertEqual(DimmingMode.resolved(.hardware, isBuiltIn: true), .hardware)
        XCTAssertEqual(DimmingMode.resolved(.software, isBuiltIn: true), .software)
        XCTAssertEqual(DimmingMode.resolved(.automatic, isBuiltIn: true), .hardware)
    }

    func testLegacyGammaGateOnBuiltInResolvesToHardware() throws {
        // The bug this guards: an old build seeded `gammaControlsEnabled: true` on the built-in
        // (it has no DDC path), which the decoder migrates to `.automatic`. Resolved for the
        // built-in that must land on hardware — the backlight — not software dimming.
        let json = Data("""
        {
          "gammaControlsEnabled": true
        }
        """.utf8)

        let preferences = try JSONDecoder().decode(DisplayPreferences.self, from: json)
        XCTAssertEqual(preferences.dimmingMode, .automatic)
        XCTAssertEqual(DimmingMode.resolved(preferences.dimmingMode, isBuiltIn: true), .hardware)
        // An external with the same legacy gate still gets hybrid.
        XCTAssertEqual(DimmingMode.resolved(preferences.dimmingMode, isBuiltIn: false), .automatic)
    }

    func testDisplayPreferencesClampDecodedValues() throws {
        // The stale `gammaContrast` key (software contrast was removed) must simply be ignored.
        let json = """
        {
          "ddcDisplayIndex": 99,
          "hardwareBrightness": -10,
          "hardwareContrast": 250,
          "gammaBrightness": 999,
          "gammaContrast": -25
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(DisplayPreferences.self, from: json)

        XCTAssertEqual(preferences.ddcDisplayIndex, ControlRanges.ddcDisplayIndex.upperBound)
        XCTAssertEqual(preferences.hardwareBrightness, ControlRanges.hardwarePercent.lowerBound)
        XCTAssertEqual(preferences.hardwareContrast, ControlRanges.hardwarePercent.upperBound)
        XCTAssertEqual(preferences.gammaBrightness, ControlRanges.gammaBrightnessPercent.upperBound)
    }

    func testAppPreferencesClampDecodedScheduleValues() throws {
        let json = """
        {
          "manualTemperature": 100,
          "dayTemperature": 9000,
          "nightTemperature": 0,
          "warmStartMinutes": 9999,
          "coolStartMinutes": -30,
          "transitionMinutes": 999,
          "fontSizeStep": 99,
          "popupBackdropOpacity": 3.5
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(AppPreferences.self, from: json)

        XCTAssertEqual(preferences.manualTemperature, ControlRanges.kelvin.lowerBound)
        XCTAssertEqual(preferences.dayTemperature, ControlRanges.kelvin.upperBound)
        XCTAssertEqual(preferences.nightTemperature, ControlRanges.kelvin.lowerBound)
        XCTAssertEqual(preferences.warmStartMinutes, ControlRanges.minuteOfDay.upperBound)
        XCTAssertEqual(preferences.coolStartMinutes, ControlRanges.minuteOfDay.lowerBound)
        XCTAssertEqual(preferences.transitionMinutes, ControlRanges.transitionMinutes.upperBound)
        XCTAssertEqual(preferences.fontSizeStep, AppPreferences.fontSizeStepRange.upperBound)
        XCTAssertEqual(preferences.popupBackdropOpacity, 1.0)
    }

    func testLocationFieldsDefaultForLegacyPayloads() throws {
        // Payloads from before the location search must keep today's behavior: coordinates
        // follow the device (Core Location refreshes them each launch), no name, no dismissal.
        let preferences = try JSONDecoder().decode(AppPreferences.self, from: "{}".data(using: .utf8)!)

        XCTAssertEqual(preferences.locationName, "")
        XCTAssertTrue(preferences.locationFollowsDevice)
        XCTAssertEqual(preferences.dismissedLocationMismatchKey, "")
    }

    func testNormalizedResetsUnparseableCoordinates() {
        var preferences = AppPreferences()
        preferences.latitude = "not-a-number"
        preferences.longitude = "-122.3"
        preferences.locationName = "Tokyo, Japan"
        preferences.dismissedLocationMismatchKey = "Asia/Tokyo|America/Los_Angeles"

        let normalized = preferences.normalized()

        // Either half being invalid falls the whole location back to a self-consistent default.
        XCTAssertEqual(normalized.latitude, AppPreferences.defaults.latitude)
        XCTAssertEqual(normalized.longitude, AppPreferences.defaults.longitude)
        XCTAssertEqual(normalized.locationName, AppPreferences.defaults.locationName)
        XCTAssertEqual(
            normalized.dismissedLocationMismatchKey,
            AppPreferences.defaults.dismissedLocationMismatchKey
        )
    }

    func testNormalizedResetsOutOfRangeCoordinates() {
        var preferences = AppPreferences()
        preferences.latitude = "95"   // beyond ±90
        preferences.longitude = "10"

        let normalized = preferences.normalized()

        XCTAssertEqual(normalized.latitude, AppPreferences.defaults.latitude)
        XCTAssertEqual(normalized.longitude, AppPreferences.defaults.longitude)
    }

    func testNormalizedKeepsValidCoordinates() {
        var preferences = AppPreferences()
        preferences.latitude = "35.68"
        preferences.longitude = "139.69"

        let normalized = preferences.normalized()

        XCTAssertEqual(normalized.latitude, "35.68")
        XCTAssertEqual(normalized.longitude, "139.69")
    }

    func testInvalidPinnedLocationResetsEntireProvenanceAndArmsRecovery() {
        var preferences = AppPreferences.defaults
        preferences.latitude = "999"
        preferences.longitude = "12"
        preferences.locationName = "Broken place"
        preferences.locationTimeZoneID = "Asia/Tokyo"
        preferences.locationFollowsDevice = false
        preferences.dismissedLocationMismatchKey = "dismissed"

        let normalized = preferences.normalized()

        XCTAssertEqual(normalized.latitude, AppPreferences.defaults.latitude)
        XCTAssertEqual(normalized.longitude, AppPreferences.defaults.longitude)
        XCTAssertEqual(normalized.locationName, AppPreferences.defaults.locationName)
        XCTAssertEqual(normalized.locationTimeZoneID, AppPreferences.defaults.locationTimeZoneID)
        XCTAssertTrue(normalized.locationFollowsDevice)
        XCTAssertTrue(normalized.dismissedLocationMismatchKey.isEmpty)
        XCTAssertTrue(normalized.recoveredInvalidLocation)
    }

    func testValidPinnedLocationRetainsProvenance() {
        var preferences = AppPreferences.defaults
        preferences.latitude = "35.6762"
        preferences.longitude = "139.6503"
        preferences.locationName = "Tokyo, Japan"
        preferences.locationTimeZoneID = "Asia/Tokyo"
        preferences.locationFollowsDevice = false

        let normalized = preferences.normalized()

        XCTAssertEqual(normalized.locationName, "Tokyo, Japan")
        XCTAssertEqual(normalized.locationTimeZoneID, "Asia/Tokyo")
        XCTAssertFalse(normalized.locationFollowsDevice)
        XCTAssertFalse(normalized.recoveredInvalidLocation)
    }

    func testLocationFieldsRoundTrip() throws {
        var preferences = AppPreferences()
        preferences.locationName = "Tokyo, Japan"
        preferences.locationFollowsDevice = false
        preferences.dismissedLocationMismatchKey = "Asia/Tokyo|America/Los_Angeles"

        let decoded = try JSONDecoder().decode(
            AppPreferences.self,
            from: JSONEncoder().encode(preferences)
        )

        XCTAssertEqual(decoded.locationName, "Tokyo, Japan")
        XCTAssertFalse(decoded.locationFollowsDevice)
        XCTAssertEqual(decoded.dismissedLocationMismatchKey, "Asia/Tokyo|America/Los_Angeles")
    }

    func testLegacyGlobalShortcutHotkeysDecodeAsKeyboardBindings() throws {
        // Old format: hotkeys are bare GlobalShortcut values (keyCode + carbonModifiers).
        let json = """
        {
          "hotkeys": {
            "brightnessUp": {"keyCode": 30, "carbonModifiers": 4352}
          }
        }
        """.data(using: .utf8)!

        let preferences = try JSONDecoder().decode(AppPreferences.self, from: json)

        let binding = preferences.hotkeys["brightnessUp"]
        XCTAssertNotNil(binding)
        if case .keyboard(let shortcut) = binding {
            XCTAssertEqual(shortcut.keyCode, 30)
            XCTAssertEqual(shortcut.carbonModifiers, 4352)
        } else {
            XCTFail("Expected .keyboard binding, got \(String(describing: binding))")
        }
    }

    func testNewShortcutBindingHotkeysRoundTrip() throws {
        var prefs = AppPreferences()
        prefs.hotkeys["volumeUp"] = .media(MediaKeyShortcut(keyCode: MediaKey.soundUp))
        prefs.hotkeys["brightnessUp"] = .keyboard(GlobalShortcut(keyCode: 30, carbonModifiers: 4352))
        prefs.hotkeys["contrastUp"] = .disabled

        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: data)

        XCTAssertEqual(decoded.hotkeys["volumeUp"], .media(MediaKeyShortcut(keyCode: MediaKey.soundUp)))
        XCTAssertEqual(decoded.hotkeys["brightnessUp"], .keyboard(GlobalShortcut(keyCode: 30, carbonModifiers: 4352)))
        XCTAssertEqual(decoded.hotkeys["contrastUp"], .disabled)
    }

    func testPreferencesStoreExportImportRoundTripsNormalizedJSON() throws {
        var prefs = AppPreferences()
        prefs.colorMode = .manual
        prefs.manualTemperature = 4300
        prefs.dayTemperature = 6400
        prefs.sunsetTemperature = 3600
        prefs.nightTemperature = 2800
        prefs.warmStartMinutes = 1_100
        prefs.coolStartMinutes = 480
        prefs.sunsetStartMinutes = 1_200
        prefs.transitionMinutes = 60
        prefs.scheduleSource = .solar
        prefs.bedtimeLeadMinutes = 500
        prefs.morningStart = .wakeTime
        prefs.startAtLogin = true
        prefs.showInDock = true
        prefs.keyboardControlEnabled = true
        prefs.followBuiltInBrightness = true
        prefs.syncContrastAcrossDisplays = true
        prefs.fineAdjustmentsEnabled = true
        prefs.hasSeenOnboarding = true
        prefs.showDiagnostics = true
        prefs.showsAdvancedControls = true
        prefs.hideNoExternalsHint = true
        prefs.fontSizeStep = 6
        prefs.popupBackdropOpacity = 0.4
        prefs.latitude = "35.68"
        prefs.longitude = "139.69"
        prefs.locationName = "Tokyo, Japan"
        prefs.locationFollowsDevice = false
        prefs.dismissedLocationMismatchKey = "Asia/Tokyo|America/Los_Angeles"
        prefs.displayPreferences["external"] = {
            var display = DisplayPreferences()
            display.colorEnabled = false
            display.dimmingMode = .software
            display.dimToBlack = true
            display.ddcDisplayIndex = 2
            display.hardwareBrightness = 42
            display.hardwareContrast = 61
            display.hardwareVolume = 37
            display.gammaBrightness = 999
            display.forceVolumeControl = true
            display.scheduleBrightness = true
            display.scheduleContrast = true
            display.dayBrightness = 88
            display.sunsetBrightness = 64
            display.nightBrightness = 39
            display.dayContrast = 74
            display.sunsetContrast = 69
            display.nightContrast = 63
            return display
        }()
        prefs.hotkeys["brightnessUp"] = .keyboard(GlobalShortcut(keyCode: 30, carbonModifiers: 4352))
        prefs.displayOrder = ["external"]

        let data = try PreferencesStore.exportData(prefs)
        let imported = try PreferencesStore.importData(data)

        XCTAssertEqual(imported, prefs.normalized())
        XCTAssertThrowsError(try PreferencesStore.importData(Data("not json".utf8)))
    }

    func testUnsafeAndUnknownImportedShortcutsAreDisabledAndReported() throws {
        var preferences = AppPreferences.defaults
        preferences.hotkeys = [
            HotKeyAction.brightnessUp.rawValue: .keyboard(
                GlobalShortcut(keyCode: 11, carbonModifiers: 0)
            ),
            HotKeyAction.volumeUp.rawValue: .keyboard(
                GlobalShortcut(keyCode: 999, carbonModifiers: 256)
            ),
            HotKeyAction.colorWarmer.rawValue: .media(MediaKeyShortcut(keyCode: 999)),
            "notARealAction": .keyboard(GlobalShortcut(keyCode: 12, carbonModifiers: 256)),
        ]

        let normalized = preferences.normalized()

        XCTAssertEqual(normalized.hotkeys[HotKeyAction.brightnessUp.rawValue], .disabled)
        XCTAssertEqual(normalized.hotkeys[HotKeyAction.volumeUp.rawValue], .disabled)
        XCTAssertEqual(normalized.hotkeys[HotKeyAction.colorWarmer.rawValue], .disabled)
        XCTAssertNil(normalized.hotkeys["notARealAction"])
        XCTAssertEqual(
            Set(normalized.unsafeShortcutRecoveryActions),
            [HotKeyAction.brightnessUp.rawValue, HotKeyAction.volumeUp.rawValue,
             HotKeyAction.colorWarmer.rawValue, "unknown"]
        )

        let roundTrip = try PreferencesStore.importData(PreferencesStore.exportData(normalized))
        XCTAssertEqual(roundTrip.unsafeShortcutRecoveryActions, normalized.unsafeShortcutRecoveryActions)
    }
}
