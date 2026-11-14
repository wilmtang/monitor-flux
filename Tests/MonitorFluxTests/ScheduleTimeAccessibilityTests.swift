// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

/// F-17: the time steppers name their phase and speak the time the row displays.
final class ScheduleTimeAccessibilityTests: XCTestCase {
    func testLabelNamesThePhaseRow() {
        XCTAssertEqual(ScheduleTimeAccessibility.label(title: "Wake"), "Wake time")
        XCTAssertEqual(ScheduleTimeAccessibility.label(title: "Sunset"), "Sunset time")
        XCTAssertEqual(ScheduleTimeAccessibility.label(title: "Bedtime"), "Bedtime")
    }

    func testValueIsTheDisplayedTimeAndSaysWhenTheSunSetsIt() {
        let time = MinuteFormatting.label(for: 20 * 60 + 12)
        XCTAssertEqual(ScheduleTimeAccessibility.value(minute: 20 * 60 + 12, locked: false), time)
        XCTAssertEqual(ScheduleTimeAccessibility.value(minute: 20 * 60 + 12, locked: true), "\(time), set by the sun")
    }

    func testValueWrapsLikeTheVisibleTime() {
        // A stepped bedtime can be stored past midnight; the row and its value agree.
        XCTAssertEqual(
            ScheduleTimeAccessibility.value(minute: 1440 + 30, locked: false),
            MinuteFormatting.label(for: 30)
        )
        XCTAssertEqual(
            ScheduleTimeAccessibility.value(minute: -15, locked: false),
            MinuteFormatting.label(for: 1425)
        )
    }
}
