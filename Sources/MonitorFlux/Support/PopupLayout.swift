// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics

/// Screen-aware height budget for the menu-bar popup. Header, Warmth, divider, footer, spacing,
/// and outer padding remain outside the scrolling card region and consume at most this budget at
/// the supported 320×500 pt boundary.
enum PopupLayout {
    /// Measured from a window-id capture: the card viewport plus fixed content produced 266 pt
    /// of non-card chrome.
    static let fixedChromeHeight: CGFloat = 266
    /// Avoid triggering the MenuBarExtra host's own whole-panel scroller, which would move the
    /// footer. Only the display cards should scroll.
    static let maximumCardRegionHeight: CGFloat = 320
    static let initialCardRegionHeight: CGFloat = 160

    struct Metrics: Equatable {
        var contentHeight: CGFloat
        var cardRegionHeight: CGFloat
        var requiresScrolling: Bool
    }

    static func metrics(
        cardHeights: [CGFloat],
        spacing: CGFloat,
        visibleFrameHeight: CGFloat
    ) -> Metrics {
        let validHeights = cardHeights.map { max(0, $0) }
        let contentHeight = validHeights.reduce(0, +)
            + spacing * CGFloat(max(0, validHeights.count - 1))
        let available = min(
            maximumCardRegionHeight,
            max(0, visibleFrameHeight - fixedChromeHeight)
        )
        return Metrics(
            contentHeight: contentHeight,
            cardRegionHeight: min(contentHeight, available),
            requiresScrolling: contentHeight > available
        )
    }

    static func cardRegionHeight(contentHeight: CGFloat, visibleFrameHeight: CGFloat) -> CGFloat {
        let measuredOrInitial = contentHeight > 0 ? contentHeight : initialCardRegionHeight
        return metrics(
            cardHeights: [measuredOrInitial],
            spacing: 0,
            visibleFrameHeight: visibleFrameHeight
        ).cardRegionHeight
    }
}
