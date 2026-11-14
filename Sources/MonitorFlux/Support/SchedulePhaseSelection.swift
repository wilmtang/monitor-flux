// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// Which phase the Schedule hero's warmth slider edits, and what choosing one implies.
///
/// Two things pick it: the segmented phase picker, and editing a curve handle (pointer drag or
/// VoiceOver adjust), which selects that handle's phase *before* changing its value so the
/// slider above always edits the phase you last touched. Only the picker is a fresh editing
/// intent that drops a scrub preview; a handle edit keeps it, because the preview already shows
/// the handle's new warmth and clearing it mid-drag would restore and re-apply output for
/// nothing. Selection itself is view state: it never changes schedule times or warmth's mode.
enum SchedulePhaseSelection {
    enum Origin: Equatable {
        /// The segmented picker under the slider.
        case picker
        /// A curve handle being dragged or adjusted.
        case curveHandle
    }

    struct Change: Equatable {
        let phase: ColorPhase
        /// Whether the caller should end an active scrub preview.
        let endsPreview: Bool
    }

    /// The selection change for choosing `phase` while `current` is selected, or `nil` when
    /// nothing changes (handle drags call this on every tick).
    static func select(_ phase: ColorPhase, current: ColorPhase, origin: Origin) -> Change? {
        guard phase != current else {
            return nil
        }
        return Change(phase: phase, endsPreview: origin == .picker)
    }
}
