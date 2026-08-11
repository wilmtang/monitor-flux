// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

final class PopupLayoutTests: XCTestCase {
    func testSupportedCountMatrixKeepsFixedChromeInsideShortScreen() {
        for count in [1, 4, 8, 16, 24] {
            let heights = (0..<count).map { index in
                CGFloat(index % 3 == 0 ? 132 : 188)
            }
            let metrics = PopupLayout.metrics(
                cardHeights: heights,
                spacing: 14,
                visibleFrameHeight: 500
            )
            XCTAssertLessThanOrEqual(
                metrics.cardRegionHeight + PopupLayout.fixedChromeHeight,
                500,
                "fixed header/Warmth/footer must remain reachable for \(count) cards"
            )
            XCTAssertEqual(metrics.requiresScrolling, metrics.contentHeight > metrics.cardRegionHeight)
            if count > 1 {
                XCTAssertTrue(metrics.requiresScrolling)
            }
        }
    }

    func testTallScreenStillCapsManyCards() {
        let metrics = PopupLayout.metrics(
            cardHeights: Array(repeating: 188, count: 24),
            spacing: 14,
            visibleFrameHeight: 1_400
        )
        XCTAssertEqual(metrics.cardRegionHeight, PopupLayout.maximumCardRegionHeight)
        XCTAssertTrue(metrics.requiresScrolling)
    }
}
