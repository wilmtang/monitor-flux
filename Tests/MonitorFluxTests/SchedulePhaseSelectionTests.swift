// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

/// F-16: editing a curve handle selects its phase for the hero slider, without the picker's
/// preview reset and without touching times or warmth's mode.
@MainActor
final class SchedulePhaseSelectionTests: XCTestCase {
    func testHandleEditSelectsItsPhaseWithoutEndingPreview() {
        for current in ColorPhase.allCases {
            for edited in ColorPhase.allCases where edited != current {
                XCTAssertEqual(
                    SchedulePhaseSelection.select(edited, current: current, origin: .curveHandle),
                    .init(phase: edited, endsPreview: false)
                )
            }
        }
    }

    func testPickerChoiceEndsPreviewOnce() {
        XCTAssertEqual(
            SchedulePhaseSelection.select(.bedtime, current: .daytime, origin: .picker),
            .init(phase: .bedtime, endsPreview: true)
        )
    }

    func testRepeatedSelectionIsANoOp() {
        // A handle drag calls this on every tick; only the first one is a change.
        for phase in ColorPhase.allCases {
            XCTAssertNil(SchedulePhaseSelection.select(phase, current: phase, origin: .curveHandle))
            XCTAssertNil(SchedulePhaseSelection.select(phase, current: phase, origin: .picker))
        }
    }

    /// The view's sequence for "edit the Bedtime handle while Daytime is selected, then drag the
    /// slider": select (no store call), the handle's temperature write, then the slider write to
    /// the selected phase. Only Bedtime changes, the preview survives the handle edit, and the
    /// times stay put — also with Follow-sunset's locked times.
    func testHandleThenSliderEditsOnlyThatPhaseAndKeepsPreviewAndTimes() {
        withSafeAppStore { store in
            for source in [ScheduleSource.manualTimes, .solar] {
                store.updateGlobalPreferences { preferences in
                    preferences.scheduleSource = source
                    preferences.colorMode = .clock
                    preferences.dayTemperature = 6500
                    preferences.sunsetTemperature = 4500
                    preferences.nightTemperature = 3000
                }
                store.previewScheduleColor(atMinute: 21 * 60)
                let before = store.preferences

                var selected = ColorPhase.daytime
                let change = SchedulePhaseSelection.select(.bedtime, current: selected, origin: .curveHandle)
                XCTAssertEqual(change?.endsPreview, false)
                selected = change?.phase ?? selected

                // The curve handle's binding write (scheduleEditBinding).
                store.updateGlobalPreferences { preferences in
                    preferences.nightTemperature = 2800
                    preferences.colorMode = .clock
                }
                // The hero slider's write, routed by the selection.
                store.updateGlobalPreferences { preferences in
                    preferences.setTemperature(2500, for: selected)
                }

                XCTAssertEqual(store.schedulePreviewMinute, 21 * 60, "a handle edit keeps the preview")
                XCTAssertEqual(store.preferences.nightTemperature, 2500)
                XCTAssertEqual(store.preferences.dayTemperature, 6500)
                XCTAssertEqual(store.preferences.sunsetTemperature, 4500)
                XCTAssertEqual(store.preferences.colorMode, .clock)
                XCTAssertEqual(store.preferences.coolStartMinutes, before.coolStartMinutes)
                XCTAssertEqual(store.preferences.sunsetStartMinutes, before.sunsetStartMinutes)
                XCTAssertEqual(store.preferences.warmStartMinutes, before.warmStartMinutes)
                XCTAssertEqual(store.preferences.scheduleSource, source)
                store.clearSchedulePreview()
            }
        }
    }

    /// A picker choice is the one selection path that ends the preview; it changes neither
    /// warmth's mode nor any time, including from Fixed.
    func testPickerSelectionEndsPreviewWithoutChangingModeOrTimes() {
        withSafeAppStore { store in
            store.updateGlobalPreferences { $0.colorMode = .manual }
            store.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
            let before = store.preferences

            let change = SchedulePhaseSelection.select(.sunset, current: .daytime, origin: .picker)
            if change?.endsPreview == true {
                store.clearSchedulePreview()
            }

            XCTAssertNil(store.schedulePreviewMinute)
            XCTAssertEqual(store.preferences, before)
        }
    }
}
