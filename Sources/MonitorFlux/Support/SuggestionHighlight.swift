// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// The highlighted row in the location search's suggestion list: what Return picks, moved with
/// the Up/Down arrows. A fresh result list highlights its top row — so Return still accepts the
/// top match, as before — and an empty list highlights nothing. Arrows stop at the ends rather
/// than wrapping, like a menu.
enum SuggestionHighlight {
    /// Whether the search field should take Up/Down for the highlight: only with rows to move
    /// through, and never during input-method composition, whose candidate list owns the arrows.
    static func claimsArrowKeys(rowsExist: Bool, hasMarkedText: Bool) -> Bool {
        rowsExist && !hasMarkedText
    }

    /// The highlight for a new result list of `count` rows.
    static func reset(count: Int) -> Int? {
        count > 0 ? 0 : nil
    }

    /// The highlight after an arrow press (`delta` -1 up, +1 down), clamped into the list.
    /// `nil` when there is nothing to highlight.
    static func moved(_ index: Int?, by delta: Int, count: Int) -> Int? {
        guard count > 0 else {
            return nil
        }
        let start = clamped(index, count: count) ?? 0
        return min(max(start + delta, 0), count - 1)
    }

    /// The row Return picks: the highlight, kept inside the list in case it outlived a shorter one.
    static func clamped(_ index: Int?, count: Int) -> Int? {
        guard count > 0, let index else {
            return nil
        }
        return min(max(index, 0), count - 1)
    }
}
