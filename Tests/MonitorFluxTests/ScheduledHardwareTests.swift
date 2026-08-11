// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

final class ScheduledHardwareTests: XCTestCase {
    /// Anchors: wake 7:00, sunset 20:00, bedtime 21:00, 45-min fade (the defaults).
    private let schedule = ResolvedSchedule.setTimes(AppPreferences.defaults)

    private func context(
        id: CGDirectDisplayID = 1,
        isBuiltIn: Bool = false,
        hasControllableBacklight: Bool = false,
        hasControllableContrast: Bool = true,
        scheduleBrightness: Bool = true,
        scheduleContrast: Bool = false
    ) -> ScheduledHardware.DisplayContext {
        var preferences = DisplayPreferences()
        preferences.scheduleBrightness = scheduleBrightness
        preferences.scheduleContrast = scheduleContrast
        return ScheduledHardware.DisplayContext(
            id: id,
            isBuiltIn: isBuiltIn,
            hasControllableBacklight: hasControllableBacklight,
            hasControllableContrast: hasControllableContrast,
            preferences: preferences
        )
    }

    func testUnchangedTargetEmitsOnlyOnce() {
        let noon = 12 * 60
        let first = ScheduledHardware.plan(
            displays: [context()], schedule: schedule, minuteOfDay: noon,
            state: ScheduledHardware.State()
        )
        XCTAssertEqual(
            first.writes,
            [ScheduledHardware.Write(displayID: 1, control: .brightness, target: 90)]
        )

        // Same minute again — the target hasn't moved, so nothing is re-written and a manual
        // adjustment made in between would hold.
        let second = ScheduledHardware.plan(
            displays: [context()], schedule: schedule, minuteOfDay: noon, state: first.state
        )
        XCTAssertTrue(second.writes.isEmpty)
        XCTAssertEqual(second.state, first.state)
    }

    func testChangedTargetReEmits() {
        let noon = ScheduledHardware.plan(
            displays: [context()], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )
        // 22:00 is past bedtime (21:00) + fade, so the night target (40) is due.
        let night = ScheduledHardware.plan(
            displays: [context()], schedule: schedule, minuteOfDay: 22 * 60, state: noon.state
        )
        XCTAssertEqual(
            night.writes,
            [ScheduledHardware.Write(displayID: 1, control: .brightness, target: 40)]
        )
    }

    func testBuiltInWithBacklightIsNeverScheduled() {
        // macOS owns the built-in backlight (auto-brightness); the schedule must not fight it.
        let builtIn = context(isBuiltIn: true, hasControllableBacklight: true, scheduleContrast: true)
        let result = ScheduledHardware.plan(
            displays: [builtIn], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )
        XCTAssertTrue(result.writes.isEmpty)
        XCTAssertTrue(result.state.brightness.isEmpty)
        XCTAssertTrue(result.state.contrast.isEmpty)
    }

    func testBuiltInWithoutBacklightFallsThroughToBrightnessOnly() {
        // No backlight API: brightness rides the software fallback, but contrast stays
        // DDC-only and skips the built-in regardless.
        let builtIn = context(isBuiltIn: true, hasControllableBacklight: false, scheduleContrast: true)
        let result = ScheduledHardware.plan(
            displays: [builtIn], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )
        XCTAssertEqual(
            result.writes,
            [ScheduledHardware.Write(displayID: 1, control: .brightness, target: 90)]
        )
    }

    func testDisablingScheduleClearsTrackingSoReEnablingReEmits() {
        let noon = 12 * 60
        let on = ScheduledHardware.plan(
            displays: [context()], schedule: schedule, minuteOfDay: noon,
            state: ScheduledHardware.State()
        )
        let off = ScheduledHardware.plan(
            displays: [context(scheduleBrightness: false)], schedule: schedule,
            minuteOfDay: noon, state: on.state
        )
        XCTAssertTrue(off.writes.isEmpty)
        XCTAssertTrue(off.state.brightness.isEmpty)

        // Re-enabling re-emits even though the target value never changed.
        let backOn = ScheduledHardware.plan(
            displays: [context()], schedule: schedule, minuteOfDay: noon, state: off.state
        )
        XCTAssertEqual(backOn.writes.count, 1)
    }

    func testContrastIsPlannedIndependentlyOfBrightness() {
        let both = context(scheduleBrightness: true, scheduleContrast: true)
        let result = ScheduledHardware.plan(
            displays: [both], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )
        XCTAssertEqual(result.writes.count, 2)
        XCTAssertTrue(result.writes.contains(
            ScheduledHardware.Write(displayID: 1, control: .contrast, target: 75)
        ))
    }

    func testContrastSkipsDisplaysWithoutDDC() {
        // A non-DDC external can't take a contrast write, so the planner must not emit one
        // (nor track it) even with the schedule on.
        let nonDDC = context(hasControllableContrast: false, scheduleContrast: true)
        let result = ScheduledHardware.plan(
            displays: [nonDDC], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )
        XCTAssertFalse(result.writes.contains { $0.control == .contrast })
        XCTAssertTrue(result.state.contrast.isEmpty)
    }

    func testClearingFailedControlReEmitsOnlyThatControl() {
        let both = context(scheduleBrightness: true, scheduleContrast: true)
        let initial = ScheduledHardware.plan(
            displays: [both], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )

        var brightnessFailed = initial.state
        brightnessFailed.clear(displayID: 1, control: .brightness)
        let brightnessRetry = ScheduledHardware.plan(
            displays: [both], schedule: schedule, minuteOfDay: 12 * 60,
            state: brightnessFailed
        )
        XCTAssertEqual(
            brightnessRetry.writes,
            [ScheduledHardware.Write(displayID: 1, control: .brightness, target: 90)]
        )

        var contrastFailed = initial.state
        contrastFailed.clear(displayID: 1, control: .contrast)
        let contrastRetry = ScheduledHardware.plan(
            displays: [both], schedule: schedule, minuteOfDay: 12 * 60,
            state: contrastFailed
        )
        XCTAssertEqual(
            contrastRetry.writes,
            [ScheduledHardware.Write(displayID: 1, control: .contrast, target: 75)]
        )
    }

    func testClearingAllAfterDisplayRefreshReemitsUnchangedTargets() {
        let both = context(scheduleBrightness: true, scheduleContrast: true)
        let initial = ScheduledHardware.plan(
            displays: [both], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )

        var refreshedState = initial.state
        refreshedState.clearAll()
        let refreshed = ScheduledHardware.plan(
            displays: [both], schedule: schedule, minuteOfDay: 12 * 60,
            state: refreshedState
        )

        XCTAssertEqual(refreshed.writes, initial.writes)
    }

    /// `clearAll` is what keeps the map from growing across reconnects, so it must drop *every*
    /// display's entry — not just the one being re-planned.
    func testClearingAllDropsEveryDisplaysTracking() {
        let token = ScheduledHardware.EventToken(
            activeEvent: schedule.events.first,
            timelineEvents: schedule.events
        )
        var state = ScheduledHardware.State()
        state.brightness = [
            1: .init(target: 90, eventToken: token),
            2: .init(target: 80, eventToken: token),
        ]
        state.contrast = [2: .init(target: 70, eventToken: token)]
        state.clearAll()
        XCTAssertTrue(state.brightness.isEmpty)
        XCTAssertTrue(state.contrast.isEmpty)
    }

    func testEqualTargetsStillEmitAtPhaseBoundaryOnlyOnce() {
        var display = context(scheduleContrast: true)
        display.preferences.dayBrightness = 70
        display.preferences.sunsetBrightness = 70
        display.preferences.dayContrast = 60
        display.preferences.sunsetContrast = 60

        let before = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: 19 * 60 + 59,
            state: ScheduledHardware.State()
        )
        let boundary = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: 20 * 60,
            state: before.state
        )
        XCTAssertEqual(boundary.writes.count, 2)
        XCTAssertEqual(Set(boundary.writes.map(\.control)), Set([.brightness, .contrast]))

        let nextTick = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: 20 * 60,
            state: boundary.state
        )
        XCTAssertTrue(nextTick.writes.isEmpty)
    }

    func testDuplicatePhaseEventsHaveDistinctTokens() {
        let duplicateSunset = ResolvedSchedule(
            events: [
                .init(minute: 420, phase: .sunset),
                .init(minute: 600, phase: .daytime),
                .init(minute: 1_200, phase: .sunset),
                .init(minute: 1_260, phase: .bedtime),
            ],
            dayStartMinutes: 600,
            sunsetMinutes: 1_200,
            bedtimeStartMinutes: 1_260,
            wakeMinutes: 420,
            transitionMinutes: 0,
            followsSun: true,
            sunsetSqueezed: false
        )
        var display = context()
        display.preferences.sunsetBrightness = 55

        let evening = ScheduledHardware.plan(
            displays: [display], schedule: duplicateSunset, minuteOfDay: 1_200,
            state: ScheduledHardware.State()
        )
        let predawn = ScheduledHardware.plan(
            displays: [display], schedule: duplicateSunset, minuteOfDay: 420,
            state: evening.state
        )
        XCTAssertEqual(predawn.writes.map(\.target), [55])
    }

    func testCrossMidnightEqualTargetBoundaryEmits() {
        var preferences = AppPreferences.defaults
        preferences.coolStartMinutes = 60
        preferences.sunsetStartMinutes = 1_200
        preferences.warmStartMinutes = 1_380
        preferences.transitionMinutes = 0
        let wrapped = ResolvedSchedule.setTimes(preferences)
        var display = context()
        display.preferences.nightBrightness = 77
        display.preferences.dayBrightness = 77

        let before = ScheduledHardware.plan(
            displays: [display], schedule: wrapped, minuteOfDay: 59,
            state: ScheduledHardware.State()
        )
        let boundary = ScheduledHardware.plan(
            displays: [display], schedule: wrapped, minuteOfDay: 60,
            state: before.state
        )
        XCTAssertEqual(boundary.writes.map(\.target), [77])
    }

    func testTimelineRevisionCanEmitOrSynchronizeEqualCurrentTarget() {
        var revisedPreferences = AppPreferences.defaults
        revisedPreferences.sunsetStartMinutes += 5
        let revised = ResolvedSchedule.setTimes(revisedPreferences)
        let initial = ScheduledHardware.plan(
            displays: [context()], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )

        let automatic = ScheduledHardware.plan(
            displays: [context()], schedule: revised, minuteOfDay: 12 * 60,
            state: initial.state
        )
        XCTAssertEqual(automatic.writes.map(\.target), [90])

        let userEdit = ScheduledHardware.plan(
            displays: [context()], schedule: revised, minuteOfDay: 12 * 60,
            state: initial.state,
            timelineRevisionPolicy: .synchronizeWhenTargetUnchanged
        )
        XCTAssertTrue(userEdit.writes.isEmpty)
        let nextTimer = ScheduledHardware.plan(
            displays: [context()], schedule: revised, minuteOfDay: 12 * 60,
            state: userEdit.state
        )
        XCTAssertTrue(nextTimer.writes.isEmpty)
    }

    func testCollapsedTieProducesOneBoundaryToken() {
        var preferences = AppPreferences.defaults
        preferences.sunsetStartMinutes = preferences.coolStartMinutes
        preferences.transitionMinutes = 0
        let tied = ResolvedSchedule.setTimes(preferences)
        XCTAssertEqual(tied.events.filter { $0.minute == preferences.coolStartMinutes }.count, 1)

        let before = ScheduledHardware.plan(
            displays: [context()], schedule: tied,
            minuteOfDay: preferences.coolStartMinutes - 1,
            state: ScheduledHardware.State()
        )
        let boundary = ScheduledHardware.plan(
            displays: [context()], schedule: tied,
            minuteOfDay: preferences.coolStartMinutes,
            state: before.state
        )
        XCTAssertEqual(boundary.writes.count, 1)
        let sameMinute = ScheduledHardware.plan(
            displays: [context()], schedule: tied,
            minuteOfDay: preferences.coolStartMinutes,
            state: boundary.state
        )
        XCTAssertTrue(sameMinute.writes.isEmpty)
    }

    func testValueOnlyRevisionWritesOnlyWhenCurrentRoundedOutputChanges() {
        var display = context()
        let initial = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: 12 * 60,
            state: ScheduledHardware.State()
        )

        display.preferences.nightBrightness = 1
        let inactiveEdit = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: 12 * 60,
            state: initial.state
        )
        XCTAssertTrue(inactiveEdit.writes.isEmpty)
        XCTAssertEqual(inactiveEdit.state, initial.state)

        display.preferences.dayBrightness = 89
        let activeEdit = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: 12 * 60,
            state: inactiveEdit.state
        )
        XCTAssertEqual(activeEdit.writes.map(\.target), [89])

        let equalRounded = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: 12 * 60,
            state: activeEdit.state
        )
        XCTAssertTrue(equalRounded.writes.isEmpty)
    }

    func testFadeTargetEditThatRoundsToSameOutputStaysQuiet() {
        var display = context()
        let firstFadeMinute = schedule.events.first(where: { $0.phase == .sunset })!.minute + 1
        let initial = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: firstFadeMinute,
            state: ScheduledHardware.State()
        )
        display.preferences.sunsetBrightness -= 1
        let roundedEqualEdit = ScheduledHardware.plan(
            displays: [display], schedule: schedule, minuteOfDay: firstFadeMinute,
            state: initial.state
        )
        XCTAssertTrue(roundedEqualEdit.writes.isEmpty)
        XCTAssertEqual(roundedEqualEdit.state, initial.state)
    }
}
