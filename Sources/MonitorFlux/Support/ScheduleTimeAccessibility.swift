// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// Accessibility label and value for the Day & night schedule's time steppers. The visible row
/// reads "Wake 7:00 AM" beside a bare stepper, so the stepper carries both itself: the phase,
/// and the time it shows — the effective, solar-resolved one while following the sun, where
/// Sunset and Bedtime are derived and their steppers locked.
enum ScheduleTimeAccessibility {
    /// The stepper's name. The daytime row edits the wake input, so it's "Wake time"; "Bedtime"
    /// already says it's a time.
    static func label(for phase: ColorPhase) -> String {
        switch phase {
        case .daytime: "Wake time"
        case .sunset: "Sunset time"
        case .bedtime: "Bedtime"
        }
    }

    static func value(minute: Int, locked: Bool) -> String {
        let time = MinuteFormatting.label(for: minute)
        return locked ? "\(time), set by the sun" : time
    }
}
