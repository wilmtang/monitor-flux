// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

struct GammaAdjustment: Equatable, Sendable {
    var temperature: Int?
    var brightnessPercent: Int

    var isNeutral: Bool {
        temperature == nil && brightnessPercent == 100
    }
}

enum GammaCompositor {
    /// One LUT entry, warmed by its channel multiplier and scaled by the software-brightness
    /// percent. Runs once per channel per table entry (768× per gamma write), so it stays a
    /// straight multiply — a software *contrast* term used to sit here, but it was always fed a
    /// neutral 100 after the feature was removed, making it a measurable no-op.
    static func adjustedValue(
        _ value: Double,
        channelMultiplier: Double,
        brightnessPercent: Int
    ) -> Double {
        let brightness = Double(brightnessPercent.clamped(to: ControlRanges.gammaBrightnessPercent)) / 100.0
        return (value * channelMultiplier * brightness).clamped(to: 0...1)
    }

    static func multipliers(for adjustment: GammaAdjustment) -> (red: Double, green: Double, blue: Double) {
        guard let temperature = adjustment.temperature else {
            return (1, 1, 1)
        }

        return ColorTemperature.multipliers(for: temperature)
    }
}
