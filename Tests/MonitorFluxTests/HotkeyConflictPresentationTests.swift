// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

final class HotkeyConflictPresentationTests: XCTestCase {
    func testInternalAndExternalConflictsHaveDistinctActionableCopy() {
        let notices = HotkeyConflictPresentation.notices(
            external: [.brightnessUp],
            internalPartners: [.contrastUp: [.colorWarmer, .builtInBrightnessDown]],
            invalid: [.volumeUp]
        )

        XCTAssertEqual(notices[.brightnessUp], .init(
            title: "Shortcut unavailable",
            message: "Another app already uses this shortcut. Record a different one."
        ))
        XCTAssertEqual(notices[.contrastUp], .init(
            title: "Duplicate shortcut",
            message: "Also assigned to Built-in brightness down, Warmth warmer. Change one of these shortcuts."
        ))
        XCTAssertEqual(notices[.volumeUp], .init(
            title: "Shortcut disabled",
            message: "This unsafe shortcut was disabled. Choose one with a modifier."
        ))
        XCTAssertEqual(notices.count, 3, "healthy actions get no notice")
    }

    func testThreeWayDuplicateNamesBothPartners() {
        let notices = HotkeyConflictPresentation.notices(
            external: [],
            internalPartners: [.brightnessUp: [.contrastUp, .colorCooler]],
            invalid: []
        )
        XCTAssertEqual(notices[.brightnessUp], .init(
            title: "Duplicate shortcut",
            message: "Also assigned to Contrast up, Warmth cooler. Change one of these shortcuts."
        ))
    }

    func testAnUnsafeBindingOutranksADuplicateWhichOutranksAnExternalClash() {
        let notices = HotkeyConflictPresentation.notices(
            external: [.brightnessUp, .contrastUp],
            internalPartners: [.brightnessUp: [.contrastUp], .contrastUp: [.brightnessUp]],
            invalid: [.brightnessUp]
        )
        XCTAssertEqual(notices[.brightnessUp]?.title, "Shortcut disabled")
        XCTAssertEqual(notices[.contrastUp]?.title, "Duplicate shortcut")
    }

    func testRecorderAndMenuLabelsNameTheirAction() {
        XCTAssertEqual(ShortcutRowAccessibility.recorderLabel(action: "Brightness up"), "Brightness up shortcut")
        XCTAssertEqual(ShortcutRowAccessibility.menuLabel(action: "Brightness up"), "Brightness up shortcut options")
        // Every visible row's controls get a distinct name, across both sections.
        let names = HotKeyAction.allCases.map(ShortcutRowAccessibility.actionName)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(ShortcutRowAccessibility.actionName(.builtInBrightnessUp), "Built-in brightness up")
        XCTAssertEqual(ShortcutRowAccessibility.actionName(.builtInBrightnessDownFine), "Built-in brightness down (fine)")
        XCTAssertEqual(ShortcutRowAccessibility.actionName(.brightnessUp), "Brightness up")
    }

    func testRecorderValueSpeaksEachState() {
        let keyboard = ShortcutBinding.keyboard(GlobalShortcut(keyCode: 11, carbonModifiers: UInt32(2048 | 4096)))
        let media = MediaKeyShortcut(keyCode: MediaKey.brightnessUp, control: true)

        XCTAssertEqual(
            ShortcutRowAccessibility.recorderValue(isRecording: false, shortcut: keyboard, defaultMedia: nil, conflictTitle: nil),
            "Control-Option-B"
        )
        XCTAssertEqual(
            ShortcutRowAccessibility.recorderValue(isRecording: false, shortcut: nil, defaultMedia: media, conflictTitle: nil),
            "Control-Brightness up, default"
        )
        XCTAssertEqual(
            ShortcutRowAccessibility.recorderValue(isRecording: false, shortcut: .disabled, defaultMedia: media, conflictTitle: nil),
            "Disabled"
        )
        XCTAssertEqual(
            ShortcutRowAccessibility.recorderValue(isRecording: false, shortcut: nil, defaultMedia: nil, conflictTitle: nil),
            "Not set"
        )
        XCTAssertEqual(
            ShortcutRowAccessibility.recorderValue(isRecording: false, shortcut: keyboard, defaultMedia: nil, conflictTitle: "Duplicate shortcut"),
            "Control-Option-B. Duplicate shortcut"
        )
        XCTAssertEqual(
            ShortcutRowAccessibility.recorderValue(isRecording: true, shortcut: keyboard, defaultMedia: nil, conflictTitle: "Duplicate shortcut"),
            "Recording. Press a shortcut, or Escape to cancel",
            "a conflict is not announced while recording a replacement"
        )
    }

    func testSpokenTokensNameModifiersAndSpecialKeys() {
        XCTAssertEqual(ShortcutRowAccessibility.spoken(["⇧", "⌘", "↑"]), "Shift-Command-Up Arrow")
        XCTAssertEqual(ShortcutRowAccessibility.spoken(["⌥", "Volume ↓"]), "Option-Volume down")
        XCTAssertEqual(ShortcutRowAccessibility.spoken(["⌃", "F5"]), "Control-F5")
    }
}
