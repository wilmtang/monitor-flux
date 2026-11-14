// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// Keyboard and accessibility stepping for the schedule charts' "now" marker — the non-pointer
/// way to scrub a preview. One step is a quarter hour, the same grid as the time steppers and
/// handle drags; it snaps an off-grid time (the live "now", e.g. 9:42) to the neighboring
/// quarter hour first, and wraps around midnight, since the day is a cycle.
enum SchedulePreviewStep {
    static let minutes = 15

    /// The minute one step later (`forward`) or earlier than `minute`, on the quarter-hour grid,
    /// wrapped into `0..<1440`.
    static func stepped(from minute: Int, forward: Bool) -> Int {
        let normalized = ((minute % 1440) + 1440) % 1440
        let remainder = normalized % minutes
        let next: Int
        if forward {
            next = normalized - remainder + minutes
        } else {
            next = remainder == 0 ? normalized - minutes : normalized - remainder
        }
        return ((next % 1440) + 1440) % 1440
    }

    static let accessibilityLabel = "Preview time"

    /// The marker's spoken value: the live time, or the time being previewed.
    static func accessibilityValue(minute: Int, isPreviewing: Bool) -> String {
        let time = MinuteFormatting.label(for: minute)
        return isPreviewing ? "Previewing \(time)" : "Now, \(time)"
    }

    static let accessibilityHint = "Adjust to preview the schedule in 15-minute steps."
    static let resetActionName = "Reset preview"
}
