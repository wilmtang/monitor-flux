// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation

/// Pure planning for the per-display scheduled brightness/contrast: which writes are due at a
/// given minute, with the "only write when the target changes" bookkeeping that lets a manual
/// adjustment between phase transitions stick (f.lux-style) instead of being snapped back on
/// the next tick. Extracted from `AppStore.applyScheduledHardware` so the routing rules are
/// unit-testable; the store still executes the writes (DDC, gamma, or shade).
enum ScheduledHardware {
    /// What the planner needs to know about a connected display.
    struct DisplayContext {
        var id: CGDirectDisplayID
        var isBuiltIn: Bool
        /// True when this panel's real backlight is controllable (DisplayServices). macOS
        /// manages that backlight (auto-brightness), so the schedule never drives it — only a
        /// built-in with *no* backlight API falls through to software dimming.
        var hasControllableBacklight: Bool
        /// True when the display can take a DDC contrast write. Contrast has no software path,
        /// so a non-DDC monitor can't schedule it — the planner skips it rather than emitting a
        /// write the executor would silently drop.
        var hasControllableContrast: Bool
        var preferences: DisplayPreferences
    }

    enum Control: Hashable, Sendable {
        case brightness
        case contrast
    }

    /// One due write: the display's scheduled `target` (a unified 0…100 position for
    /// brightness — the executor routes it per dimming mode; a DDC percent for contrast).
    struct Write: Equatable {
        var displayID: CGDirectDisplayID
        var control: Control
        var target: Int
    }

    /// Identifies the concrete schedule event currently in force. `phase` alone is not enough:
    /// Follow-sunset can contain two sunset events (the evening anchor and a pre-dawn bridge).
    /// The full resolved event list is the timeline revision; display target edits deliberately
    /// do not participate, so changing an inactive value cannot manufacture a phase boundary.
    struct EventToken: Equatable {
        var activeEvent: ResolvedSchedule.Event?
        var timelineEvents: [ResolvedSchedule.Event]
    }

    struct TrackedTarget: Equatable {
        var target: Int
        var eventToken: EventToken
    }

    enum TimelineRevisionPolicy {
        /// A timer-observed event/revision change is an ownership boundary and resets a manual
        /// override even if the adjacent numeric targets happen to be equal.
        case emit
        /// A user just edited the timeline. If its current numeric output is unchanged, adopt the
        /// new token silently so the next timer tick does not cancel the manual override.
        case synchronizeWhenTargetUnchanged
    }

    /// The last-planned targets per display. Kept by the caller across ticks; clearing an
    /// entry forces the next plan to re-emit that display's write (used when the user edits
    /// a schedule target, or after a preview drove the hardware elsewhere).
    struct State: Equatable {
        var brightness: [CGDirectDisplayID: TrackedTarget] = [:]
        var contrast: [CGDirectDisplayID: TrackedTarget] = [:]

        mutating func clear(displayID: CGDirectDisplayID, control: Control) {
            switch control {
            case .brightness:
                brightness[displayID] = nil
            case .contrast:
                contrast[displayID] = nil
            }
        }

        /// Forget every previously planned target. A display refresh/wake invalidates the
        /// assumption that the monitor still holds our last DDC values even when its display ID
        /// and the numeric schedule target are unchanged. This is also what keeps the map from
        /// growing over a long uptime: every refresh empties it, so a monitor that comes and goes
        /// leaves nothing behind (there is deliberately no separate `retainOnly` prune — it could
        /// only ever run on an already-empty map).
        mutating func clearAll() {
            brightness.removeAll(keepingCapacity: true)
            contrast.removeAll(keepingCapacity: true)
        }
    }

    /// The writes due at `minuteOfDay`, plus the updated tracking state.
    ///
    /// Rules (mirroring the store's long-standing behavior):
    /// - Brightness is planned only when its per-display schedule is on — and never for a
    ///   built-in whose real backlight is controllable, since macOS owns that backlight.
    /// - Contrast is DDC-only, so it skips the built-in panel and any display without a DDC path.
    /// - A control whose schedule is off has its tracking cleared, so re-enabling re-emits
    ///   even when the target happens to be unchanged.
    static func plan(
        displays: [DisplayContext],
        schedule: ResolvedSchedule,
        minuteOfDay: Int,
        state: State,
        timelineRevisionPolicy: TimelineRevisionPolicy = .emit
    ) -> (writes: [Write], state: State) {
        var state = state
        var writes: [Write] = []
        let eventToken = eventToken(schedule: schedule, minuteOfDay: minuteOfDay)

        for display in displays {
            let displayPreferences = display.preferences

            if displayPreferences.scheduleBrightness,
               !(display.isBuiltIn && display.hasControllableBacklight) {
                let target = ColorSchedule.scheduledHardwareLevel(
                    dayValue: displayPreferences.dayBrightness,
                    sunsetValue: displayPreferences.sunsetBrightness,
                    nightValue: displayPreferences.nightBrightness,
                    schedule: schedule,
                    minuteOfDay: minuteOfDay
                )
                let tracked = TrackedTarget(target: target, eventToken: eventToken)
                if shouldEmit(
                    previous: state.brightness[display.id],
                    next: tracked,
                    timelineRevisionPolicy: timelineRevisionPolicy
                ) {
                    writes.append(Write(displayID: display.id, control: .brightness, target: target))
                }
                state.brightness[display.id] = tracked
            } else {
                state.brightness[display.id] = nil
            }

            if displayPreferences.scheduleContrast, !display.isBuiltIn, display.hasControllableContrast {
                let target = ColorSchedule.scheduledHardwareLevel(
                    dayValue: displayPreferences.dayContrast,
                    sunsetValue: displayPreferences.sunsetContrast,
                    nightValue: displayPreferences.nightContrast,
                    schedule: schedule,
                    minuteOfDay: minuteOfDay
                )
                let tracked = TrackedTarget(target: target, eventToken: eventToken)
                if shouldEmit(
                    previous: state.contrast[display.id],
                    next: tracked,
                    timelineRevisionPolicy: timelineRevisionPolicy
                ) {
                    writes.append(Write(displayID: display.id, control: .contrast, target: target))
                }
                state.contrast[display.id] = tracked
            } else {
                state.contrast[display.id] = nil
            }
        }

        return (writes, state)
    }

    private static func eventToken(schedule: ResolvedSchedule, minuteOfDay: Int) -> EventToken {
        let minute = ((minuteOfDay % 1440) + 1440) % 1440
        let activeEvent = schedule.events.min { lhs, rhs in
            minutesSince(lhs.minute, at: minute) < minutesSince(rhs.minute, at: minute)
        }
        return EventToken(activeEvent: activeEvent, timelineEvents: schedule.events)
    }

    private static func minutesSince(_ eventMinute: Int, at minute: Int) -> Int {
        (minute - eventMinute + 1440) % 1440
    }

    private static func shouldEmit(
        previous: TrackedTarget?,
        next: TrackedTarget,
        timelineRevisionPolicy: TimelineRevisionPolicy
    ) -> Bool {
        guard let previous else {
            return true
        }
        guard previous.target == next.target else {
            return true
        }
        guard previous.eventToken != next.eventToken else {
            return false
        }
        if timelineRevisionPolicy == .synchronizeWhenTargetUnchanged,
           previous.eventToken.timelineEvents != next.eventToken.timelineEvents {
            return false
        }
        return true
    }
}
