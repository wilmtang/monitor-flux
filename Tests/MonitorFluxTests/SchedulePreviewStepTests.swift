// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

/// F-15: the schedule preview marker's keyboard/VoiceOver step and the store contract behind it.
@MainActor
final class SchedulePreviewStepTests: XCTestCase {
    func testStepsAQuarterHourOnTheGrid() {
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 600, forward: true), 615)
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 600, forward: false), 585)
    }

    func testOffGridTimeSnapsToTheNeighboringQuarterHour() {
        // The live "now" is rarely on the grid: 9:42 steps to 9:45 or 9:30, not 9:57 / 9:27.
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 582, forward: true), 585)
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 582, forward: false), 570)
    }

    func testWrapsAroundMidnightBothWays() {
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 1425, forward: true), 0)
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 1439, forward: true), 0)
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 0, forward: false), 1425)
        XCTAssertEqual(SchedulePreviewStep.stepped(from: 5, forward: false), 0)
    }

    func testNinetySixStepsMakeAFullCycle() {
        var minute = 0
        for _ in 0..<96 { minute = SchedulePreviewStep.stepped(from: minute, forward: true) }
        XCTAssertEqual(minute, 0)
        for _ in 0..<96 { minute = SchedulePreviewStep.stepped(from: minute, forward: false) }
        XCTAssertEqual(minute, 0)
    }

    func testAccessibilityValueSaysNowOrPreviewing() {
        let time = MinuteFormatting.label(for: 22 * 60)
        XCTAssertEqual(SchedulePreviewStep.accessibilityValue(minute: 22 * 60, isPreviewing: true), "Previewing \(time)")
        XCTAssertEqual(SchedulePreviewStep.accessibilityValue(minute: 22 * 60, isPreviewing: false), "Now, \(time)")
    }

    /// The hardware charts' entry point (`DisplayDetailView` wires it as `onPreview`) never
    /// adopts clock mode: warmth stays Off or Fixed.
    func testHardwareStepPreviewLeavesOffAndFixedUnchanged() {
        withSafeAppStore { store in
            for mode in [ColorMode.off, .manual] {
                store.updateGlobalPreferences { $0.colorMode = mode }
                let before = store.preferences
                var minute = 23 * 60 + 50
                for _ in 0..<3 {
                    minute = SchedulePreviewStep.stepped(from: minute, forward: true)
                    store.previewHardwareSchedule(atMinute: minute)
                }
                XCTAssertEqual(store.schedulePreviewMinute, 30)
                XCTAssertEqual(store.preferences, before, "a preview never writes preferences")

                store.clearSchedulePreview()
                XCTAssertNil(store.schedulePreviewMinute, "Reset ends the preview")
                XCTAssertEqual(store.preferences.colorMode, mode)
            }
        }
    }

    /// The warmth curve's marker keeps its policy: a step adopts Automatic (the curve only shows
    /// in Automatic, so this matters only for a stale Off state), and Reset leaves the mode.
    func testWarmthStepPreviewKeepsItsClockAdoptionAndResetEndsIt() {
        withSafeAppStore { store in
            store.updateGlobalPreferences { $0.colorMode = .off }
            store.previewScheduleColor(atMinute: SchedulePreviewStep.stepped(from: 600, forward: false))
            XCTAssertEqual(store.schedulePreviewMinute, 585)
            XCTAssertEqual(store.preferences.colorMode, .clock)

            store.clearSchedulePreview()
            XCTAssertNil(store.schedulePreviewMinute)
            XCTAssertEqual(store.preferences.colorMode, .clock)
        }
    }
}
