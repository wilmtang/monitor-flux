# Codebase audit remediation plan — 2026-08-11

- Status: **Active — 15 of 24 findings closed**
- Scope: bugs, hardware-safety invariants, performance, engineering quality, accessibility, and UX
- Audit baseline: commit `fe94006e35abe953c72363fb468715481a6834c8` plus the pre-existing
  dirty working tree (25 modified files; 385 insertions, 174 deletions)
- Production changes made by this audit: **MF-01 topology write barrier implementation, MF-02
  completion-aware connection-scoped DDC executor, MF-03 baseline fail-closed I/O, MF-04 retryable
  gamma restoration implementation, MF-05 physical/profile gamma ownership, MF-06 transactional
  hardware preview implementation, MF-07 native-backlight accepted-state handling, MF-08 safety-floor
  restoration, MF-09 recorder ownership
  implementation, MF-10 test-launch isolation, MF-12/MF-16 solar/location provenance, MF-13/MF-14
  schedule event ownership/value-sensitive editing, MF-15 preview/live built-in routing parity, and
  MF-17/MF-18 shortcut validation/conflict hardening, MF-20 bounded fallback execution,
  MF-21 bounded popup implementation, MF-22 accessible reorder implementation, MF-23
  corrupt-settings recovery, and MF-11 scoped hardware-write failure/Retry implementation**
  (implementation evidence is tracked in the closure
  ledger; the original audit baseline below remains unchanged)

## Executive summary

The current unit suite is green, but it does not exercise the stateful boundaries where most of
the risk lives: queued hardware work, display-identity churn, private-framework failures, preview
restoration, global input capture, or launch-time persistence. The audit confirmed **24 findings**:

- **11 P1 findings** that can send stale or unintended hardware writes, lose gamma restoration
  ownership, strand a temporary preview, leave a display black, swallow global input, mutate real
  preferences during verification, or give no usable feedback when a write fails.
- **11 P2 findings** covering schedule correctness, shortcut validation, solar/location behavior,
  unbounded subprocesses, popup reachability, accessibility, and corrupt-preference recovery.
- **2 P3 performance findings** covering synchronous capability discovery and linear place queries;
  their paths are confirmed, but wall-clock costs must be measured before choosing asynchronous
  execution or an index.

The first remediation theme is ownership. DDC commands need bounded, generation-scoped execution;
gamma state needs physical-display identity and retryable restoration; schedule previews and
shortcut recording need explicit sessions. These should be fixed before feature work because each
is a cross-surface transaction whose current cleanup depends on mutable state.

## Severity and closure rules

- **P1 — fix before release or further hardware-control expansion.** Affects hardware safety,
  recovery, global input, persistent state, or a primary feature's truthfulness.
- **P2 — fix in the next hardening cycle.** Confirmed correctness, performance, accessibility, or
  recovery defect with a narrower trigger.
- **P3 — measure, then fix if the acceptance budget is exceeded.** Source proves an unbounded or
  linear path, but not a user-visible latency on supported hardware.

A finding is not closed by a code diff alone. Closure requires the listed regression proof, all
baseline gates, and an update to the closure ledger near the end of this document. Tests using fake
backends prove ownership and ordering; they do not prove real DDC, gamma, DisplayServices, keyboard,
or assistive-technology behavior.

## Audit method and baseline evidence

- Inventoried 65 Swift source files and 29 Swift test files (17,606 lines including tests).
- Traced display refresh, DDC, native brightness, gamma, scheduling/preview, preferences, location,
  shortcut registration/recording, window/popup, and diagnostics data flows.
- Adversarially checked failure, focus-loss, hotplug/ID-reuse, same-value phase, cross-midnight,
  malformed-import, slow-backend, many-display, and stale-result cases.
- Counted the bundled place data: 33,934 cities and 33,791 ZIP centroids in a 70,799-line, 2.3 MB
  resource.
- Ran `swift test`: **275 tests passed, 0 failures**.
- Ran `swift build -Xswiftc -warnings-as-errors`: **passed**.
- At audit time, did **not** run `./script/build_and_run.sh --verify`: MF-10 proved that the command
  could persist real preferences and terminate another MonitorFlux process. After MF-10 remediation,
  the isolated verifier and all four smoke scenarios passed; see the closure ledger.

## Findings

### MF-01 — P1 — Display reconfiguration is not a hardware-write barrier

**Evidence.** Wake and display callbacks only schedule a delayed refresh in `AppStore.swift`
(lines 261–280 and 366–386). During the 400 ms/1.5 s quiet period, the follow timer still runs at
lines 1408–1431 and the schedule/gamma timer still runs at lines 2070–2093. DDC jobs capture the old
`DisplayInfo` and later execute without a topology-generation check at lines 2337–2390. Service
invalidation happens only when the delayed refresh reaches lines 579–617.

**Trigger and impact.** Wake, unplug, or dock/KVM switch while a timer or drag has
work in flight. Stale work may access stale handles/LUTs during the advertised settle interval. If
WindowServer reuses a `CGDirectDisplayID`, an old request can target the replacement monitor.

**Remediation.** Add an explicit topology lifecycle state and generation. Enter settling as soon as
sleep/reconfiguration begins. Gate every hardware-writing gateway—not only the automatic gamma,
schedule, and follow passes, but also user-driven DDC, gamma/software-brightness, and native-backlight
paths. Cancel pending throttle work; tag executor work with a connection token containing generation,
routing/effective ID, and persistent display key; drop stale work before backend access. Retain
desired changes and replay them in the settled reconcile only when their connection token still owns
the display; otherwise drop/report them. The settled refresh becomes the single reconcile that
clears the barrier. A system call already entered cannot be canceled, so the barrier must wait for
it to quiesce and ignore its completion/state before N+1 becomes authoritative.

**Regression proof.** Hold the executor immediately before backend entry, enqueue generation N,
begin reconfiguration, then release it; assert N is dropped before the backend call and only N+1
applies. Separately hold an already-entered N backend call, begin reconfiguration, and assert its
completion is ignored before one authoritative N+1 reconcile. Fire both timers during settling and
assert zero new writes. Invoke direct user-action DDC, gamma, and native-backlight gateways during
settling; assert no immediate writes and replay only for a surviving token. Cover two identical-EDID
displays whose live keys are disambiguated as the base and `#2`, with different routing IDs; neither
command may be coalesced into the other.

### MF-02 — P1 — The DDC throttle has no completion-aware backpressure

**Evidence.** `DDCWriteScheduler.swift` (lines 24–53) limits callback submission to one per 45 ms,
but each callback appends another closure to the serial `ddcQueue` in `AppStore.swift`
(lines 1733–1766 and 2337–2390). A failing arm64 write takes at least four 20 ms retry delays in
`Arm64DDCBackend.swift` (lines 246–270), already slower than the producer. Linked contrast multiplies
the submitted work across displays.

**Trigger and impact.** Drag on a slow/failing monitor. Intermediate values can keep reaching the
monitor after release, the final value settles late, unrelated controls wait behind the backlog,
and queued closures grow for the duration of the drag. Cancelling the UI scheduler does not cancel
work already appended to `ddcQueue`.

**Remediation.** Replace callback-only throttling with connection-scoped latest-pending state keyed
by `(topology generation, routing/effective ID, persistent display key, control)`. Feed those keys
through one globally serialized executor: at most one backend call globally and one latest-pending
command per key. Preserve leading and final trailing writes, enforce topology generations, and
schedule keys fairly. Preserve the 45 ms minimum start interval per connection/control key even for
a fast backend; bounding pending work is not permission to write at mouse-event rate, while unrelated
keys must not inherit each other's throttle delay. The full connection token also fences reconnect/
order swaps of serial-less identical monitors.

**Regression proof.** Submit 100 values to a slow/failing fake backend. Assert bounded pending work,
far fewer than 100 backend calls, final value 100, no post-final stale value, cross-key fairness,
`maximumConcurrentBackendCalls == 1`, and complete invalidation on a topology-generation change.
With a controlled clock and fast backend, assert at least 45 ms between starts for the same key while
retaining the leading/final trailing values, and no artificial 45 ms wait between unrelated keys.
Two identical-EDID displays with distinct suffixed live keys and routing IDs must each receive their
own final write.

### MF-03 — P1 — Gamma baseline acquisition fails open with a fabricated linear LUT

**Evidence.** `GammaTemperatureService.readTables` returns `nil` on CoreGraphics failure or zero
samples at lines 219–242. `baselineTables` silently substitutes `linearTables()` at lines 209–216,
and that invented baseline is adjusted and written at lines 76–80. Before either operation,
`ensureSessionStarted` globally calls `CGDisplayRestoreColorSyncSettings()` and sets
`didStartSession` at lines 170–183, so even a failed baseline read has already mutated global gamma
state and makes the quit path behave as though an adjustment was written.

**Trigger and impact.** A transient LUT read failure during wake, HDR/profile transition, or on a
display whose transfer table is unavailable. MonitorFlux can overwrite a calibrated nonlinear
profile with an adjusted synthetic linear table, then treat the synthetic table as the restoration
truth.

**Remediation.** Make per-display LUT I/O and the global ColorSync reset injectable. Keep the
crash-recovery reset if required, but model “session reset attempted” separately from “successfully
wrote an adjustment.” Never emit an adjusted table until the actual post-reset baseline is read;
preserve the error, cache no synthetic baseline or applied state, report the affected display, and
retry later. A session that only reset and then failed must not perform a second quit-time reset that
could stomp a newer foreign table.

**Regression proof.** Script reset/read/set/quit separately. A reader failure may record the one
explicit session reset but must produce zero per-display adjustment writes, no baseline/applied
state, and no second reset on immediate quit. A later successful read must produce one adjustment
derived from the real baseline. Also cover a captured baseline followed by a failed table write and
define the conservative restoration/retry state for that error.

### MF-04 — P1 — Failed per-display gamma restoration is forgotten

**Evidence.** `restoreDisplays` uses `try?` for `setTables` and then unconditionally deletes the
baseline, applied adjustment, and last-written table in `GammaTemperatureService.swift`
(lines 185–198).

**Trigger and impact.** Disable warmth/software dimming on one display while its restore call fails
transiently. The display can remain modified while the UI says it is off, and the service has thrown
away the only baseline and bookkeeping needed to retry.

**Remediation.** Model restore as pending ownership. Clear state only after a successful write.
Retain and retry transient failures; drop without writing only when topology reconciliation proves
that the owned physical display is gone. Surface the failure near the affected control.

**Regression proof.** Fail the first restore and succeed the second. Assert ownership remains
pending after failure, the UI reports it, a later reconcile retries, and state clears only after
success. Then fail restoration for A, remove A, reuse its numeric ID for B, and prove A's pending
baseline is discarded without ever being written to B.

### MF-05 — P1 — Gamma ownership is keyed by recyclable routing IDs

**Evidence.** Gamma baselines, applied adjustments, and last-set tables are keyed only by
`CGDirectDisplayID` in `GammaTemperatureService.swift` (lines 33–37). `DisplayIdentity.swift`
(lines 7–13) correctly documents that those IDs churn and are reassigned. `refreshDisplays` does not
reconcile gamma ownership when a persistent identity changes under the same effective ID, and
`invalidateApplied` deliberately retains baselines even after an ICC-profile change
(`GammaTemperatureService.swift`, lines 102–110 and `AppStore.swift` lines 1918–1928).

**Trigger and impact.** Atomic monitor A→B replacement, dock/KVM switch, or mirror-topology change
where the numeric effective ID is reused. B can receive gamma composed from A's calibrated baseline;
restoration can later write A's baseline to B. On the same physical display, selecting a different
ICC profile can likewise be followed by reapplication composed from the old profile's baseline.

**Remediation.** Key gamma baseline ownership by stable physical/mirror identity plus active
ColorSync-profile identity, not topology generation. Use generation only to fence queued operations:
making it part of the owner would recapture MonitorFlux's already-adjusted LUT on an ordinary
refresh. Before reading, comparing, applying, or restoring, reconcile routing-ID/profile ownership.
Migrate the journal when the same physical/profile target remains. If an old mirror target remains
live but leaves the effective set, restore it before releasing ownership; discard without writing
only when that physical owner is absent. Capture every newly effective target's clean baseline before
adjusting it. On an explicit profile-change event—not a generic dirty-LUT read that could be another
app—capture the new clean profile baseline before reapplying.

**Regression proof.** Apply to `(id: 7, identity: A)`, then refresh directly to
`(id: 7, identity: B)`. Assert B is read before any write and never receives A's adjustment or
baseline. Cover mirror-master replacement too. Also refresh A from generation N to N+1 and prove
its original baseline remains authoritative rather than recapturing the adjusted LUT. Change A from
profile P to Q and prove Q is read cleanly before any adjustment derived from it. Cover mirrored
A → unmirrored A+B and master A → B while A remains live: retained targets migrate, departing live
targets restore, and new targets never capture an adjusted LUT.

### MF-06 — P1 — Hardware schedule preview is not a restoration transaction

**Evidence.** The hardware chart issues transient DDC writes through `AppStore.swift`
(lines 2030–2050). While `schedulePreviewMinute` is non-nil, live schedule application exits at
lines 2103–2111. Schedule toggles and targets mutate at `DisplayDetailView.swift` lines 438–467 and
648–691; routing/floor changes enter through `DisplayDetailView.swift` lines 384–427 and
`AppStore.swift` lines 882–903 and 2204–2212. Cleanup at `AppStore.swift` lines 1977–1985 and
2053–2058 reconstructs restoration from the *current* preferences. If the schedule was disabled,
`ScheduledHardware.swift` (lines 90–105) emits no write.

**Trigger and impact.** Scrub to another time, then disable scheduled brightness/contrast or change
the brightness route before leaving the pane. The chart can disappear, later cleanup has no old
target to restore, and the monitor remains at a supposedly temporary firmware value. The display
pane also lacks the Schedule pane's visible “Previewing … / Reset” affordance.

**Remediation.** Give preview an explicit session journal keyed by the same connection token as DDC
execution, containing the last commanded/planned live components. This is not a readback snapshot:
under the accepted no-DDC-readback boundary, a physical-button override made before/during preview
cannot be recovered. End and restore the planned live target *before* routing/floor mutations. When
disabling a schedule, restore and adopt that last live component as the unscheduled manual value so
the physical display and newly revealed popup value agree. End preview before enabling any schedule,
including a sibling control, so a global session never lacks that control's current-time journal
entry. Target edits are different: recompute the held preview minute without restoring on every drag
tick; if the edit changes the computed current-time live output, rebase the journal's eventual
restore target, while inactive/no-op edits retain it. Restoration must not otherwise depend on later
preferences. Because the preview minute is global, show one shared “Previewing … / Reset” row for the
display's Schedule section instead of duplicating controls beside each chart. If product requirements
demand actual firmware restoration, scope a safe VCP read path separately.

**Regression proof.** Cover brightness and contrast schedule-off both with and without preview;
contrast-on during a brightness preview and brightness-on during a contrast preview; route change,
floor change, active/inactive/no-op target edits, display removal, and focus loss.
Assert the popup/manual value matches the post-disable hardware command, current-output edits rebase
restoration, inactive/no-op edits do not, preview values never persist, and target drags do not cause
restore/reapply flicker. For hybrid brightness below the handoff, assert both hardware and gamma
manual components match after disabling. Cover identical-EDID connection tokens and document the
physical-button/readback limitation. Capture the display pane in safe mode to verify the single
temporary-state row and Reset affordance.

### MF-07 — P1 — Failed native brightness writes become fictitious observed state

**Evidence.** `NativeBrightnessBackend.setBrightness` returns a Boolean at lines 48–54, but
`AppStore.setNativeBrightness` caches the requested value first, discards the result, and then runs
Follow built-in brightness at lines 767–778. `currentBuiltInBrightnessLevel` prefers that optimistic
cache at lines 799–803.

**Trigger and impact.** DisplayServices rejects a write because of stale identity, private API
behavior, or a transient failure. The slider/OSD claims success and follower monitors can receive
real DDC changes based on a level the built-in panel never reached.

**Remediation.** Inject the native backend. In live mode, record the requested value as
write-accepted—not read-back observation—and fan out only after setter success. On failure, attempt a
hardware re-read. If that also fails, keep the last observed/write-accepted value authoritative, do
not cache the failed request, and suppress follower fanout. Keep safe-mode simulation explicit and
separate from live state.

**Regression proof.** A failed fake setter with a successful re-read must retain/report the observed
level and produce no follower write. Failed set plus failed read must keep the last observed or
write-accepted level, never cache the failed request, suppress fanout, and expose a keyed failure. A
successful write should update the acknowledged state once and fan out once without claiming
physical readback.

### MF-08 — P1 — Turning off “Allow dimming to black” does not restore its safety floor

**Evidence.** `setDimToBlack` only changes the flag and conditionally reapplies a schedule in
`AppStore.swift` (lines 895–903 and 2204–2212). The 15% rule in `HybridBrightness.swift`
(lines 34–38 and 135–141) clamps mapping, not the already-persisted `gammaBrightness`.

**Trigger and impact.** Dim a software/hybrid display below 15%, including zero, then turn the
option off while the display is not scheduled. The LUT remains below the promised readable floor—
possibly black—while the slider now merely maps that state to its left edge.

**Remediation.** Treat true→false as a state-transition invariant. Clamp the current software
component to the default floor and reconcile once; for a scheduled display, preserve the unified
target while re-splitting it under the new floor.

**Regression proof.** Test 0→15, sub-floor→15, above-floor unchanged, software-only and hybrid
routes, plus an active schedule whose unified target is preserved.

### MF-09 — P1 — Shortcut recording has no exclusive owner or focus lifecycle

**Evidence.** Every `ShortcutRecorder` row owns independent `isRecording` and monitor state at
lines 31–32. Starting overwrites one global media callback and stopping any armed row clears it at
lines 180–235 and `AppStore.swift` lines 1391–1400. Window focus loss only clears schedule preview
(`AppStore.swift`, lines 306–316). While armed, `KeyboardControlService.swift` (lines 164–178)
swallows managed media keys system-wide. Carbon registrations remain live during recording through
`AppStore.refreshHotKeys` and `HotKeyCenter.update`.

**Trigger and impact.** Switch apps while armed and the next media key can still be swallowed and
assigned. Arm row A then B and both can look active; A can release B's capture. Trying to re-record
an already registered Carbon shortcut can fire its old display action instead of reaching the
recorder.

**Remediation.** Add one store-owned recording session with a UUID/owner and cancellation callback.
Starting a session cancels the previous owner; ending requires the matching token. Cancel on main
window/app resignation and close. Suspend Carbon registrations during recording, then restore the
latest validated map.

**Regression proof.** Test takeover, stale-token stop, focus loss, close, media capture, and Carbon
suspend/restore with fake registrars. In safe mode, use AXPress to verify two-row takeover and the
focus/close visuals; safe mode registers no Carbon hotkeys, so it cannot prove suppression. Verify
the suspension contract with a fake registrar, then exercise an existing binding and media-key
capture only in an explicitly controlled live hardware/input test; the old action must never fire.

### MF-10 — P1 — Verification and screenshot launches can persist real preferences

**Evidence.** `persistenceSuppressed` omits safe/verify, snapshot, and forced onboarding cases in
`AppStore.swift` (lines 192–207). `showOnboarding` persists `hasSeenOnboarding` at lines 1324–1330;
the app delegate invokes it for fresh profiles or `MONITORFLUX_SHOW_ONBOARDING=1` in
`MonitorFluxApp.swift` (lines 149–157). `build_and_run.sh --verify` sets only safe mode, waits, and
kills the app at lines 152–160. App initialization can also normalize/seed/reapply preferences, and
`WindowCoordinator.swift` line 98 enables AppKit frame autosave in the same standard defaults domain.

**Trigger and impact.** Verify on a fresh profile, capture onboarding, or run a safe screenshot
while schedule-derived component state changes. A test can consume onboarding or overwrite real
settings. Safe mode isolates hardware writes, not user data. The script also terminates any running
MonitorFlux instance before building.

**Remediation.** Add a single explicit test-launch contract such as
`MONITORFLUX_SUPPRESS_PERSISTENCE=1`, automatically enabled for verify, smoke, snapshots, forced
onboarding, and mock fixtures. Use an isolated whole defaults suite/domain for automated launches,
including AppKit's frame-autosave keys—not just the MonitorFlux preference blob. Keep interactive
`--safe` persistence behavior separately documented.

**Regression proof.** Snapshot the entire real standard defaults domain before and after each
verifier and assert it is byte-identical, including `NSWindow Frame MonitorFluxMainWindow`. On a
fresh isolated domain, assert onboarding and window restoration render without changing the real
domain or consuming the isolated seen flag. Verify scripts must target only the process they
launched.

### MF-11 — P1 — Hardware write failures are invisible where the action occurs

**Evidence.** DDC sliders persist desired values before asynchronous writes at `AppStore.swift`
(lines 1769–1831). Failures update one global, coalesced `ddcMessage` at lines 2337–2425. That string
is rendered only in `DiagnosticsView.swift` (lines 92–97); popup and display-detail controls do not
show it. Native brightness currently does not report failure at all (MF-07). A later success from a
different display/control can replace the shared message.

**Trigger and impact.** Cable/KVM failure, disconnect during drag, rejected DDC command, or native
setter failure. The thumb and saved desired value move while the screen does not, so the product
presents intent as accepted state and gives the user no recovery at the point of failure.

**Remediation.** Track requested/write-accepted/write-failed state per connection token and control;
without readback, “accepted” must not be labeled physically confirmed. Keep published state
equality-gated: do not publish requested/accepted changes at drag frequency, and coalesce success at
the settled write so this fix cannot reintroduce slider lag. Show a restrained inline “Couldn't
apply” state with one scoped Retry action. Preserve desired state if that is the product choice, but
label it distinctly from the last backend-accepted command; unrelated successes must not erase the
error. Coalesce the accessibility announcement to once per failure episode.

**Regression proof.** Inject keyed DDC/native failures and assert the right popup/detail control
retains the error, other successes do not clear it, Retry is scoped, drag ticks do not produce
equal-value publishes, and VoiceOver receives exactly one announcement for the episode. Use
identical-EDID displays with distinct suffixed live keys/routing IDs to prove their failure states do
not collide. Add a non-writing launch fixture that seeds the failure state for light/dark
screenshots; safe mode short-circuits the hardware backends, so a failing backend fake alone cannot
render that state.

### MF-12 — P2 — Follow-sunset rejects valid cross-midnight solar events

**Evidence.** `SolarCalculator.swift` reduces rise/set instants to minute-of-day and rejects every
`sunrise >= sunset` pair at lines 77–87. The schedule engine is deliberately circular in
`ColorSchedule.swift` (lines 465–470). `SolarCalculatorTests.swift` (lines 40–53) currently encodes
the invalid linear-order premise. The existing `(latitude: 0, longitude: 179, date: 2026-03-20,
system zone: UTC)` fixture is a deterministic counterexample: before minute reduction, the same
equations yield an ordered sunrise around `2026-03-19 18:09 UTC` and sunset around
`2026-03-20 06:16 UTC`; reducing them to 18:09 and 06:16 makes the guard discard a valid roughly
12-hour day merely because it crosses the Mac's midnight.

**Trigger and impact.** A high-latitude summer location whose sunset falls after civil midnight,
or a pinned distant place expressed in the Mac's current time zone. Valid solar events become nil
and Follow-sunset silently falls back to manual anchors.

**Remediation.** Define and implement the location/date contract explicitly: “follows Seattle” means
the current civil solar day at the stored place, with its sunrise/sunset instants converted to the
Mac's current clock for the circular schedule. Persist or otherwise provide the place's IANA zone,
preserve absolute event dates/day offsets through validation, and reserve nil for true polar
day/night or calculation failure—not wrapped clock ordering.

**Regression proof.** Replace the longitude-179/UTC fallback premise with expected non-nil wrapped
results and assert the absolute rise precedes set. Add a genuine northern-latitude cross-midnight
case, fixed-instant Seattle↔Tokyo date-boundary cases, normal mid-latitude dates, both place/system
DST boundaries, and true polar day/night.

### MF-13 — P2 — Equal adjacent phase targets do not end a manual override

**Evidence.** `ScheduledHardware.State` stores only numeric targets in
`ScheduledHardware.swift` (lines 42–47), and the planner emits only when that number changes at
lines 90–117. The display UI promises “A manual change holds until the next phase” in
`DisplayDetailView.swift` (lines 475–482).

**Trigger and impact.** Give Daytime and Sunset the same target, manually change the raw control
during Daytime, then cross Sunset. No write is emitted at the phase boundary, so the manual override
can survive until a later numerically different phase.

**Remediation.** Track both computed target and a concrete event token such as
`(event minute, phase, timeline-event revision)`. The revision derives only from resolved timeline
event identity—not display target/value edits—so it cannot make an inactive target edit force a
write. Phase alone is insufficient because a solar schedule can contain two `.sunset` events around
the pre-dawn bridge. Emit once at each event boundary even when adjacent targets are equal, while
continuing to suppress minute-by-minute duplicates inside a phase/fade segment.

**Regression proof.** Plan immediately before and after an equal-valued phase boundary; require one
boundary reset write and none on the following unchanged tick. Cover brightness and contrast,
duplicate-phase events, cross-midnight transitions, collapsed/tied events, a timeline revision that
changes event identity without changing the numeric target, and a value-only revision that does not.

### MF-14 — P2 — Editing an inactive target cancels the current override and sends no-op traffic

**Evidence.** Every schedule target mutation calls `reapplySchedule` in `DisplayDetailView.swift`
(lines 648–691). It clears the control's current tracking and applies the current-time target in
`AppStore.swift` (lines 2191–2202), even when the edited phase is inactive or the rounded integer did
not change. `updateDisplayPreferences` (lines 1039–1052) does not return whether it changed state.

**Trigger and impact.** At noon, drag Night—or generate repeated drag ticks that round to the same
integer. The current manual override is cancelled before the next phase, and avoidable DDC work is
submitted even though the edited value cannot affect the current output.

**Remediation.** Make preference mutation report change. Compare the computed output at “now”
before/after the edit, and reapply only when the current result changes or the schedule/routing is
explicitly toggled. When a timeline edit changes the active event token but not current output,
advance the planner's token without emitting so the next timer does not undo the manual override.
Do not invalidate for equal rounded values.

**Regression proof.** Editing Night at noon emits no write and preserves a manual override. Editing
an active endpoint/fade emits exactly one only when the rounded before/after current output differs;
an edit whose interpolation still rounds to the same integer emits none. A timeline-only token change
with equal current output must update state silently and remain quiet on the next timer tick.

### MF-15 — P2 — Preview and live scheduling disagree for software-only built-ins

**Evidence.** Live scheduling skips only a built-in with a controllable native backlight in
`ScheduledHardware.swift` (lines 73–105), allowing software scheduling when DisplayServices is
unavailable. `SchedulePreview.swift` filters out *every* built-in at lines 94–100, and
`SchedulePreviewTests.swift` (lines 154–164) codifies that blanket skip.

**Trigger and impact.** On a built-in panel without native backlight control, enable software
brightness scheduling and scrub its chart. The live schedule later changes gamma brightness, but
the visible preview does nothing.

**Remediation.** Pass `hasControllableBacklight` into preview context and share the live routing
predicate. Skip only built-ins whose real backlight macOS owns.

**Regression proof.** A native-controllable built-in produces no preview brightness; a software-only
built-in produces the same gamma component as live scheduling.

### MF-16 — P2 — Invalid pinned coordinates silently become pinned Seattle

**Evidence.** `AppPreferences.normalized` replaces invalid latitude/longitude and related labels at
lines 474–489 but leaves `locationFollowsDevice` unchanged. That flag represents deliberate pinning
at lines 390–393, and `AppStore.applyLocation` refuses device fixes while false at lines 426–435.

**Trigger and impact.** Import/load invalid coordinates with `locationFollowsDevice == false`.
Normalization silently substitutes the shipped Seattle coordinates but preserves the pinned
provenance, so future authorized fixes are ignored and the user stays on a place they never chose.

**Remediation.** When rejecting the coordinate pair, reset its entire provenance atomically:
coordinates, name, dismissal receipt, and `locationFollowsDevice` to the default. Surface a
typed recovery notice in the Schedule Location section: “The saved location was invalid. Choose a
location or use this Mac's location.” Keep one notice across relaunch until the user dismisses it or
chooses a valid location; include the same fact in an import summary without duplicating cards.

**Regression proof.** Invalid pinned current and legacy JSON normalize to default coordinates with
cleared metadata and `locationFollowsDevice == true`; valid pinned locations remain pinned. Assert
the recovery notice survives relaunch, has an accessible label/dismiss action, renders the approved
copy in light/dark safe-mode fixtures, handles both authorized and denied Location states honestly,
clears explicitly, and re-arms for a later distinct recovery.

### MF-17 — P2 — Imported shortcuts bypass the modifier safety rule

**Evidence.** The recorder requires a modifier at `ShortcutRecorder.swift` (lines 247–257), but
`GlobalShortcut` accepts synthesized Codable values without validation (lines 8–12).
`AppPreferences.decodeHotkeys` accepts current and legacy data at lines 597–616, normalization does
not validate bindings, and `HotKeyCenter.swift` (lines 62–70) registers any nonempty key code even
with zero modifiers.

**Trigger and impact.** Load a malformed or hand-edited backup containing a bare ordinary key.
MonitorFlux can register it globally and turn normal typing into display hardware actions.

**Remediation.** Centralize shortcut validation at decode/import and again before registration:
allowed key-code range, allowed modifier mask, at least one Carbon modifier, managed media codes,
and known action keys. Disable invalid entries and report them rather than silently “repairing” to a
different action. In Keyboard, show one recovery notice such as “An unsafe shortcut was disabled.
Choose a shortcut with a modifier,” retained until dismissed or the binding is replaced.

**Regression proof.** Malformed current and legacy JSON with bare/unknown keys or modifier bits
must never reach a fake registrar. Valid Command+A (key code zero plus modifier) must remain valid.
Render the persisted recovery notice with a non-writing fixture; verify copy, dismissal/replacement
clearing, light/dark screenshots, and the warning's accessibility label/action.

### MF-18 — P2 — Duplicate shortcuts remain active with unstable ownership

**Evidence.** `HotkeyBindings.swift` (lines 46–67) flags duplicate media owners but still installs
the last dictionary iteration's owner. `HotKeyCenter.swift` (lines 53–78) attempts duplicate Carbon
registrations in dictionary order, so the first successful action wins and only later failures are
marked. `ShortcutRecorder.swift` (lines 43–46) also labels all conflicts as “another app,” even for
an internal ambiguity.

**Trigger and impact.** Assign the same media or keyboard combination to two actions. Which
brightness, contrast, warmth, or volume action fires can vary with iteration/registration order.

**Remediation.** Build a deterministic reverse ownership map before registration. Mark every owner
of an ambiguous combination and activate none until resolved. Distinguish “used by another
MonitorFlux action” from an external registration conflict and name both actions.

**Regression proof.** Build identical bindings in reversed insertion order; both owners must be
flagged, no active route/registration may exist, and the UI message must identify internal versus
external conflict.

### MF-19 — P3 — Capability discovery performs synchronous system enumeration on the main actor

**Evidence.** `AppStore` is `@MainActor`, and `refreshDisplays` synchronously calls CoreAudio and DDC
capability discovery at lines 579–617 and 688–713. `AudioCapabilityService.swift` (lines 58–116)
enumerates devices and performs several property calls per device. `Arm64DDCBackend.swift`
explicitly calls its IORegistry walk slow at lines 80–81 and performs recursive discovery at lines
143–162 and 315–372. The toolbar calls refresh directly. The blocking path is confirmed; its
duration is not yet measured, so this is P3 rather than a claimed user-visible stall.

**Trigger and impact.** Launch, wake, hotplug, or Refresh with many audio devices or a complex
dock/IORegistry tree. Window/menu interaction shares the actor until enumeration completes, and a
late result would have no generation check if discovery were simply moved off-main naively.

**Remediation.** First add release-build signposts and separate CoreAudio/IORegistry budgets. If a
provider exceeds its budget, move only that provider to a serialized utility executor and publish an
atomic capability/restoration result only if its refresh generation still owns the topology.
Preserve last-known controls during refresh only while the connection token still matches, and
generation-gate their writes so sliders do not disappear/reappear. For a new/changed connection,
show one fixed-height “Detecting controls…” placeholder; allow one bounded transition to real
controls on first discovery, while refreshes of the same connection keep geometry fixed.

**Regression proof.** Record CoreAudio and IORegistry distributions in a release build with a
representative dock/device set and make an explicit keep/offload decision for each. If offloaded, a
delayed fake discovery must not block a main-actor sentinel; generation N must not publish or accept
a write after N+1; dependent restore writes must wait for the winning result. Snapshot first-load
and refresh-in-progress states to prove the one bounded initial transition and stable same-connection
refresh geometry. Any provider that fails its budget is not closed until its offload is implemented,
generation/UI tests pass, and the post-fix release measurement meets the budget.

### MF-20 — P2 — The Intel `ddcctl` fallback has no deadline or output bound

**Evidence.** `DDCCommandLineBackend.swift` (lines 98–130) launches the process, reads combined
stdout/stderr to EOF, and waits without a deadline or size cap. All later DDC commands share the
same serial execution path.

**Trigger and impact.** `ddcctl` hangs in a driver call or emits unbounded output. The entire DDC
pipeline can stall indefinitely while queued commands and captured output consume memory.

**Remediation.** Add a short explicit deadline with terminate then kill escalation, cap retained
diagnostics to a tail, close pipes deterministically, and let the keyed executor continue with
subsequent commands. Keep `ddcctl` optional.

**Regression proof.** Use helper executables that sleep past the deadline and emit beyond the cap.
Assert bounded completion, bounded diagnostic bytes, child termination, and recovery of the next
command.

### MF-21 — P2 — The popup's display list can grow beyond the screen with no scroll path

**Evidence.** `QuickControlsView.swift` uses one fixed-width `VStack` for the whole popup at
lines 14–45 and another unbounded `VStack` for every card at lines 303–339. `DisplayService.swift`
(lines 21–43) can enumerate 16 and retry for more displays, while the safe mock hook caps coverage
at four (`AppStore.swift`, lines 715–742). Footer Settings/Quit rows live below the cards.

**Trigger and impact.** Several DDC displays, especially with speaker controls, or a short screen.
Lower cards and the Settings/Quit footer can fall outside the visible frame with no scrolling path.

**Remediation.** Keep header/Warmth/footer fixed and put only the card region in a screen-aware,
height-capped `ScrollView`. Extend mock fixtures beyond four and add drag autoscroll without
destabilizing the menu-bar anchor. Define the supported geometry as an `NSScreen.visibleFrame` of at
least 320×500 pt: the whole panel must remain inside it, with header/footer visible and cards
scrollable.

**Regression proof.** First extend the safe mock/layout harness beyond four displays. Exercise 1, 4,
8, 16, and 24 mixed cards non-visually for the 320×500 pt boundary, footer reachability, AX order,
and autoscroll/reorder. After MF-10 closes, reserve activating
`MONITORFLUX_OPEN_POPUP=1` window-ID captures for the 1-card and 24-card boundary cases instead of
five GUI relaunches; assert each panel is inside `NSScreen.visibleFrame`, traverse to the last card
and footer, then dismiss it. A background launch is not valid proof because the popup may never
appear.

### MF-22 — P2 — Display reordering is pointer-only

**Evidence.** The only reorder affordance is an image with `DragGesture` and “Drag to reorder” help
in `QuickControlsView.swift` (lines 427–447). Persistence happens only at drag completion at
lines 347–363. There is no accessibility action, context command, or keyboard move operation.

**Trigger and impact.** VoiceOver, Full Keyboard Access, Switch Control, motor impairment, or any
user unable to perform precise dragging. The ordering feature is unavailable.

**Remediation.** Add Move Up/Move Down accessibility actions and an actual focusable keyboard
command/button backed by the same pure order mutation; a context menu alone does not satisfy Full
Keyboard Access. Expose a label and position such as “Studio Display, 2 of 4,” retain focus after a
move, announce the new position, and disable boundary actions.

**Regression proof.** Test boundaries and persistence in the pure planner; inspect the label,
positional value, and named AX actions; manually verify focus retention, announcements, VoiceOver,
Switch Control, and Full Keyboard Access across a scrolled multi-display list.

### MF-23 — P2 — Corrupt preferences have no user-visible recovery path

**Evidence.** `PreferencesStore.load` stashes undecodable bytes under a private UserDefaults key and
returns defaults at lines 12–28. The next normal save writes defaults to the primary key. No store
state or settings/diagnostics UI exposes that recovery occurred or lets the user export the exact
backup bytes.

**Trigger and impact.** Decoder regression, truncated defaults, or incompatible hand edit. The user
sees all settings reset with no explanation; the recoverable blob is hidden behind developer
tooling and can be overwritten by another corrupt load.

**Remediation.** Return a typed load result (`loaded`, `missing`, `recoveredFromCorrupt`) carrying a
stable backup identifier. In General ▸ Backup, keep one `WarningCard` visible until the user chooses
the outcome-oriented “Keep Defaults” action or successfully imports a recovered file; defaults are
already loaded, so “Reset” would be misleading. “Export Original Settings…” preserves evidence but
does not resolve the warning. Never include raw preferences in automatic diagnostics; export only on
explicit user action.

**Regression proof.** Load corrupt bytes into an isolated suite, assert exact byte preservation and
no overwrite, render the warning in General ▸ Backup across relaunch, export identical bytes, and
prove export leaves it visible. Clear it only through Keep Defaults or successful recovery/import.

### MF-24 — P3 — Place queries perform repeated linear work on the UI actor

**Evidence.** Parsing is detached once in `AppStore.loadedPlaceIndex` (lines 470–485), but
`LocationField` calls `index.search` synchronously on every query change at lines 90–95 and
122–124. `PlaceIndex.search` scans city records at lines 218–234 and `nearest` scans all records at
lines 240–255. Naming and timezone tasks are started from the main-actor store at
`AppStore.swift` lines 491–538. The index contains 33,934 cities.

**Trigger and impact.** Rare/missing city prefixes, partial/no-match ZIP text, and rapid typing
repeatedly scan city records. Raw-coordinate selection, exact-ZIP result naming, device-fix naming,
and repeated `refreshLocationMismatch` calls can trigger a full nearest-place scan. Exact ZIP
centroid retrieval itself is dictionary-backed; its subsequent nearest-city naming is not. Static
complexity is confirmed; exact latency on the bundled release build has not been measured, so this
remains P3 rather than a claimed freeze.

**Remediation.** First add release-build signposts/benchmarks and separate typing/nearest budgets.
If the typing budget is exceeded, debounce and build a folded-word prefix index. If the nearest
budget is exceeded, build a spatial index for coordinate/ZIP/fix naming and timezone lookups. Move
immutable query work to an actor/detached service with cancellation/generation where either budget
requires it; do not treat a prefix index as closing the nearest path.

**Regression proof.** Benchmark common and worst-case city-prefix searches—including partial ZIP
and no-match typing—separately from coordinate/exact-ZIP/nearest-place scans and repeated mismatch
refreshes against the full resource. Assert stale results cannot overwrite newer text/location and,
for any offloaded path, prove query work does not block a main-actor sentinel.

## Cross-cutting engineering work

The 2,460-line `@MainActor AppStore` constructs concrete display, DDC, native brightness, audio,
gamma, shade, OSD, location, window, scheduler, and queue dependencies. Pure planners are well
tested, but the confirmed issues sit in the orchestration between them. Avoid a broad rewrite;
add the smallest injection seams needed by each work unit:

1. `DisplayTopologyGeneration` / lifecycle gate.
2. Keyed DDC executor protocol with slow/failing fakes.
3. Gamma table I/O protocol and identity-aware ownership journal.
4. Native brightness protocol exposing read and typed write result.
5. Preview-session and shortcut-recording coordinators.
6. Isolated preferences suite and typed load result.
7. Measured capability/query providers with generation ownership, added only where a budget fails.

Normal CI currently runs only `swift test`. After the launch verifier is isolated, add
warnings-as-errors and the safe bundle/launch check to pull requests so packaging/resource mistakes
are found before a release tag. Do not add a hardware-writing CI path.

## Execution order and independently committable work

1. **Isolate test launches (MF-10).** Add the persistence contract and isolated-domain proof so the
   remaining UI gates are safe to run.
2. **Create hardware fakes and topology ownership (MF-01).** Add generation/lifecycle state and the
   injection seams later hardware work needs.
3. **Replace the DDC submission pipeline (MF-02, MF-20).** Bound work, preserve leading/trailing
   behavior, add timeouts, then integrate topology invalidation.
4. **Repair gamma ownership (MF-03, MF-04, MF-05).** Fail closed, make restore retryable, and bind
   baselines to physical/mirror identity.
5. **Make preview transactional (MF-06, MF-15).** Journal/restore the last planned live values
   independently of mutable prefs, align live/preview routing, and add the visible Reset affordance.
6. **Repair brightness state transitions (MF-07, MF-08, MF-11).** Separate requested,
   backend-accepted, and—where available—observed state; enforce the floor and surface keyed errors.
7. **Fix schedule semantics (MF-13, MF-14).** Track event ownership and invalidate only when the
   current computed output changes.
8. **Harden shortcuts (MF-09, MF-17, MF-18).** Central recorder session, boundary validation, and
   fail-closed duplicate resolution.
9. **Fix solar/location provenance (MF-12, MF-16).** Define place/system date-zone conversion,
   preserve event dates, and normalize the entire location source atomically.
10. **Make the popup scalable and accessible (MF-21, MF-22).** Scroll the cards, keep actions pinned,
    add non-pointer reordering, and screenshot the result.
11. **Add preference recovery UX (MF-23).** Typed recovery state plus explicit export.
12. **Measure performance paths (MF-19, MF-24).** Budget CoreAudio, IORegistry, city-prefix, and
    nearest-place work separately; offload/index only paths that exceed their budget.
13. **Raise CI gates.** Add warnings and isolated safe launch after every preceding local gate is
    deterministic.

Each step should be a focused, bisectable commit with its own tests. Do not combine unrelated UI
polish, architecture cleanup, or release work.

## Verification matrix

| Surface | Required automated proof | Required manual/physical proof |
| --- | --- | --- |
| Pure planners and migrations | `swift test` plus the focused cases above | None |
| Build quality | `swift build -Xswiftc -warnings-as-errors` | None |
| Test-launch isolation | Whole-domain before/after comparison; launched-PID ownership | Confirm currently running app is not terminated |
| Topology barrier | Automatic/user DDC/gamma/backlight fakes, pre-entry/in-flight/token-replay tests | Wake, unplug, KVM, and input during settling |
| DDC executor | Slow/fast/failing fakes, per-key 45 ms spacing, bounded queue, final, generation, fairness, timeout | arm64 and Intel/fallback monitor; drag, failure, unplug/KVM, reconnect |
| Gamma ownership | Injected reset/read/write failures, retry journal, ID/mirror/profile change | Calibrated profiles, wake/HDR/profile change, unplug/replacement, quit restore |
| Native backlight/follow | Failed/success fake backend and no-fanout-on-failure | Built-in slider plus follower monitor |
| Preview/schedule | Connection-scoped transaction tests for every mutation and event boundary | Real DDC restoration after scrub, focus loss, schedule off, route change |
| Shortcuts | Fake Carbon/media registrars, imports, duplicates, session tokens | Existing binding re-record, app switch, media keyboards, Accessibility |
| Popup and recovery UI | Safe mock fixtures, snapshot assertions, AX action inspection | Built-in-screen screenshots, short display, VoiceOver, Full Keyboard Access |
| Location/solar | Deterministic absolute-date/place-zone/system-zone fixtures | Traveling copy across place/system date boundaries |
| Capability/place performance | Release signposts, separate budgets, conditional stale-generation tests | Representative dock/audio inventory and UI typing responsiveness |

After implementation, the baseline handoff gates are:

```sh
swift test
swift build -Xswiftc -warnings-as-errors
./script/build_and_run.sh --verify
```

Run the verifier only after MF-10 is closed. UI changes also require an actual window screenshot,
not just the geometry smoke check. Hardware-safe runs cannot close the physical-proof column.

## Intentional non-findings and accepted boundaries

- `ScheduledHardware.State.clearAll()` on display refresh is correct: reconnect can reset monitor
  firmware without changing the numeric target.
- Serializing DDC access is a sound hardware-safety choice. MF-02 requires bounded coalescing, not
  uncontrolled parallel monitor writes.
- `GammaPlan` correctly excludes virtual displays and deduplicates mirror sets through the effective
  target in the inspected paths.
- No DDC read-back is a documented product limitation. MF-06 can therefore restore only the last
  planned value, and MF-11 concerns ignored/hidden write failure rather than continuous read-back.
- Serial-less identical-monitor preference ambiguity is already documented and cannot be solved
  without a stronger identity signal.
- The slight `MonitorSlider` endpoint jump is explicitly documented as an accepted feel choice;
  it is not reopened here. The popup-hint collapse bounce is likewise an accepted AppKit limitation.
- Main-window AppKit ownership and activation ordering match the documented nonactivating-order →
  Dock-policy flip → activation invariant; historical blank/duplicate window bugs are not reopened.
- Safe mode suppresses gamma/DDC/backlight writes in the inspected paths. It does **not** isolate
  persisted preferences or prove real hardware, focus, accessibility, private frameworks, or LUT
  restoration.

## Proof gaps

- No real DDC, gamma, native backlight, KVM/hotplug, Accessibility, VoiceOver, or keyboard delivery
  was exercised by this documentation-only audit.
- UI remediation was inspected in isolated light/dark safe-mode fixtures. These captures prove
  layout/copy only, not backend delivery, real focus, or assistive-technology behavior.
- Release probes on the current built-in-only host measured CoreAudio at 0.057 ms p95 and a forced
  external-display IORegistry walk at 8.910 ms p95, both below the explicit 25 ms/provider budget.
  MF-19 still needs a representative dock plus display-audio device run before closure. Full-resource
  place queries measured 0.393 ms p95 common, 1.035 ms no-match, 1.020 ms partial ZIP, and at most
  0.050 ms for exact ZIP/coordinate/nearest paths, below the 8 ms/query budget; MF-24 is closed.
- Private DisplayServices/IOAVService behavior can vary by macOS and hardware. Fake-backend success
  is necessary but not sufficient evidence.
- The original audit's launch-verification hold is closed by MF-10. Safe launches still do not prove
  real hardware, focus, accessibility, private-framework, or LUT-restoration behavior.

## Closure ledger

| ID | Owner | Status | Required closing evidence |
| --- | --- | --- | --- |
| MF-01 | Codex | Implemented; physical proof open | Reconfiguration enters a generation barrier immediately; DDC connections invalidate synchronously, already-entered work quiesces with stale completion ignored, and settled refresh is the single replay. Schedule/follow/gamma/preview/shade/native user gateways are gated; native intent replays only by surviving stable key. Scheduler hold/entered-generation tests pass; physical wake/hotplug/KVM and direct gamma/backlight instrumentation remain open. |
| MF-02 | Codex | Implemented; real-hardware proof open | Completion-aware executor keeps one active globally and one latest pending per full generation/routing/effective/persistent/control key, rotates noisy keys fairly, preserves leading/final values and 45 ms per-key start spacing, and isolates suffixed identical-EDID keys. Six slow/fast/invalidation/fairness tests pass; a real slow/failing drag remains open. |
| MF-03 | Codex | Closed 2026-08-11 | Injectable reset/read/write boundary; read failure performs no synthetic or adjusted write, owns no baseline/applied state, and quit does not reset again. A later real nonlinear read succeeds without another reset; ambiguous failed writes retain the real baseline for retry/quit restoration. Five service tests pass. |
| MF-04 | Codex | Implemented; UI/identity proof open | Per-display restore clears ownership only after success, retains failed baseline/applied state, reports failure in gamma status, and retries to success. Near-control error UI and A→B recyclable-ID proof remain coupled to MF-05/MF-11 and open. |
| MF-05 | Codex | Closed 2026-08-11 | Gamma journals bind to stable physical identity plus deterministic ICC fingerprint and migrate across routing changes. Eleven service tests cover direct A→B ID reuse, same-owner refresh, profile P→Q, mirrored→unmirrored, master A→B with live restore, and pending-restore discard before route reuse. |
| MF-06 | Codex | Implemented; matrix/physical proof open | `HardwarePreviewJournal` captures connection-scoped live targets once, rebases owned current outputs, restores before schedule/routing/floor changes, discards on topology loss, and exposes one Previewing/Reset row. Eighteen preview/journal tests and the isolated light fixture pass; the full store schedule-off/sibling/route matrix and real DDC restore remain open. |
| MF-07 | Codex | Closed 2026-08-11 | Injectable native backend boundary distinguishes write acceptance from readback. Success updates once without a read; set failure re-reads once, never caches the request, and suppresses follower fanout; set/read failure retains the last authoritative level. OSD reads authoritative state, a keyed Retry warning is exposed, three fake tests and the light safe-mode fixture pass. |
| MF-08 | Codex | Closed 2026-08-11 | `HybridBrightnessTests` covers black/sub-floor/above-floor restoration plus hybrid/software scheduled-position preservation; `setDimToBlack` clamps unscheduled gamma and re-routes active schedules. |
| MF-09 | Codex | Implemented; physical proof open | `ShortcutRecordingSessionTests` covers takeover/stale-token/cancel; window/app resignation and close cancel; fake registrar proves suspend/restore. Still requires controlled live existing-binding/media-key re-record proof before closure. |
| MF-10 | Codex | Closed 2026-08-11 | `LaunchEnvironmentTests`; production-domain/PID before-after verifier probe; isolated `--verify` and all four smoke scenarios passed. Automated launches use distinct bundle IDs, suppress store/AppKit persistence, and terminate only their returned PID. |
| MF-11 | Codex | Implemented; backend/AX proof open | Requested preferences remain distinct from last backend-accepted values; failures key by the full connection/control token, unrelated success cannot clear them, only settled success publishes, one failure episode yields one announcement, and Retry is scoped in popup/detail. Journal tests and isolated light/dark detail fixtures pass; injected AppStore backend plus live VoiceOver proof remain open. |
| MF-12 | Codex | Closed 2026-08-11 | Solar events retain ordered absolute instants, use the stored place civil date, then map onto the Mac clock. Longitude-179, Reykjavik wrap, Seattle/Tokyo boundary, place/output DST, normal, and polar fixtures pass. |
| MF-13 | Codex | Closed 2026-08-11 | Planner state owns the concrete active event plus resolved-event revision; brightness/contrast equal-target boundaries, duplicate sunset phases, collapsed ties, cross-midnight wrap, and revision policy are covered. |
| MF-14 | Codex | Closed 2026-08-11 | Preference mutation reports no-ops; target edits plan without invalidation, so inactive and equal-rounded fade edits stay quiet while changed current output emits once; equal-output timeline edits synchronize ownership silently. |
| MF-15 | Codex | Closed 2026-08-11 | `SchedulePreviewTests` proves native-backlight built-ins stay untouched and software-only built-ins receive the same gamma route as live scheduling. |
| MF-16 | Codex | Closed 2026-08-11 | Invalid coordinates atomically reset name/zone/pinning/dismissal and arm persisted recovery; valid selection/dismissal clears it; import summary and honest Location status remain visible; AX copy and light/dark fixtures verified. |
| MF-17 | Codex | Closed 2026-08-11 | Current/legacy normalization and registrar boundary reject bare/out-of-range/unknown values while preserving Command+A; persistent warning dismissal/replacement paths, AX label, and light/dark fixtures verified. |
| MF-18 | Codex | Closed 2026-08-11 | Reversed-order Carbon and media duplicates activate none; partner-aware internal copy differs from external conflicts; safe-mode internal/external fixtures visually verified. |
| MF-19 | Codex | Measured; representative-device proof open | Gated release probe defines 25 ms/provider p95 budgets. Current host: CoreAudio 0.057 ms p95; forced external IORegistry walk 8.910 ms p95 (max 10.549 ms), so no offload is justified here. Repeat with a representative dock and display-audio device before closure. |
| MF-20 | Codex | Closed 2026-08-11 | `BoundedProcessRunner` enforces a 2 s deadline, TERM/KILL escalation, an 8 KiB diagnostic tail, and deterministic pipe closure; sleep/noisy-child/recovery subprocess tests pass. |
| MF-21 | Codex | Implemented; interaction proof open | Only the display-card region scrolls within a measured 320 pt cap/short-screen budget; header, Warmth, and footer stay fixed. Safe mocks extend to 24; 1/4/8/16/24 320×500 layout tests pass; window-ID captures verify a compact 1-card panel and the 24th card with header/footer still visible. Manual drag-autoscroll and AX-order traversal remain open. |
| MF-22 | Codex | Implemented; manual assistive-tech proof open | Reorder grip is focusable, exposes position plus disabled boundary-aware Move Up/Down actions, accepts keyboard Up/Down, retains focus by stable card identity, announces the new position, and persists through the same pure one-step mutation (8 drag/reorder tests pass). VoiceOver, Switch Control, and Full Keyboard Access proof remains open. |
| MF-23 | Codex | Closed 2026-08-11 | Typed load results preserve exact immutable incident bytes and ID across saves/relaunch; export stays pending, stale resolution is ignored, and only Keep Defaults or a successfully decoded import resolves it. General ▸ Backup warning/copy/actions and AX label were visually verified in isolated light/dark fixtures. |
| MF-24 | Codex | Closed 2026-08-11 | Gated full-resource release probe defines an 8 ms/query p95 budget. Common/no-match/partial-ZIP searches measured 0.393/1.035/1.020 ms p95; exact ZIP, coordinate, direct nearest, and mismatch-nearest were ≤0.050 ms p95. No offload/index is justified, so stale-result machinery is not introduced. |
