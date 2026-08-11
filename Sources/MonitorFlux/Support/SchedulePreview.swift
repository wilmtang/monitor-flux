// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation

/// Pure planning for the schedule scrub-preview: everything the screen should show at a
/// previewed minute — the quantized warmth, a preview copy of the preferences carrying the
/// *software* component of scheduled brightness, and the transient DDC writes for the
/// hardware component. Extracted from `AppStore.applySchedulePreview` so the preview's core
/// contract is unit-testable: the stored preferences are never mutated (the gamma override
/// lives only in the returned copy), and each component routes exactly like the live
/// schedule (`HybridBrightness.scheduledComponents`).
enum SchedulePreview {
    /// What the planner needs to know about a connected display.
    struct DisplayContext {
        var key: String
        var id: CGDirectDisplayID
        var isBuiltIn: Bool
        var isVirtual: Bool
        /// Whether macOS exposes real backlight control. Such built-ins are intentionally never
        /// schedule-driven; built-ins without this API may use the same software path as live.
        var hasControllableBacklight: Bool
        /// Whether the display's own brightness is reachable (DDC).
        var hasHardwareControl: Bool
        /// The display's resolved dimming mode (see `AppStore.dimmingMode(for:)`).
        var dimmingMode: DimmingMode
        /// The software floor for its unified track (15, or 0 with "dim to black").
        var softwareFloor: Int
    }

    /// A transient DDC write for the previewed time — sent straight to the monitor firmware,
    /// never persisted.
    struct HardwareWrite: Equatable {
        var displayID: CGDirectDisplayID
        var kind: DDCControlKind
        var value: Int
    }

    /// The scheduled value before routing: unified 0...100 for brightness and DDC percent for
    /// contrast. A preview transaction journals the live-time target so restoration never has to
    /// reconstruct it from preferences that may change while the scrub is held.
    struct ScheduledTarget: Equatable {
        var displayID: CGDirectDisplayID
        var control: ScheduledHardware.Control
        var value: Int
    }

    struct Plan: Equatable {
        /// The warmth the preview applies at the previewed minute: the quantized scheduled
        /// temperature when warmth is scheduled, the stored fixed temperature in Fixed mode, or
        /// nil when warmth is Off — so callers report it exactly as it lands on screen.
        var temperature: Int?
        /// The stored preferences with the preview overlaid: when warmth is scheduled, a manual
        /// target at `temperature` (so the normal gamma path applies it); plus each scheduled
        /// display's software brightness component. Only this copy carries the overrides.
        var previewPreferences: AppPreferences
        var hardwareWrites: [HardwareWrite]
        var scheduledTargets: [ScheduledTarget]
    }

    /// Whether a warmth-mode change should end a held scrub preview: only when warmth *leaves*
    /// the clock schedule, since that's the schedule being previewed going away.
    ///
    /// Deliberately a **transition**, not a state. The hardware charts scrub with
    /// `adoptClockMode: false`, so a preview legitimately runs while warmth is Off or Fixed;
    /// testing `newMode != .clock` on its own cancelled those previews on the next unrelated
    /// preference write — e.g. dragging the Night brightness slider directly under the chart
    /// being previewed.
    static func endsPreview(previousMode: ColorMode, newMode: ColorMode) -> Bool {
        previousMode == .clock && newMode != .clock
    }

    static func plan(
        preferences: AppPreferences,
        schedule: ResolvedSchedule,
        displays: [DisplayContext],
        minuteOfDay minute: Int
    ) -> Plan {
        var previewPreferences = preferences
        let temperature: Int?

        if preferences.colorMode == .clock {
            // Warmth is scheduled, so preview the curve's color at the previewed minute. Fake a
            // manual target at that temperature so the gamma path shows *this* minute's warmth
            // rather than "now"'s; the gamma service skips unchanged writes, so a continuous scrub
            // doesn't flood the LUT (and AirPlay/virtual displays stay excluded, as live).
            let scheduled = ColorSchedule.quantizedTemperature(
                ColorSchedule.scheduledValue(schedule: schedule, minuteOfDay: minute) { phase in
                    preferences.temperature(for: phase).clamped(to: ControlRanges.kelvin)
                }
            )
            temperature = scheduled
            previewPreferences.colorMode = .manual
            previewPreferences.manualTemperature = scheduled
        } else {
            // Warmth is Off or Fixed — it isn't part of the timeline being scrubbed (the hardware
            // charts pass `adoptClockMode: false`), so leave warmth exactly as it applies live
            // instead of warming the screen to a scheduled value this mode will never use. Only the
            // brightness/contrast preview below rides along; software dimming is independent of warmth.
            temperature = ColorSchedule.targetTemperature(preferences: preferences)
        }

        var hardwareWrites: [HardwareWrite] = []
        var scheduledTargets: [ScheduledTarget] = []

        // A backlight-controllable built-in is never scheduled, so preview leaves it out. A
        // software-only built-in follows the live route and may preview through gamma. AirPlay/
        // virtual displays are skipped: they ignore gamma and dim through `ShadeController`, which
        // reads the *stored* preferences rather than this copy — so a computed override for them
        // could never reach the screen. Skipping them up front (instead of computing a gamma value
        // and discarding it) keeps this planner from carrying a virtual-display mapping that
        // disagrees with the live `AppStore.applyScheduledBrightness`.
        for display in displays
        where !(display.isBuiltIn && display.hasControllableBacklight) && !display.isVirtual {
            let displayPreferences = preferences.displayPreferences[display.key, default: DisplayPreferences()]

            if displayPreferences.scheduleBrightness {
                let target = ColorSchedule.scheduledHardwareLevel(
                    dayValue: displayPreferences.dayBrightness,
                    sunsetValue: displayPreferences.sunsetBrightness,
                    nightValue: displayPreferences.nightBrightness,
                    schedule: schedule,
                    minuteOfDay: minute
                )
                scheduledTargets.append(
                    ScheduledTarget(displayID: display.id, control: .brightness, value: target)
                )
                let (hardware, gamma) = HybridBrightness.scheduledComponents(
                    target: target,
                    mode: display.dimmingMode,
                    hasHardwareControl: display.hasHardwareControl,
                    floor: display.softwareFloor
                )
                // The software component previews through the preferences copy.
                if let gamma {
                    previewPreferences.displayPreferences[display.key, default: DisplayPreferences()]
                        .gammaBrightness = gamma
                }
                if let hardware {
                    hardwareWrites.append(
                        HardwareWrite(displayID: display.id, kind: .brightness, value: hardware)
                    )
                }
            }

            // Contrast is DDC-only, so a non-DDC monitor can't preview it either (the write
            // would be dropped) — mirror the live schedule's DDC gate.
            if displayPreferences.scheduleContrast, display.hasHardwareControl {
                let target = ColorSchedule.scheduledHardwareLevel(
                    dayValue: displayPreferences.dayContrast,
                    sunsetValue: displayPreferences.sunsetContrast,
                    nightValue: displayPreferences.nightContrast,
                    schedule: schedule,
                    minuteOfDay: minute
                )
                scheduledTargets.append(
                    ScheduledTarget(displayID: display.id, control: .contrast, value: target)
                )
                hardwareWrites.append(
                    HardwareWrite(displayID: display.id, kind: .contrast, value: target)
                )
            }
        }

        return Plan(
            temperature: temperature,
            previewPreferences: previewPreferences,
            hardwareWrites: hardwareWrites,
            scheduledTargets: scheduledTargets
        )
    }
}
