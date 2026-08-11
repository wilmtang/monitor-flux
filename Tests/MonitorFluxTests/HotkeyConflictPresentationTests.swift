// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

final class HotkeyConflictPresentationTests: XCTestCase {
    func testInternalAndExternalConflictsHaveDistinctActionableCopy() {
        let messages = HotkeyConflictPresentation.messages(
            external: [.brightnessUp],
            internalPartners: [.contrastUp: [.colorWarmer, .brightnessDown]],
            invalid: [.volumeUp]
        )

        XCTAssertEqual(messages[.brightnessUp], "This shortcut is already used by another app.")
        XCTAssertEqual(
            messages[.contrastUp],
            "Also assigned to Brightness down, Warmth warmer. Change one of these shortcuts."
        )
        XCTAssertEqual(
            messages[.volumeUp],
            "This unsafe shortcut was disabled. Choose one with a modifier."
        )
    }
}
