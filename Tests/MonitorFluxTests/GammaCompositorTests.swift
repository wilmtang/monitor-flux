// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

final class GammaCompositorTests: XCTestCase {
    func testNeutralAdjustmentLeavesMidValueUntouched() {
        let value = GammaCompositor.adjustedValue(
            0.5,
            channelMultiplier: 1,
            brightnessPercent: 100
        )

        XCTAssertEqual(value, 0.5, accuracy: 0.0001)
    }

    func testBrightnessScalesTheValue() {
        let value = GammaCompositor.adjustedValue(
            0.7,
            channelMultiplier: 1,
            brightnessPercent: 80
        )

        XCTAssertEqual(value, 0.56, accuracy: 0.0001)
    }

    func testWarmthAndBrightnessCompose() {
        // Both terms are multiplicative, so a warmed channel dims proportionally.
        let value = GammaCompositor.adjustedValue(
            0.8,
            channelMultiplier: 0.5,
            brightnessPercent: 50
        )

        XCTAssertEqual(value, 0.2, accuracy: 0.0001)
    }

    func testResultIsClampedToTheLegalRange() {
        // The Advanced slider allows a >100% boost; the LUT entry must still stay in 0...1.
        let value = GammaCompositor.adjustedValue(
            0.9,
            channelMultiplier: 1,
            brightnessPercent: 150
        )

        XCTAssertEqual(value, 1, accuracy: 0.0001)
    }

    func testWarmTemperatureReducesBlueMoreThanRed() {
        let multipliers = GammaCompositor.multipliers(for: GammaAdjustment(
            temperature: 3400,
            brightnessPercent: 100
        ))

        XCTAssertEqual(multipliers.red, 1, accuracy: 0.0001)
        XCTAssertLessThan(multipliers.blue, multipliers.green)
        XCTAssertLessThan(multipliers.green, multipliers.red)
    }
}
