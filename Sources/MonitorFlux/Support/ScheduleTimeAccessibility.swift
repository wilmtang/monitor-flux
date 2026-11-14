// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// Accessibility label and value for the Day & night schedule's time steppers. The visible row
/// reads "Wake 7:00 AM" beside a bare stepper, so the stepper carries both itself: the phase,
/// and the time it shows — the effective, solar-resolved one while following the sun, where
/// Sunset and Bedtime are derived and their steppers locked.
enum ScheduleTimeAccessibility {
    /// "Wake time", "Sunset time" — but "Bedtime", which already says it.
    static func label(title: String) -> String {
        title.lowercased().hasSuffix("time") ? title : "\(title) time"
    }

    static func value(minute: Int, locked: Bool) -> String {
        let time = MinuteFormatting.label(for: minute)
        return locked ? "\(time), set by the sun" : time
    }
}
