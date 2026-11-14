# Codebase Audit & Remediation Plan — 2026-10-23

- **Original audit:** 2026-10-23, against `7730a8bd6e43ef160a10b4c16f0c9109da6fbdb7`.
- **Revalidated:** 2026-10-24, against `d22353a5dfd9f334393e8e112b08607f92e84415` (`main`). The only changes between those commits are audit documentation; the source discrepancies below are not explained by intervening fixes.
- **Scope of this revision:** verify all 18 existing findings, correct their evidence and priorities, and replace unsafe or incomplete fixes. No application source or normal test-suite changes. The original audit remains available in commit `d22353a`.
- **Status:** planning revision; F-01–F-08, F-10–F-12, and F-14–F-18 have since been implemented, with F-13 folded into F-15 (see the ledger in section 6). Native keyboard/VoiceOver proof for the UI findings and render profiling for F-10 remain open. With the external display reconnected, `./script/build_and_run.sh --verify` exits 0 at `476a0d5` (449 tests, 2 skipped), and the F-14/F-18 follow-up changes were captured in background UI-test mode (dark, default zoom and zoom step 5). “Reproduced” below means reproduced with fake I/O or safe-mode state, not on physical display hardware.
- **Related constraints:** [design notes](../DESIGN.md), [August audit](codebase-audit-2026-08-11.md), and [October 10 follow-up](codebase-audit-2026-10-10.md). Preserve the single gamma writer, physical/profile ownership, DDC serialization, safe mode, and the prohibition on automatic built-in backlight writes.

## 1. Revalidation findings

The original **P0 permanent topology deadlock is not established**. The scheduler's callback bug is real, but the store invalidates pending commands before registering its idle barrier. The original stale-refresh explanation also overlooks `topologyRefreshRevision`, which advances before the early return and rejects stale completions. A different explicit-refresh quiet-period bypass is reproducible.

`F-09` cites functions absent from both the original audited tree and the current tree. Withdraw its IORegistry refactor. `F-03` incorrectly describes explicit restore and session-start cleanup; the verified problem is lost deferred restoration across a session reset. `F-04` misidentifies the user-facing restore call path. `F-05` describes a nonexistent recovery method and outdated retry timing.

| Priority / disposition | Count | IDs |
| --- | ---: | --- |
| P0 | 0 | None substantiated |
| P1 — hardware-state / barrier correctness | 3 | F-02, F-03, F-05 |
| P2 — bounded correctness, lifecycle, interaction | 8 | F-01, F-06, F-07, F-08, F-11, F-14, F-15, F-16 |
| P3 — dormant helper, optimization, presentation | 5 | F-04, F-10, F-12, F-17, F-18 |
| Withdrawn | 1 | F-09 |
| Deferred optional refactor | 1 | F-13 |

Priorities apply to the corrected scope below. Source-confirmed accessibility gaps still need native accessibility inspection; this review does not claim exact VoiceOver announcements from SwiftUI source alone.

## 2. Verification performed for this revision

| Check | Current result | Limits |
| --- | --- | --- |
| `swift test` | 355 tests, 2 optional host probes skipped, 0 failures | Existing regression suite; not evidence that all audit findings are false |
| `swift build -Xswiftc -warnings-as-errors` | Passed | Native arm64 build only |
| `./script/build_and_run.sh --verify` | Passed, exit 0 | Isolated safe-mode launch and preference-persistence guard; not a visual or hardware test |
| Documentation checks | 36 local links valid; all 18 IDs retained; priority counts consistent; `git diff --check` passed | Documentation and audit evidence only |
| Isolated `AuditRevalidationTests` | 9 characterization probes, 0 failures | Assert current behavior, including defects; see reproducible evidence below |
| `MONITORFLUX_RUN_PERFORMANCE_PROBES=1 swift test -c release --filter AuditPerformanceProbeTests` | 2 tests, 0 failures | Read-only provider/query probes on this host, 2 detected/probed displays |

The initial sandboxed `swift test` failed before tests ran because the Clang module cache was not writable. The successful run used approved compiler-cache access. No real gamma, DDC, or backlight writes were used. Store probes use safe mode; service probes inject fake LUT I/O.

Current release-probe measurements (milliseconds):

| Probe | p50 | p95 | max |
| --- | ---: | ---: | ---: |
| CoreAudio capability | 0.060 | 0.075 | 0.079 |
| DDC capability discovery | 8.104 | 9.891 | 10.051 |
| Common place search | 0.333 | 0.383 | 0.428 |
| No-match search | 0.814 | 0.884 | 0.928 |
| Partial ZIP search | 0.788 | 0.871 | 0.964 |
| Exact ZIP search | 0.037 | 0.042 | 0.046 |
| Coordinate search | 0.040 | 0.045 | 0.149 |
| Nearest place | 0.038 | 0.047 | 0.057 |
| Nearest timezone | 0.036 | 0.040 | 0.045 |

The original October 23 smoke-test and timing results are historical claims, not rerun results. No window-layout change was made, so this revision did not rerun the GUI smoke suite, take screenshots, or exercise VoiceOver. Existing performance probes do not measure Canvas rendering or `DisplayService.listDisplays()` latency.

### Reproducible characterization evidence

The [probe source](evidence/audit-2026-10-24-probes.swift) is an audit attachment outside SwiftPM's source/test paths. It uses the existing `withSafeAppStore` helper. Run it against the source revision above in an isolated package copy:

```sh
probe_root="$(mktemp -d /tmp/monitor-flux-audit.XXXXXX)"
cp Package.swift "$probe_root/"
cp -R Sources Tests "$probe_root/"
cp docs/plans/evidence/audit-2026-10-24-probes.swift \
  "$probe_root/Tests/MonitorFluxTests/AuditRevalidationTests.swift"
swift test --package-path "$probe_root" --filter AuditRevalidationTests
```

The F-08 probe requires a connected built-in display and supplies a fake backlight reader. These probes deliberately encode pre-fix behavior; invert the defect assertions into normal regression tests when implementing fixes. A passing characterization is **not closure**.

## 3. Corrected findings and fix plans

### F-01 — P2 — Pending-write invalidation can strand an existing idle callback

**Disposition:** scheduler defect reproduced; original P0 app-deadlock impact rejected.

**Evidence:** [DDCWriteScheduler.swift](../../Sources/MonitorFlux/Services/DDCWriteScheduler.swift), `whenIdle` (88), `replaceValidConnections` (99), `pump` (130), and `finish` (189). A throttled pending command can exist without an active command. Register an idle callback, invalidate its connection, and the queue becomes empty without reaching `finish`, the only callback-draining path. The audit's `earliestReadyDate()` and `finish(key:token:result:)` do not exist.

**Reachability correction:** [AppStore.swift](../../Sources/MonitorFlux/Stores/AppStore.swift), `refreshDisplays` (712) and `beginTopologySettlement` (742), invalidate before `whenIdle`. The probe reproduces the generic stranded callback but also proves the equivalent safe-store refresh finishes. An already-active command still reaches `finish`. Do not describe all hardware controls as permanently deadlocked without an actual store-level reproducer.

**Smallest safe fix:** centralize idle notification and invoke it whenever mutation/pumping transitions to no active or pending work. Clear callbacks before invoking them. Define reentrancy: if one callback queues new work, preserve remaining callbacks until the scheduler is idle again; nested callbacks must not overtake already-registered ones. Keep the 45 ms leading/trailing throttle and global serialization intact.

**Acceptance:** deterministic long-throttle or injected-clock regression for invalidating pending-only work; callbacks fire exactly once in registration order; reentrant enqueue/registration is safe; active invalidation waits for worker completion. Retain the safe-store counterexample and existing fairness/throttle tests.

### F-02 — P1 — Explicit refresh bypasses an outstanding topology quiet period

**Disposition:** original stale-generation claim disproved; replaced with a narrower reproduced barrier violation.

**Evidence:** [AppStore.swift](../../Sources/MonitorFlux/Stores/AppStore.swift), `scheduleDisplayRefresh` (465), `refreshDisplays` (712), `beginTopologySettlement` (742), `finishTopologyRefresh` (760). `topologyRefreshRevision` increments before the `topologyIsSettling` guard, and the finishing closure checks that revision. Two held direct refreshes correctly reject the first completion. The older October 10 fix and `testNewDisplayCallbackKeepsBarrierClosedWhenOldDDCBecomesIdle` already cover stale callbacks.

The actual gap is `scheduleDisplayRefresh(afterWake: true)` followed immediately by `refreshDisplays()`: with DDC idle, the barrier opens synchronously instead of respecting the outstanding 1.5 s wake quiet period. Normal reconfiguration uses 400 ms, not the audit's 500 ms. The scheduled refresh remains queued and can run again later. Toolbar refresh and preference replacement can take the direct entry point.

**Smallest safe fix:** make explicit refresh requests honor the latest pending quiet deadline. Separate requesting a refresh from executing a settled inventory pass if necessary; one completion owns the newest revision. Preserve the separate meanings of route generation and refresh revision. Removing the existing guard or incrementing the route generation more often does not fix this deadline bypass.

**Acceptance:** injected clock/inventory and recording hardware sinks cover direct refresh during both 400 ms and 1.5 s windows, overlapping callbacks, held DDC work, preference replacement, and termination. No inventory becomes authoritative and no gamma/DDC/backlight/shade replay occurs before the latest deadline and DDC quiescence. A manual refresh outside a pending quiet period still completes promptly.

### F-03 — P1 — A new gamma session can discard a failed deferred mirror restore

**Disposition:** reproduced with fake LUT I/O; replace the original blanket snapshot-clearing fix.

**Evidence:** [GammaTemperatureService.swift](../../Sources/MonitorFlux/Services/GammaTemperatureService.swift), `apply` (99), `restoreIfWritten` (194), `ensureSessionStarted` (254), `reconcileDisplayOwnership` (271), and `restoreIfNeeded` (385).

Corrections to the original account:

- `restoreIfWritten()` already clears `mirroredSnapshots`, and `ensureSessionStarted()` also clears them.
- Parked mirror-child baselines are intentional: the October 10 fix retains them so an unmirrored child does not recapture an already-adjusted table. A restore after unmirroring is not by itself proof of an invalid write.
- `ensureSessionStarted()` runs before every non-cached target's baseline acquisition, not only when that target has no baseline. The asserted “already-processed targets wiped mid-loop” sequence was not demonstrated.

**Reproduced failure:** warm independent A/B → mirror B under A → turn output neutral. A restores and `didAttemptSessionReset` becomes false while B remains parked. Unmirror B and fail its restore. Enable warmth only for A while B's restore still fails. `apply` attempts B's restore, then starts a new session for A; `ensureSessionStarted` clears B's pending baseline after a global reset with no success result. Once B becomes writable again, subsequent neutral applies no longer retry it. The probe's no-op reset models the API's lack of verified per-display restoration; it does not establish how a particular monitor behaves.

**Smallest safe fix:** define session completion in terms of owned restoration obligations, including parked children and failed restores, rather than only an empty active-baseline map. Retain same-owner/profile pending restores until successful restoration or verified loss of ownership; do not discard them because a global reset was attempted. Start a fresh session only at a safe boundary, before target iteration. Make explicit restore and neutral apply follow a documented policy for parked children. Preserve the existing prohibition on writing mirror children, recycled routes, or obsolete profile baselines.

**Acceptance:** fake-I/O sequence above with failed/no-op global recovery and eventual successful B restore; Off → unmirror; Off → On before unmirror; both routing-ID orders; profile/owner replacement; explicit restore and termination; no extra reset or repeated identical writes. Keep existing mirror-compounding regressions. Physical mirror/wake/profile proof remains open.

### F-04 — P3 — Dormant `restoreColorTables` helper reports unverified success

**Disposition:** source-confirmed helper weakness; original user-flow and urgency overstated.

**Evidence:** [AppStore.swift](../../Sources/MonitorFlux/Stores/AppStore.swift), `restoreColorTables` (2190), `disableColorAndRestore` (2209), and `prepareForTermination` (2172). The helper calls no-argument `restoreIfWritten()`, removes shades, clears `currentTemperature`, and unconditionally reports “Color restored.” It does not clear `gammaConflictDetected`, contrary to the audit. Its only internal caller is the pending-restore branch; the flag is set inside the same helper. No current view calls it.

Diagnostics and the conflict banner call `disableColorAndRestore()`, which sets warmth Off **and** software brightness to 100, letting `reconcileColor` report the service result. Termination already uses a fresh inventory and ownership-aware restore. The helper's stale-route risk is conditional on stale ownership; passing the same cached inventory alone does not prove freshness.

**Smallest safe fix:** first decide whether to remove this dormant path or retain it as an explicit internal restoration API. If retained, return a structured restore result, reconcile authoritative ownership, and align mode/temperature/shade state with the action's semantics. Never reapply desired dimming immediately after an escape hatch intended to neutralize it. Address failed user-visible restoration through F-05, not by routing the button into this helper.

**Acceptance:** call-graph check plus injected restore-failure tests for any retained path; no false success, no old-owner write, no “Off” status alongside active output intent. No new UI or restore policy solely to keep an unused helper alive.

### F-05 — P1 — Neutral-output restore failures have no prompt bounded retry

**Disposition:** source-confirmed integration gap; service retry behavior is covered by existing fake-I/O tests.

**Evidence:** [AppStore.swift](../../Sources/MonitorFlux/Stores/AppStore.swift), `startGammaRecovery` (802), `disableColorAndRestore` (2209), `reconcileColor` (2222), and minute timer (2530); [GammaRecoveryScheduler.swift](../../Sources/MonitorFlux/Services/GammaRecoveryScheduler.swift). Recovery checks every 500 ms for up to **10 seconds**. There is no `runGammaRecoveryPass()` and no 500 ms / 1.5 s / 3.5 s schedule.

When output becomes neutral, failed restores remain in the gamma service, but `preferences.mayWriteGamma` blocks recovery. Ordinary Off transitions do not start recovery either. Another click on `disableColorAndRestore` with already-neutral preferences is equality-gated and does not retry. The periodic timer can eventually retry, but its 60 s interval has 10 s tolerance and run-loop delays; “up to 60 seconds” is not a hard bound.

**Smallest safe fix:** expose explicit failed/pending restore work or a structured apply result. **Do not define `hasPendingRestore` as `!baselines.isEmpty`: healthy active gamma sessions also own baselines.** Arm a bounded restore-retry episode on a new failure or explicit retry, even with desired output neutral. Do not call `start()` on every `reconcileColor`/retry tick: `start` cancels and restarts the deadline, which can turn bounded recovery into indefinite polling. Keep topology-reset observation and restore-only retry semantics distinct; a healthy first topology write still needs late-reset observation.

**Acceptance:** inject gamma service/clock into a non-writing store harness, rather than disabling safe mode with real services. Fail then succeed restoring after Off, including no topology event and repeated explicit restore. Healthy active output must not be labeled pending restore. Repeated failures expire at a fixed deadline; topology change/termination cancels; success clears restore-only work; ownership changes remain fenced. Existing recovery-scheduler tests are necessary but do not establish this store integration.

### F-06 — P2 — Location hint and solar calculation use inconsistent zone sources

**Disposition:** source-confirmed; invalid zone survival reproduced. Original P1 impact and solar-clock description narrowed.

**Evidence:** [AppStore.swift](../../Sources/MonitorFlux/Stores/AppStore.swift), `solarTimes` (488), `resolveStoredLocationTimeZoneIfNeeded` (617), `refreshLocationMismatch` (642); [AppPreferences.swift](../../Sources/MonitorFlux/Models/AppPreferences.swift), `normalized` (473); [ColorSchedule.swift](../../Sources/MonitorFlux/Services/ColorSchedule.swift), `resolved` (108).

The hint always uses the nearest indexed city's zone; the solar calculation uses a valid stored zone or falls back to the output calendar's zone. A valid-coordinate import can retain `Invalid/Zone`, and the legacy resolver only runs for an empty zone. The location zone selects the solar calendar day; sunrise/sunset are still returned in the Mac/output calendar's time. It is inaccurate to say the schedule simply “runs in the foreign timezone.”

**Smallest safe fix:** validate saved zones and have the hint consume the same resolved location zone as the solar path. For missing/invalid zones, reuse one generation-checked offline resolution and refresh the hint when it commits; until then use the same fallback/unknown policy. Merely clearing invalid input and independently looking up a hint preserves the divergence, especially on import. A valid user-selected zone takes precedence over nearest-city inference.

**Acceptance:** selected-city vs nearest-city disagreement, invalid-zone import, empty legacy zone, missing index, same-offset different zones, DST, and stale async completion after a new place/import. Verify both solar date selection and hint dismissal identity, not just `LocationStaleness.check` in isolation. Do not add network geocoding or change pinned coordinates.

### F-07 — P2 — Superseded corrupt settings become unreachable recovery evidence

**Disposition:** reproduced in an isolated defaults suite; original deletion fix rejected as unsafe.

**Evidence:** [PreferencesStore.swift](../../Sources/MonitorFlux/Stores/PreferencesStore.swift), `load` (39), `resolveCorruptRecovery` (105), `pendingCorruptRecovery` (116). A different corrupt payload gets a new blob and current pointer; resolving it removes only that current blob. The first blob remains but the recovery API cannot reach it. The actual pointer key ends in `.corrupt.current`, not `.currentID`.

**Smallest safe fix:** retain an explicit set/order of unresolved recovery incidents and keep each exportable/resolvable by identity, including discovery/migration of existing orphaned prefixed keys. Resolving one incident must not resolve another. Define bounded retention only with an explicit data-retention policy; do not silently delete unexported original bytes on a new corrupt load. That would reverse the August MF-23 evidence-preservation requirement. Keep raw settings out of automatic diagnostics.

**Acceptance:** two different corrupt incidents, repeat of the same bytes, save/relaunch, byte-exact export, resolving an older/current incident, orphan migration, failed recovery import, and explicit discard. Verify both reachability and cleanup; asserting the old blob is immediately nil is the wrong regression test.

### F-08 — P2 — Topology completion reconciles intermediate preference states

**Disposition:** source-confirmed; safe-mode publication ordering reproduced. Actual flicker not measured.

**Evidence:** [AppStore.swift](../../Sources/MonitorFlux/Stores/AppStore.swift), preference observer (48), `finishTopologyRefresh` (760), `applyScheduledHardware` (2563), `seedMissingDisplayPreferences` (2771), `reconcileBuiltInDimming` (2818). The barrier is opened before seeding, normalization, and scheduled software brightness finish. Each color-signature mutation calls `reconcileColor`. The probe observes built-in brightness publications **37 → 100** while seeding a missing external preference. `GammaPlan` consumes that brightness, so this is not merely duplicate method invocation.

**Smallest safe fix:** prepare one final post-topology preference state before committing gamma/shade output. Include all scheduled software-brightness targets, not just seeding and built-in normalization; multiple scheduled displays can also cause intermediate composites. Keep DDC replay behind the settled routing fence. Preserve persistence, schedule target tracking, and no-op publication suppression. Avoid a broad store refactor.

**Acceptance:** recording gamma sink sees only final per-display composite tables after seeding + legacy normalization + multiple software/hybrid schedule targets. Built-in real backlight receives no automatic writes; shade and stored preferences agree. Count actual attempted LUT writes, not only `reconcileColor` calls. Physical flash/flicker proof remains separate.

### F-09 — Withdrawn — Claimed redundant EDID registry functions do not exist

**Evidence:** [DisplayService.swift](../../Sources/MonitorFlux/Services/DisplayService.swift), `makeDisplayInfos` (48), and all of [DisplayIdentity.swift](../../Sources/MonitorFlux/Support/DisplayIdentity.swift). The implementation reads CoreGraphics vendor/model/serial values and `NSScreen.localizedName`; `DisplayIdentity` performs pure key formatting/deduplication. There is no `edidInfo(for:)`, `arm64EDIDInfo(for:)`, `iokitEDIDInfo(for:)`, or `ioKitProductName(for:)` in this source tree.

DDC capability discovery does run on the main actor, but that is a different measured operation. Current p95 is 9.891 ms, below the existing 25 ms provider budget. This neither proves enumeration is free nor establishes a redundant-walk bug. **Remove the single-pass EDID refactor from the execution plan.** Reopen a separately scoped performance issue only with actual whole-refresh/registry call evidence. Do not alter stable display identity on this premise.

### F-10 — P3 — Canvas fill/stroke repeat curve work

**Disposition:** duplicate work confirmed statically; noticeable drag latency not demonstrated.

**Evidence:** [FluxCurveEditor.swift](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift), Canvas (63), fill (185), blend (240), curve (252), path (285); [HardwareScheduleChart.swift](../../Sources/MonitorFlux/Views/HardwareScheduleChart.swift), Canvas (42), fill/curve/path (140–182). Each chart computes its 145-sample path twice per Canvas render. The warmth fill resolves two colors for each of 145 stops. Do not equate a Canvas render with every mouse event or claim a measured 60–120 Hz cost.

**Smallest safe fix:** share a local path within each render and resolve the three appearance-dependent colors once per render. No long-lived cache with incomplete invalidation keys. This does not depend on F-13.

**Acceptance:** before/after render or drag profiling with the same fixture, plus screenshots at light/dark appearances, resize/zoom, and schedule extremes. Unit tests of unchanged schedule math are not render-performance proof. Treat as optional optimization until measured.

### F-11 — P2 — Callback registrations lack an explicit terminal lifetime

**Disposition:** source-confirmed lifecycle risk, not a reproduced normal-session crash or measured leak.

**Evidence:** [HotKeyCenter.swift](../../Sources/MonitorFlux/Services/HotKeyCenter.swift), `update` (56), `installHandlerIfNeeded` (118), and [KeyboardControlService.swift](../../Sources/MonitorFlux/Services/KeyboardControlService.swift), `start` (82), `stop` (121). Carbon installs an unretained self pointer on `GetEventDispatcherTarget()` without a removal path; the center owns active registrations. The media tap also uses an unretained self pointer, and stop removes/disables its source without explicit invalidation. Long-lived production ownership reduces exposure; missing invalidation alone does not prove a CF object leak.

**Smallest safe fix:** add idempotent lifecycle ownership that unregisters tokens/removes Carbon handlers and disables, removes, and invalidates taps before their callback context can disappear. Respect Swift 6 actor isolation: do not assume a nonisolated `deinit` can call a main-actor protocol method. Decide the resource-owner/explicit-stop boundary and compile it before choosing teardown syntax. Preserve restartability and shortcut-recording takeover.

**Acceptance:** fake registrar balances every token across replace/stop/release and rejects callbacks after shutdown; double-stop and restart; native handler/tap lifecycle proof separately. `MediaBindingDispatchTests` tests routing logic and cannot by itself prove CoreFoundation resource cleanup. Do not enable a real media-key tap as part of ordinary unit tests.

### F-12 — P3 — Diagnostics conflict wording and display order drift

**Disposition:** source-confirmed presentation defect, priority reduced.

**Evidence:** [DiagnosticsView.swift](../../Sources/MonitorFlux/Views/DiagnosticsView.swift), UI conflict summary (81–88), `reportText` (254), conflict text (287), display iteration (295). Empty known-app names produce `Gamma conflict: detected ()`; UI and report use raw `store.displays` rather than user order. An unknown LUT writer is not proof that Night Shift is the source.

**Smallest safe fix:** share the conflict summary and use `orderedDisplays` consistently. Do not introduce a full diagnostics model merely to repair two formatting differences.

**Acceptance:** empty/nonempty app names, no conflict, and a reordered display fixture; exact copied text and a settings-window screenshot. If only report formatting changes, test the formatter without creating hardware state.

### F-13 — Deferred — Shared marker extraction is optional supporting work

**Disposition:** duplication confirmed, but it is not an independent user-visible bug.

**Evidence:** `timeMarkers`, `marker`, and `minuteOfDay` in [FluxCurveEditor.swift](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift) (90–162) and [HardwareScheduleChart.swift](../../Sources/MonitorFlux/Views/HardwareScheduleChart.swift) (66–125).

Extract a small shared marker view only if it simplifies F-15. Keep schedule ownership in callers: warmth preview may adopt clock mode, hardware preview must not. Do not block F-15 on a standalone refactor or bundle this with unrelated path-math optimization. If extracted, screenshot and exercise both charts' drag coordinates, preview/reset, and minute updates.

### F-14 — P2 — Shortcut conflicts and row semantics need accessible presentation

**Disposition:** source-confirmed missing explicit semantics/visible row detail; native announcements unverified.

**Evidence:** [ShortcutRecorder.swift](../../Sources/MonitorFlux/Views/ShortcutRecorder.swift), body (35–91), key-cap label (97–158); [KeyboardSettingsView.swift](../../Sources/MonitorFlux/Views/KeyboardSettingsView.swift). Conflict details live only in the icon's `.help`; recorder/menu controls lack action-specific accessibility labels. SwiftUI may synthesize some labels from children, so “all controls unlabeled” is too strong without an AX inspection.

**Smallest safe fix:** expose the conflict without hover using the existing `WarningCard` treatment, scoped to the affected action; add distinct action/shortcut/options labels and values. Avoid a new warning style or permanent caption for every healthy row. Preserve recording, disabled/default/media/custom distinctions and cancellation.

**Acceptance:** safe conflict fixtures plus AX hierarchy, keyboard focus, VoiceOver, and light/dark/zoom screenshots. A plain help tooltip or source modifier check is not native accessibility proof. Real global registration stays outside safe-mode UI verification.

### F-15 — P2 — Schedule preview has no explicit keyboard/accessibility interaction

**Disposition:** pointer-only implementation confirmed; native AX behavior still to inspect.

**Evidence:** marker gestures in [FluxCurveEditor.swift](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift) (111–145) and [HardwareScheduleChart.swift](../../Sources/MonitorFlux/Views/HardwareScheduleChart.swift) (85–120). Phase handles already provide adjustable actions; preview markers do not.

**Smallest safe fix:** provide a labeled time value and adjustable action, plus focus/keyboard operation for ordinary keyboard users. An `accessibilityAdjustableAction` alone does not establish arrow-key support without VoiceOver. Use a deliberate 15-minute cyclic step and a keyboard-accessible Reset; hide only decorative reference markers. F-13 extraction is optional. Preserve each caller's clock-mode adoption policy and the temporary, nonpersisted preview contract.

**Acceptance:** pure wrap/step tests; safe-store tests that hardware preview leaves Off/Fixed unchanged while warmth preview retains its intended behavior; AX/VoiceOver and Full Keyboard Access operation; Reset/focus loss clears preview; screenshots of both charts. Later physical preview/restore testing remains separate.

### F-16 — P2 — Curve handle edits do not select their phase in the adjacent slider

**Disposition:** confirmed missing state connection; native interaction proof pending.

**Evidence:** [ColorScheduleView.swift](../../Sources/MonitorFlux/Views/ColorScheduleView.swift), hero slider/picker/editor (105–166), and [FluxCurveEditor.swift](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift), handle (298), `update` (391). The editor has no phase-selection callback. The picker owns `selectedPhase` independently, so editing a Bedtime handle does not retarget a Daytime slider.

**Smallest safe fix:** select the handle's phase on pointer and accessibility edits, before mutating its value. Coordinate with the picker's existing `onChange` preview-reset behavior so selection does not cause duplicate restores or transient hardware output. Do not alter schedule times or warmth mode merely because selection changed.

**Acceptance:** edit each handle, including accessibility and locked solar times, then edit the top slider; only that phase changes. Verify preview reset once, unchanged other phases, and visible selected segment/readout in a safe-mode screenshot.

### F-17 — P3 — Time steppers lack explicit label/value association

**Disposition:** empty `Stepper` labels confirmed; exact VoiceOver output unverified.

**Evidence:** [ColorScheduleView.swift](../../Sources/MonitorFlux/Views/ColorScheduleView.swift), `timeStepper` (569–607). `Stepper("").labelsHidden()` sits beside separate title/time text.

**Smallest safe fix:** attach the phase/time label and effective displayed time to the actionable control. Keep derived/disabled solar times readable; do not indiscriminately hide their visual text from accessibility. Avoid duplicate announcements only after inspecting the resulting hierarchy.

**Acceptance:** Wake/Sunset/Bedtime label/value inspection, editable and locked solar states, 12/24-hour format, midnight wrap, VoiceOver operation, and screenshot.

### F-18 — P3 — Location suggestions lack arrow selection in the search field

**Disposition:** confirmed interaction gap; Tab-accessible buttons already provide a keyboard path.

**Evidence:** [LocationField.swift](../../Sources/MonitorFlux/Views/LocationField.swift), editor (50), `refreshSuggestions` (122), `acceptTopSuggestion` (126). Return always chooses the first suggestion; no field arrow-key selection is implemented.

**Smallest safe fix:** track a highlighted result, handle Up/Down only when appropriate, reset/clamp on result changes, and have Return choose the highlighted result. Preserve Escape, Tab, empty results, coordinate entry, and text input/composition. Expose the active suggestion to accessibility without trapping focus.

**Acceptance:** deterministic selection/reset/bounds tests where extracted; native Up/Down/Return/Escape/Tab flow, changing/no results, and screenshot of the highlighted row. Do not claim keyboard users currently have no way to choose other results.

## 4. Execution order and commit boundaries

Each numbered unit is independently reviewable and committed only after its relevant checks pass. This is an implementation plan, not authorization to perform runtime fixes in this audit revision.

1. **F-02:** preserve quiet deadlines and newest-refresh ownership. Keep existing stale-callback protections.
2. **F-03:** fix gamma session/restore-obligation lifetime with fake-I/O regression evidence.
3. **F-05:** bounded failed-restore retry and explicit user retry, using F-03's ownership semantics. Fold F-04 in only if its helper is retained and required; otherwise treat dormant-path cleanup separately.
4. **F-01:** scheduler idle notification, including reentrant callback ordering and store counterexamples.
5. **F-08:** one settled topology output transaction, including all scheduled software targets.
6. **F-06:** shared validated location-zone resolution and generation-safe hint refresh.
7. **F-07:** reachable corrupt-recovery incidents and explicit resolution, preserving original bytes.
8. **F-11:** native callback resource lifetime, without changing dispatch/recording semantics.
9. **F-14, F-15, F-16:** separate UI commits with screenshots and accessibility checks; F-13 may be supporting work in F-15 only.
10. **F-17, F-18, F-12:** independent focused interaction/presentation commits.
11. **F-10:** optional measured render optimization after correctness. No F-09 implementation.

Do not reopen accepted write-only DDC, serialless identity, slider endpoint, popup animation, or window/zoom constraints without new evidence.

## 5. Closure gates

- Every implementation handoff: `swift test` and `./script/build_and_run.sh --verify`, as required by `AGENTS.md`; run the strict build for Swift changes. Record actual results and the focused commit hash.
- Scheduler/gamma/topology changes: deterministic fake hardware and clock tests for ordering, ownership, failure, cancellation, and bounded retries. Safe mode alone cannot prove attempted hardware writes because it suppresses them.
- UI changes: screenshot the actual populated window, preferably on the built-in screen or captured by window ID. Run relevant window/Dock smoke checks if those behaviors are affected. Geometry checks do not prove rendering.
- Accessibility changes: inspect AX roles, labels, values, actions and focus; exercise VoiceOver and ordinary keyboard access. Screenshots alone cannot close accessibility findings.
- Performance changes: compare the operation actually changed under the same fixture/build. Existing provider/query budgets are 25 ms/8 ms p95; they say nothing about Canvas latency.
- External proof: physical gamma/DDC/backlight, wake/mirror/profile/dock/KVM behavior, native Intel execution, distribution signing/notarization, and remote CI remain separate. No pushes, releases, or physical writes were performed by this review.
- Plan maintenance: valid source links, `git diff --check`, explicit implemented/partial/open status, and focused local commits. Do not require unrelated GUI/performance suites for every text-only change.

## 6. Disposition and closure ledger

“Open” means the corrected issue remains unimplemented. Evidence grades are independent of implementation status.

| ID | Priority | Disposition / current evidence | Fix status | Fix commit |
| --- | --- | --- | --- | --- |
| F-01 | P2 | Generic scheduler defect reproduced; app deadlock disproved by call order/probe. Fixed: one `drainIdleCallbacksIfIdle` path runs after `finish` and after invalidation, removing each callback before invoking it; draining stops as soon as a callback queues work, and callbacks registered during a drain queue behind waiting ones. `DDCWriteSchedulerTests` (10 s throttle, deterministic): pending-only invalidation fires once in order, reentrant enqueue and nested registration ordering, reentrant invalidation, active invalidation waits for the worker; the safe-store counterexample is retained | Fixed in scheduler tests; no hardware dependency | `d75113b` |
| F-02 | P1 | Original stale-revision claim disproved; direct quiet-period bypass reproduced. Fixed: explicit `refreshDisplays()` joins a pending debounced pass (`scheduledRefreshPending`) instead of running its own inventory/idle completion; termination is terminal. `TopologyQuietPeriodTests` (safe store, real-time deadlines) cover 400 ms and 1.5 s windows, overlapping callbacks, held DDC, preference reset, termination, and prompt refresh outside a window | Fixed in safe-store tests; barrier/DDC fence asserted, not recorded gamma/shade sinks (safe mode suppresses them); physical wake/hotplug unproven | `f53cf14` |
| F-03 | P1 | Failed deferred restore discarded by new session, fake-I/O reproduction. Fixed: a session ends only when no active, failed, or parked-child restore is owed; the session reset runs once before target iteration and no longer discards baselines/parked snapshots (only the applied cache). Explicit/terminal restore keeps its documented policy of releasing parked children without a reset. Fake-I/O tests (no-op reset): both routing-ID orders, Off → unmirror with failed then successful restore, Off → On before unmirror, profile replacement fence, explicit restore; reset count and repeat-write checks | Fixed in fake-I/O tests; physical mirror/wake/profile behaviour and real ColorSync reset semantics unproven | `b448664` |
| F-04 | P3 | Dormant helper's misleading success confirmed by source/call graph. Resolved by removal: `restoreColorTables` and its only trigger `pendingGammaRestore` had no caller outside themselves (grep of Sources/Tests); the user-facing path stays `disableColorAndRestore`, and failed restores are handled by F-05 | Removed (folded into F-05 commit) | `f6dcad7` |
| F-05 | P1 | Retry gate/trigger gap confirmed; service failure retention tested. Fixed: the service exposes `pendingRestoreOwners` (failed restores by owner at a writable route — not `!baselines.isEmpty`); the store arms a separate bounded `GammaRecoveryScheduler` episode once per newly failing owner, topology settle, or explicit retry (pressing the reset button again with neutral preferences), never restarting on its own ticks. `GammaRestoreRetryTests` (safe store + injected fake-I/O service + injected clock): fail-then-succeed after Off with no topology event, fixed 10 s expiry with no timer re-arm, explicit retry, healthy output not pending, topology/termination cancel, profile-change fence | Fixed in injected-store tests; real CoreGraphics restore failures and timing on hardware unproven | `f6dcad7` |
| F-06 | P2 | Inconsistent source of zone; invalid import normalization reproduced. Fixed: `LocationZone` is the one place-zone resolution — the hint and both solar paths (`AppStore.solarTimes`, `ColorSchedule.resolved`) read the stored zone only when it names a real zone; normalization clears an unrecognized id to "unknown" (solar day falls back to the Mac zone, hint quiet). One generation- and value-checked offline nearest-city resolution (device fix naming, legacy/invalid zone, and now import) commits a zone and re-checks the hint; the hint no longer does its own lookup. `LocationZoneTests` (pure + safe store with an injected offline index): selected vs nearest disagreement, invalid-zone import, empty legacy zone, missing index, same-offset zones, DST, solar day selection, dismissal key, stale lookup vs a newer pick; an import with the same coordinates that still follows the device is fenced by the generation alone (mutation-checked: removing the bump or the check fails it); negative assertions wait on the place-index load plus a main-actor hop instead of a fixed drain | Fixed in pure and injected-store tests; real travel/zone-change notifications and the bundled index on other OS tz databases unproven | `76efbfc`, `86cff16` |
| F-07 | P2 | Superseded recovery evidence orphaned in isolated defaults. Fixed: `PreferencesStore` keeps an ordered `.corrupt.pending` list of unresolved incident ids (the legacy `.corrupt.current` pointer mirrors the newest); a new corrupt load appends and never removes an older blob; recurring bytes reuse their incident; `resolveCorruptRecovery` drops only its own id and bytes. `pendingCorruptRecoveries` adopts the old pointer and orphaned prefixed blobs. The store shows the newest incident and, once it is resolved (Keep Current Settings or successful import), the next older one; the Backup card reads "MonitorFlux started from defaults because the saved settings were unreadable. Export the unreadable copy to recover it, or keep your current settings." (the defaults fact as history, true for every incident and after an import resolved a newer copy) with a "Keep Current Settings" button, and adds "N unreadable copies are saved. The next appears after this one." when more than one remains. No bounded retention: nothing is deleted without an explicit per-incident resolution. `PreferencesStoreRecoveryTests` (isolated suites): two incidents, repeat bytes, save/relaunch, byte-exact bytes, resolve current/older, orphan migration (including a listed id whose bytes are gone), failed and successful recovery import. UI: `--test` capture with `MONITORFLUX_CORRUPT_PREFERENCES_DEMO=2` shows the card at the 800 pt default width (dark appearance): the message wraps to three lines without clipping, and both buttons sit on one line | Fixed in isolated-defaults tests plus one dark-mode Backup screenshot; store cycling from one incident to the next is not exercised (the store reads standard defaults); light mode, zoom and AX were not inspected | `5a5b7c8`, `f69098d`, `5c95762` |
| F-08 | P2 | Intermediate publication reproduced; gamma-call ordering confirmed. Fixed: `finishTopologyRefresh` runs seeding (incl. legacy-key migration), built-in normalization, and scheduled hardware inside `withColorOutputDeferred`, which suppresses the didSet gamma/shade reconcile, then commits one `reconcileColor` (shades once, as before). `TopologyColorTransactionTests` counts fake LUT write attempts: a migrated stale dim plus its schedule, a hybrid scheduled display, and the legacy built-in dim each get at most one write (the migrated and hybrid displays exactly one), equal to the final composite (fails on the previous code with an intermediate write). The test does not prove the absence of backlight writes: safe mode returns before the backend | Fixed for gamma writes in injected-store test; intermediate `@Published` preference values still occur (UI-only); shade path not exercised (fixture has no virtual display); physical flash/flicker unproven | `4588ced` |
| F-09 | — | Cited registry functions absent; proposed refactor unsupported | Withdrawn | — |
| F-10 | P3 | Duplicate render computations confirmed; latency unmeasured. Implemented: each Canvas render builds its 145-sample curve path once and hands it to both the fill and the stroke (warmth and hardware charts), and the warmth fill resolves the three phase colors once per render instead of twice per gradient stop; nothing is cached across renders. Equivalence: same-fixture before/after `--test` window captures (warmth chart light, hardware charts dark, `HARDWARE_PREVIEW_DEMO=1`) pixel-diffed: the warmth capture differs in 57 sidebar pixels by at most 1/255 (vibrancy), the hardware capture only in the faint real-now marker's column (x 685–692 at 2x), which moved one minute between launches; the chart bodies are otherwise identical | Implemented as an equivalent refactor; render/drag time not profiled, so the performance gain is unmeasured; resize, zoom and schedule extremes not captured | `e7d452f` |
| F-11 | P2 | Callback teardown missing; live crash/leak not reproduced. Fixed: Carbon handler and media tap now take a retained relay with a weak owner as their callback context instead of an unretained `self`. Idempotent, restartable `HotKeyCenter.stop()` / `KeyboardControlService.stop()` (disable, remove and invalidate source, invalidate port, release relay) are called from `prepareForTermination`, and `refreshHotKeys` plus every `keyboardService.start()` site do nothing after termination. A tap whose run-loop source can't be created is invalidated before its relay is released. The Carbon handler is removed with the last registration. Native handles sit in nonisolated holders whose `deinit` repeats the teardown; no main-actor method is called from a deinit, and `isolated deinit` was rejected (it links `swift_task_deinitOnExecutor`, which is missing from the macOS 14 runtime). The center ignores presses for actions it has not registered. `CallbackLifetimeTests`: a fake registrar that checks token balance across replace/stop/restart, double stop, presses rejected after stop/replace/release; a fake `MediaKeyTapIO` (plain `CFMachPort`, never a real tap) covers stop invalidation, double stop, restart, recreating a disabled tap, teardown on release, and recording takeover after restart | Fixed in fake-registrar and plain-mach-port tests; real Carbon `RemoveEventHandler` and real `CGEventTap` teardown not exercised (by design: no real registration/tap in tests); token balance when a center is released without `stop()` is covered only by the Carbon holder deinit, not by the generic registrar protocol | `dd4f6b7`, `82e9c3e` |
| F-12 | P3 | Report string/order mismatch confirmed. Fixed: `GammaConflictApp.diagnosticsSummary` is the one wording for both the pane and the copied report ("None detected" / "Foreign gamma change detected (source unknown)" / "Detected — likely …"). No more empty parentheses, blank names are ignored, and no source is named without evidence. Both the pane and the report iterate `orderedDisplays`. Labels and report are a `DiagnosticsReport` value the pane also uses. `DiagnosticsFormattingTests`: empty, blank and nonempty names, no conflict, a reordered safe-store fixture, and the exact report line `Gamma conflict: None detected` with Display lines in user order. UI: `--test` capture (`MONITORFLUX_GAMMA_CONFLICT_DEMO=unknown`, `SCROLL_TO=color`) shows the row "Foreign gamma change detected (source unknown)" on one line at the 800 pt default width, with the first display section matching the sidebar order; full display order is asserted by `testCopiedReportUsesSharedConflictLineAndUserDisplayOrder` | Fixed with tests and one dark-mode screenshot; a detected-conflict report line is covered only through the shared formatter (the store's conflict state can't be set in unit tests); light mode and zoom not captured | `a8bfe9d`, `f69098d`, `86ffbc4`, `49672f2` |
| F-13 | — | Duplication confirmed; no independent malfunction. Done as F-15 support: both charts' `timeMarkers`/`marker`/`minuteOfDay` became one `SchedulePreviewMarkers` view; each caller still owns its preview callback (warmth may adopt clock mode, hardware passes `adoptClockMode: false`) | Extracted with F-15; drag coordinates not exercised natively | `5077ba1` |
| F-14 | P2 | Tooltip-only conflict details and missing explicit row semantics. Implemented: an affected recorder row shows its conflict as a `WarningCard` directly under it (no hover, hidden while recording; the hover-only triangle is gone), and healthy rows are unchanged. `HotkeyConflictPresentation.notices` gives each kind a title and one sentence ("Shortcut unavailable" / "Duplicate shortcut" / "Shortcut disabled"; unsafe outranks duplicate outranks external), and partner names qualify the built-in set ("Built-in brightness up"). `ShortcutRowAccessibility` labels the recorder "<action> shortcut" and the menu "<action> shortcut options", unique across both sections, with a spoken value ("Control-Option-B", "Control-Brightness up, default", "Disabled", "Not set", "Recording…") plus the conflict title. `HotkeyConflictPresentationTests`: copy and precedence, a three-way duplicate, label uniqueness over all actions, every value state, spoken tokens. UI (`--test`, `MONITORFLUX_SHORTCUT_WARNING_DEMO`, new `MONITORFLUX_SCROLL_TO=shortcuts` anchor): dark default-zoom internal duplicate shows a card under each of Brightness up and Contrast up; light zoom-step-5 external clash wraps the card cleanly. Read-only AX dump: recorder `AXButton` desc "Brightness up shortcut" value "Command-B. Shortcut used twice" at `65c97bb` (the title is since "Duplicate shortcut", which stays true when three or more actions share a combination, and was recaptured at `476a0d5` in dark mode at default zoom and zoom step 5 with both cards wrapping cleanly; captures and dump not redone), `AXPopUpButton` "Brightness up shortcut options", built-in rows "Built-in brightness up shortcut", card title/message as static text | Implemented, native keyboard-focus and VoiceOver proof open (no input synthesized; the demo's external clash on a media default is a fixture, real external clashes are Carbon-only); live global registration not exercised | `65c97bb` |
| F-15 | P2 | Preview had only a drag interaction. Implemented: the shared active marker is an accessibility element "Preview time" with a value ("Now, 2:05 AM" / "Previewing 10:00 PM"), a hint, increment/decrement, and a "Reset preview" action while previewing; it is focusable for keyboard navigation (`.focusable(interactions: .activate)`, like a native slider) with arrow keys stepping and Escape resetting; the faint reference marker is accessibility-hidden. `SchedulePreviewStep` steps 15 minutes on the quarter-hour grid (an off-grid now snaps to its neighbor) and wraps at midnight. The charts became named AX groups (`children: .contain`), and the Schedule pane's plain Reset button is labeled "Reset preview". `SchedulePreviewStepTests`: grid step, off-grid snap, both midnight wraps, a 96-step cycle, value strings, and safe-store sequences (hardware steps from Off and Fixed leave preferences unchanged and Reset clears; the warmth step keeps clock adoption). The hardware charts preview through `AppStore.previewHardwareSchedule`, which hard-codes `adoptClockMode: false`, so the tested entry point is the one `DisplayDetailView` wires; the marker's key/AX handlers calling `onPreview` are not unit-tested. UI (`--test`, dark, `MONITORFLUX_HARDWARE_PREVIEW_DEMO=1`): Schedule pane and display-pane charts render unchanged with the 10:00 PM preview; read-only AX dump shows the marker in all three charts as `AXUnknown` desc "Preview time", `AXValueDescription` "Previewing 10:00 PM", actions `AXIncrement`, `AXDecrement`, "Reset preview", and the handles keep their own labels inside the named groups; the marker's AX frame is its 26 × 150 pt grab strip (`AXFrame` w 26, h 150 at 2x-screen x 1348, from an unsaved session dump at `5077ba1`), not the whole chart | Implemented, native keyboard/VoiceOver proof open: the system focus ring (drawn around the 26 pt × chart-height grab strip, not shaped to the line) has never been seen; no `AXFocused` attribute is vended for the marker with keyboard navigation off on this host, and no arrow/Escape/VoiceOver input was exercised (no synthesized input in test mode); the role is `AXUnknown` like the existing handles, not `AXSlider`. Observed, not changed: at the 800 pt default width the Schedule legend's pre-existing "Previewing 10:00 PM" label wraps mid-word beside the three phase dots | `5077ba1` |
| F-16 | P2 | No handle-to-selected-phase state connection. Implemented: `FluxCurveEditor.onSelectPhase` fires before a handle's drag tick or VoiceOver adjust mutates it, and `ColorScheduleView` points the phase picker/slider at that phase. `SchedulePhaseSelection` decides the change: only a picker choice ends the scrub preview (the picker's `onChange` reset became its binding setter, so handle-driven selection neither clears nor re-applies the preview), and repeats are no-ops. Selection is view state, so times and warmth's mode are untouched. `SchedulePhaseSelectionTests`: every handle/current pair, picker reset, repeat no-op, and safe-store sequences that re-enact the view's call order by hand — they check the store contract, not the view wiring (removing `onSelectPhase` or restoring `$selectedPhase` would still pass) — (handle then slider edits only that phase, keeps the preview and all times in Set times and Follow sunset; a picker choice from Fixed clears the preview and changes no preference). UI: the F-15 Schedule-pane `--test` capture (dark, 10:00 PM preview held) shows the picker and slider readout on the live phase (Bedtime, 2,700 K) with the curve unchanged; it cannot show a handle-driven change, since test mode synthesizes no input | Implemented, native pointer/VoiceOver interaction proof open (no handle was dragged or adjusted natively; the selected segment after a handle edit is unverified on screen) | `da938df` |
| F-17 | P3 | Empty stepper label without explicit accessible value. Implemented: each time stepper carries `ScheduleTimeAccessibility` label (chosen from the phase) ("Wake time", "Sunset time", "Bedtime") and the row's displayed time as value (the solar-resolved one while following the sun, with ", set by the sun" on the locked rows); the visible title/time text stays readable. `ScheduleTimeAccessibilityTests`: labels, editable and locked values, midnight wrap both ways (the locale's 12/24-hour format comes from `MinuteFormatting`, not asserted per locale). UI (`--test`, dark, `SCROLL_TO=schedule`): Set times and `LOCATION_DEMO=seattle` captures unchanged; read-only AX dump at `c251d38` (printed to the session log, not saved as a file — the scratchpad `ax-schedule-pane.txt` predates F-17 and shows the steppers without descriptions; a saved re-dump was not possible after the host lost its secondary built-in arrangement): `AXIncrementor` desc "Wake time" value "7:00 AM", "Sunset time" "8:00 PM" / "4:35 PM, set by the sun", "Bedtime" "9:00 PM" / "10:00 PM, set by the sun" | Implemented, VoiceOver announcement and duplicate-reading check open (the visible title/time static texts are still separate elements); 24-hour locale not captured | `c251d38` |
| F-18 | P3 | Return-first behavior, no arrow-selection state. Implemented: `LocationField` keeps a highlighted row (`SuggestionHighlight`): each new result list highlights its top row (so Return still takes the top match by default), Up/Down move it and stop at the ends, and Return picks the highlighted row, clamped into the current list. The arrows are claimed only while rows exist and the field editor has no marked text (`SuggestionHighlight.claimsArrowKeys`), so an empty or no-match field and an IME's candidate list keep their ordinary keys; Escape (`onExitCommand`), Tab to the row buttons, coordinate entry, and pointer picks are unchanged. The highlighted row gets a light accent fill (bled 6 pt past the text, so row text stays on the form's leading edge) and the `isSelected` trait. `SuggestionHighlightTests`: the arrow-claim decision (rows × marked text), reset, move and stop at ends, nil start, empty lists, clamping after a shorter list, and the committed index (`san` third row; a coordinate entry yields one highlighted row). UI (`--test`, dark, `LOCATION_DEMO=seattle LOCATION_QUERY=san`, captured at `3a28863`, before the fill bleed): five rows with the top one filled (gray, since the non-key test window draws the accent inactive); read-only AX dump shows that row's `AXButton` with `AXSelected = 1` and the others without | Implemented, native keyboard proof open: the bled-fill layout was recaptured at `476a0d5` (dark, default zoom and zoom step 5): suggestion text sits on the form's leading edge under “Location”, with the top row's fill extending slightly past it on both sides; the marked-text gate reads the key window's field editor and was not exercised with a real IME; Up/Down/Return/Escape/Tab and IME composition in the real field were not exercised (no synthesized input), and whether SwiftUI's `onKeyPress` reaches arrow keys before the field editor on every macOS version is unverified | `3a28863` |
