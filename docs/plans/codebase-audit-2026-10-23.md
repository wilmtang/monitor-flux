# Codebase Audit & Remediation Plan — 2026-10-23

- **Audit date:** 2026-10-23
- **Audited commit:** `7730a8bd6e43ef160a10b4c16f0c9109da6fbdb7` (`main`)
- **Scope:** Full-repo static and behavioral audit of `Sources/MonitorFlux/` (`App/`, `Models/`, `Stores/`, `Services/`, `Support/`, `Views/`), `Tests/MonitorFluxTests/`, and `script/` across **bugs**, **performance issues**, **engineering smells**, and **bad UX / accessibility**.
- **Non-duplication policy:** Does not reopen documented architectural constraints in [`docs/DESIGN.md`](../DESIGN.md) (write-only DDC, `MonitorSlider` endpoint jump, `MenuBarExtra` height-collapse bounce, serial-less identical monitor ordering across reboot) or re-list already-implemented fixes from [`codebase-audit-2026-08-11.md`](codebase-audit-2026-08-11.md) and [`codebase-audit-2026-10-10.md`](codebase-audit-2026-10-10.md). Several findings below identify broken invariants inside the mechanisms introduced by those earlier remediations.

---

## 1. Executive Summary

| Severity | Bugs | Performance | Engineering Smell | UX / Accessibility | Total |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **P0** (Permanent control deadlock / hardware safety) | 1 | 0 | 0 | 0 | **1** |
| **P1** (Broken hardware/gamma/schedule invariant or state corruption) | 5 | 0 | 0 | 0 | **5** |
| **P2** (Measurable hot-path waste, resource leak, drift, or broken a11y/UX flow) | 2 | 2 | 3 | 3 | **10** |
| **P3** (Localized accessibility or keyboard polish gap) | 0 | 0 | 0 | 2 | **2** |
| **Total** | **8** | **2** | **3** | **5** | **18** |

### Top-priority highlights

1. **`F-01` (`P0` Bug — Permanent topology & hardware deadlock):** In [`DDCWriteScheduler.swift`](../../Sources/MonitorFlux/Services/DDCWriteScheduler.swift), `whenIdle` queues callbacks into `idleCallbacks` when `active == nil && !pending.isEmpty` (a command is waiting on the 45 ms per-key throttle timer). If `replaceValidConnections([])` then drops all pending items, `pump()` returns early at `guard active == nil, !fairKeys.isEmpty` without draining `idleCallbacks`, and `finish()` will never run because `active == nil`. Any `whenIdle` barrier (such as `AppStore.finishTopologyRefresh`) is stranded forever, leaving `topologyIsSettling == true` for the rest of the process lifetime.
2. **`F-02` (`P1` Bug — Re-entrant `refreshDisplays()` bypasses settlement fence):** In [`AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift), `beginTopologySettlement()` returns early when `topologyIsSettling` is already `true`. Calling `refreshDisplays()` directly during a 500 ms settlement window (e.g. clicking the toolbar "Refresh Displays" button or importing settings) skips bumping `topologyGeneration`, skips clearing preview/journal state, and registers a second `whenIdle` closure with the *same* `generation`.
3. **`F-03` (`P1` Bug — `GammaTemperatureService` mirror snapshots leak across session resets):** In [`GammaTemperatureService.swift`](../../Sources/MonitorFlux/Services/GammaTemperatureService.swift), `restoreIfNeeded()` and `restoreIfWritten()` end the session (`didAttemptSessionReset = false`) without clearing `mirroredSnapshots`. Unmirroring later while Warmth is Off writes a stale LUT over the display; turning Warmth back On after unmirroring triggers `ensureSessionStarted()` mid-loop, which calls `baselines.removeAll()` and wipes the just-restored unmirrored baseline while leaving `lastSetTables` and `ownershipByDisplayID` dirty.
4. **`F-04` (`P1` Bug — `restoreColorTables()` masks restore failures and desynchronizes UI state):** In [`AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift), `restoreColorTables()` calls `gammaService.restoreIfWritten()` without passing `displays: displays`, ignores restore errors (unconditionally setting `colorMessage = "Color restored"`), and clears `currentTemperature = nil` without updating `colorMode`.
5. **`F-05` (`P1` Bug — Post-wake gamma recovery skipped when a restore fails on turn-off):** In [`AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift), `startGammaRecovery()` and `runGammaRecoveryPass()` gate on `preferences.mayWriteGamma`, skipping the 500 ms / 1.5 s / 3.5 s retry schedule when Warmth was just turned Off (`mayWriteGamma == false`) and LUT restoration failed (`!baselines.isEmpty`).
6. **`F-06` (`P1` Bug — Timezone mismatch check ignores `locationTimeZoneID` & `normalized()` skips zone validation):** In [`AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift), `refreshLocationMismatch()` ignores `preferences.locationTimeZoneID` (which `SolarCalculator` uses) and re-runs nearest-city lookup on `PlaceIndex`, while `AppPreferences.normalized()` never validates `locationTimeZoneID` when coordinates are valid.

---

## 2. Baseline Verification & Performance Evidence

All baseline checks were executed against `HEAD = 7730a8b` prior to drafting this plan:

- **Unit & integration test suite (`swift test`):** `355` tests executed, `2` skipped (host probes gated by env), `0` failures in `2.71s`.
- **Strict compiler warnings gate (`swift build -Xswiftc -warnings-as-errors`):** Passed (`0` warnings, `3.39s`).
- **Isolated launch & persistence guard (`./script/build_and_run.sh --verify`):** Passed (`0` preferences persisted).
- **Window placement & Dock policy smoke suite (`./script/smoke_test.sh`):** Passed (`open`, `reopen`, `MONITORFLUX_FORCE_DOCK=on` Foreground, `MONITORFLUX_FORCE_DOCK=off` UIElement).
- **Release performance probes (`MONITORFLUX_RUN_PERFORMANCE_PROBES=1 swift test -c release --filter AuditPerformanceProbeTests`):**
  - `capability.core_audio`: `p50 = 0.126 ms`, `p95 = 0.144 ms`, `max = 0.317 ms`
  - `capability.io_registry_ddc` (2 displays): `p50 = 8.474 ms`, `p95 = 12.160 ms`, `max = 12.849 ms`
  - `place.search.common`: `p50 = 0.339 ms`, `p95 = 0.378 ms`, `max = 0.424 ms`
  - `place.search.no_match`: `p50 = 0.816 ms`, `p95 = 0.896 ms`, `max = 0.962 ms`
  - `place.search.partial_zip`: `p50 = 0.829 ms`, `p95 = 0.885 ms`, `max = 1.083 ms`
  - `place.search.exact_zip`: `p50 = 0.037 ms`, `p95 = 0.045 ms`, `max = 0.056 ms`

---

## 3. Detailed Findings & Remediation Plans

### 3.1 Bugs (Hardware Safety, Concurrency, State Invariants)

---

#### `F-01` — `P0` Bug: `DDCWriteScheduler.replaceValidConnections` can strand `whenIdle` callbacks forever, deadlocking `topologyIsSettling`

- **Files:**
  - [`Sources/MonitorFlux/Services/DDCWriteScheduler.swift`](../../Sources/MonitorFlux/Services/DDCWriteScheduler.swift) (lines `88-105`, `120-179`)
  - [`Sources/MonitorFlux/Stores/AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift) (lines `721-739`, `742-758`, `1084`)
- **Broken invariant & root cause:**
  1. `DDCWriteScheduler.whenIdle(_:)` (`lines 88-96`) checks `guard active != nil || !pending.isEmpty else { callback(); return }`. When a previous DDC command has already completed (`active == nil`) and a follow-up command for the same key is sitting in `pending` waiting for its 45 ms per-key throttle timer (`wakeItem`), `whenIdle` appends `callback` to `idleCallbacks`.
  2. When `replaceValidConnections(_:)` (`lines 98-105`) is called with a connection set that invalidates the remaining entries in `pending` (for example `replaceValidConnections([])` during topology settlement), `pending` and `fairKeys` become empty while `active` is still `nil`.
  3. `replaceValidConnections` calls `reschedulePump()` (`lines 120-128`), which sees `earliestReadyDate() == nil` and calls `pump()` (`lines 130-161`).
  4. `pump()` starts with `guard active == nil, !fairKeys.isEmpty else { return }` (`line 131`). Because `fairKeys` is now empty, `pump()` returns immediately without draining `idleCallbacks`.
  5. `idleCallbacks` is only drained inside `finish(key:token:result:)` (`lines 174-178`), which is only called when an `active` worker command completes. Because `active == nil` and `AppStore` blocks all new DDC writes while `topologyIsSettling == true` (until `finishTopologyRefresh` runs from `whenIdle`), `finish()` can never fire.
- **Impact:**
  - `finishTopologyRefresh` never executes, leaving `topologyIsSettling == true` permanently. All DDC controls, native backlight writes, gamma reconciliation, and schedule ticks are deadlocked for the remainder of the app session.
- **Remediation plan:**
  - Add a private helper `drainIdleCallbacksIfNeeded()` on `DDCWriteScheduler` that checks `guard active == nil, pending.isEmpty, !idleCallbacks.isEmpty else { return }`, copies and clears `idleCallbacks`, and invokes each callback in FIFO order.
  - Call `drainIdleCallbacksIfNeeded()` at the end of `replaceValidConnections(_:)`, when `pump()` drops invalid keys and empties `fairKeys`, and in `finish(key:token:result:)`.
- **Regression proof:**
  - Add `testInvalidatingThrottledPendingWriteWithNoActiveCommandDrainsWhenIdleCallbacks` in [`Tests/MonitorFluxTests/DDCWriteSchedulerTests.swift`](../../Tests/MonitorFluxTests/DDCWriteSchedulerTests.swift): complete command 1 on a key with `interval = 0.045`, enqueue command 2 (so `active == nil` and `pending.count == 1`), register `whenIdle`, call `replaceValidConnections([])`, and assert the `whenIdle` callback fires synchronously.

---

#### `F-02` — `P1` Bug: Direct `AppStore.refreshDisplays()` during an active settlement window skips `beginTopologySettlement()` and reuses a stale `topologyGeneration`

- **Files:**
  - [`Sources/MonitorFlux/Stores/AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift) (lines `700-799`)
- **Broken invariant & root cause:**
  1. `scheduleDisplayRefresh()` (`lines 700-710`) calls `beginTopologySettlement()` immediately (`topologyIsSettling = true`, `topologyGeneration &+= 1`, `replaceValidConnections([])`, preview/journal reset) and schedules `refreshDisplays()` 500 ms later.
  2. `beginTopologySettlement()` (`lines 742-758`) is guarded by `guard !topologyIsSettling else { return }` (`line 746`).
  3. If `refreshDisplays()` (`lines 712-740`) is invoked while `topologyIsSettling` is already `true` — e.g. the user clicks the toolbar "Refresh Displays" button ([`ContentView.swift:77`](../../Sources/MonitorFlux/Views/ContentView.swift)), or imports/resets preferences via `applyReplacementPreferences` (`line 525`), or a previous `refreshDisplays()` is waiting on `ddcWriteScheduler.whenIdle` while a slow DDC write finishes — `beginTopologySettlement()` returns early at `line 746`.
  4. Consequently:
     - `topologyGeneration` is **not** incremented, so an already-registered `whenIdle` closure from an earlier `refreshDisplays()` call still matches `generation == self.topologyGeneration` (`line 769`) and will overwrite the newer snapshot (or close `topologyIsSettling` prematurely with stale display/capability lists).
     - Any schedule preview or DDC journal state mutated since the settlement began is not cleared.
- **Impact:**
  - Race between overlapping `refreshDisplays()` passes can apply stale `displays`, `audioDisplayNames`, `controllableBacklightIDs`, and `ddcCapableIDs` snapshots or release the settlement barrier before the latest refresh pass completes.
- **Remediation plan:**
  - Remove the early return that skips advancing `topologyGeneration` in `beginTopologySettlement()` (or split `beginTopologySettlement()` so that whether or not `topologyIsSettling` was already `true`, every settlement entry / `refreshDisplays()` pass increments `topologyGeneration`, invalidates `ddcWriteScheduler` connections, clears any active preview, and clears `ddcWriteJournal`).
- **Regression proof:**
  - Add a test in [`Tests/MonitorFluxTests/AppStoreHardwareTests.swift`](../../Tests/MonitorFluxTests/AppStoreHardwareTests.swift) that holds a DDC write in flight, triggers `scheduleDisplayRefresh()`, calls `refreshDisplays()` directly before the DDC write completes, and verifies that only the newest `finishTopologyRefresh` closure is honored and `topologyGeneration` advances on each pass.

---

#### `F-03` — `P1` Bug: `GammaTemperatureService` retains `mirroredSnapshots` across `restoreIfNeeded()` / `restoreIfWritten()` and wipes migrated baselines in `ensureSessionStarted()`

- **Files:**
  - [`Sources/MonitorFlux/Services/GammaTemperatureService.swift`](../../Sources/MonitorFlux/Services/GammaTemperatureService.swift) (lines `84-114`, `169-205`, `254-306`, `385-394`)
- **Broken invariant & root cause:**
  1. When display B mirrors display A during an active gamma session, `reconcileDisplayOwnership(displays:)` (`lines 287-291`) moves B's captured baseline into `mirroredSnapshots[B.key]`.
  2. When Warmth is turned Off (and software dimming is neutral), `apply()` calls `restoreIfNeeded()` (`lines 196-205`), which restores `Array(baselines.keys)` and sets `didAttemptSessionReset = false` once `baselines.isEmpty` — **without clearing `mirroredSnapshots`**. (`restoreIfWritten(displays:)` on `lines 169-174` also leaves `mirroredSnapshots` populated when `baselines.isEmpty`.)
  3. **Bug A (Stale LUT write while Warmth is Off):** If the user unmirrors display B while Warmth remains Off (`!plan.hasActiveAdjustments`), the next `apply()` calls `reconcileDisplayOwnership(displays:)` (`line 87`), which migrates `mirroredSnapshots[B.key]` back into `baselines[B.id]` (`lines 262-265`), and `restoreIfNeeded()` (`line 93`) immediately writes that old baseline to display B's hardware LUT even though MonitorFlux's gamma session ended earlier.
  4. **Bug B (Mid-loop baseline wipe on next session start):** If display B is unmirrored and Warmth is turned back On (`plan.hasActiveAdjustments == true`), `reconcileDisplayOwnership(displays:)` migrates `mirroredSnapshots[B.key]` into `baselines[B.id]`. Then inside `for target in plan.targets` (`lines 98-159`), when `apply()` reaches display A (whose baseline was cleared when Warmth turned Off), `baselines[A.id]` is `nil`, so `apply()` calls `ensureSessionStarted()` (`line 107`). Because `didAttemptSessionReset` was reset to `false`, `ensureSessionStarted()` (`lines 385-394`) calls `io.resetColorSync()` and executes `baselines.removeAll()` and `appliedAdjustments.removeAll()` **mid-loop** — wiping `baselines[B.id]` (or any target already processed earlier in the loop) while also failing to clear `lastSetTables` and `ownershipByDisplayID`.
- **Impact:**
  - Unmirroring after turning Warmth Off clobbers display B's current LUT; re-enabling Warmth after mirroring/unmirroring corrupts in-memory baseline tracking and triggers a redundant `CGDisplayRestoreColorSyncSettings()` mid-pass.
- **Remediation plan:**
  - When a session ends in `restoreIfNeeded()` and `restoreIfWritten(displays:)` (`if baselines.isEmpty`), clear `mirroredSnapshots.removeAll()`, `lastSetTables.removeAll()`, and `ownershipByDisplayID.removeAll()` alongside `didAttemptSessionReset = false`.
  - In `ensureSessionStarted()`, also clear `mirroredSnapshots.removeAll()`, `lastSetTables.removeAll()`, and `ownershipByDisplayID.removeAll()`.
- **Regression proof:**
  - Add `testTurningWarmthOffWhileMirroredClearsMirroredSnapshotAndDoesNotWriteOnUnmirror` and `testReenablingWarmthAfterMirroredSessionEndsStartsCleanSessionForAllDisplays` in [`Tests/MonitorFluxTests/GammaTemperatureServiceTests.swift`](../../Tests/MonitorFluxTests/GammaTemperatureServiceTests.swift).

---

#### `F-04` — `P1` Bug: `AppStore.restoreColorTables()` ignores restore failures, skips ownership reconciliation, and desynchronizes `currentTemperature` from `preferences.colorMode`

- **Files:**
  - [`Sources/MonitorFlux/Stores/AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift) (lines `2178-2207`)
  - [`Sources/MonitorFlux/Services/GammaTemperatureService.swift`](../../Sources/MonitorFlux/Services/GammaTemperatureService.swift) (lines `169-174`)
- **Broken invariant & root cause:**
  1. `AppStore.restoreColorTables()` (`lines 2190-2207`) calls `gammaService.restoreIfWritten()` without passing `displays: displays` (unlike `prepareForTermination()` at `line 1174`), so if a display's `CGDirectDisplayID` changed, `restoreIfWritten()` attempts to restore to the old `CGDirectDisplayID` without running `reconcileDisplayOwnership(displays:)`.
  2. `restoreColorTables()` ignores whether `gammaService` actually succeeded in restoring all displays (`baselines` stays non-empty on write failure) and unconditionally sets `colorMessage = "Color restored"`, `gammaConflictDetected = false`, and `currentTemperature = nil`.
  3. When `disableColorAndRestore()` (`lines 2178-2188`) is invoked while `preferences.colorMode` is already `.off` (for example after a failed restore or while software dimming is active), it delegates to `restoreColorTables()`. And if `restoreColorTables()` is called directly while `preferences.colorMode != .off`, setting `currentTemperature = nil` makes the menu bar header and Diagnostics report `"Off"` while `colorMode` still shows `"Automatic"` or `"Fixed"`.
- **Impact:**
  - Users and Diagnostics reports are told `"Color restored"` when the hardware LUT write actually failed, and `restoreIfWritten()` can target a stale display ID if called before a gamma apply pass.
- **Remediation plan:**
  - Pass `displays: displays` to `gammaService.restoreIfWritten(displays: displays)` (or have `restoreIfWritten(displays:)` return a `Bool` / status message indicating whether any baselines remain un-restored).
  - Update `restoreColorTables()` / `disableColorAndRestore()` to report failure in `colorMessage` and schedule `startGammaRecovery()` when `gammaService` still has pending baselines, and re-reconcile any active software dimming so turning off warmth never leaves software-dimmed displays in an inconsistent state.
- **Regression proof:**
  - Add a test in [`Tests/MonitorFluxTests/GammaTemperatureServiceTests.swift`](../../Tests/MonitorFluxTests/GammaTemperatureServiceTests.swift) and [`Tests/MonitorFluxTests/AppStoreHardwareTests.swift`](../../Tests/MonitorFluxTests/AppStoreHardwareTests.swift) verifying `disableColorAndRestore()` / `restoreColorTables()` reconciles display ownership and surfaces restore failures rather than reporting `"Color restored"`.

---

#### `F-05` — `P1` Bug: `AppStore.startGammaRecovery()` and `runGammaRecoveryPass()` skip recovery when `preferences.mayWriteGamma == false` even if a LUT restore is still pending

- **Files:**
  - [`Sources/MonitorFlux/Stores/AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift) (lines `802-826`)
  - [`Sources/MonitorFlux/Services/GammaTemperatureService.swift`](../../Sources/MonitorFlux/Services/GammaTemperatureService.swift) (lines `62-78`, `196-205`)
- **Broken invariant & root cause:**
  1. `GammaTemperatureService` is designed so that if restoring a baseline LUT fails when Warmth is turned Off, the display's baseline remains in `baselines` and is retried on subsequent `apply()` calls (`testFailedRestoreRemainsPendingUntilSuccessfulRetry` in `GammaTemperatureServiceTests.swift:71-89`).
  2. However, `AppStore.startGammaRecovery()` (`lines 802-809`) and `runGammaRecoveryPass()` (`lines 811-820`) both guard on `preferences.mayWriteGamma`.
  3. When Warmth is `.off` and all displays have `gammaBrightness == 100`, `preferences.mayWriteGamma` is `false`. If a LUT restore fails (e.g. while a display is waking or switching modes), `startGammaRecovery()` immediately cancels `gammaRecovery`, so the 500 ms / 1.5 s / 3.5 s post-settle recovery passes never run.
- **Impact:**
  - A transient LUT restore failure when turning Warmth Off leaves the monitor stuck with a warmed/dimmed gamma table for up to 60 seconds (until the periodic minute timer calls `reconcileColor()`).
- **Remediation plan:**
  - Expose `var hasPendingRestore: Bool { !baselines.isEmpty }` on `GammaTemperatureService`.
  - Update `startGammaRecovery()` and `runGammaRecoveryPass()` to check `preferences.mayWriteGamma || gammaService.hasPendingRestore`.
  - In `reconcileColor()`, if `gammaService.hasPendingRestore` is `true` after `gammaService.apply(...)`, trigger `startGammaRecovery()` so failed restores retry at 500 ms / 1.5 s / 3.5 s even outside topology events.
- **Regression proof:**
  - Add a unit test verifying that a failed restore when transitioning to `colorMode = .off` arms `gammaRecovery` and retries until `hasPendingRestore` becomes `false`.

---

#### `F-06` — `P1` Bug: `AppStore.refreshLocationMismatch()` ignores stored `preferences.locationTimeZoneID` and `AppPreferences.normalized()` does not validate `locationTimeZoneID`

- **Files:**
  - [`Sources/MonitorFlux/Stores/AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift) (lines `642-672`)
  - [`Sources/MonitorFlux/Models/AppPreferences.swift`](../../Sources/MonitorFlux/Models/AppPreferences.swift) (lines `482-498`)
  - [`Sources/MonitorFlux/Services/ColorSchedule.swift`](../../Sources/MonitorFlux/Services/ColorSchedule.swift) (lines `48-51`)
- **Broken invariant & root cause:**
  1. `AppPreferences` persists `locationTimeZoneID: String` (`AppPreferences.swift:196`), set from the chosen `Place.timeZoneID` in `applyPlace` (`AppStore.swift:635`) or from `PlaceIndex.nearest` on a Core Location fix (`AppStore.swift:1202`).
  2. `ColorSchedule.resolved` (`ColorSchedule.swift:49-51`) computes sunrise/sunset using `TimeZone(identifier: preferences.locationTimeZoneID) ?? .current`.
  3. Yet `AppStore.refreshLocationMismatch()` (`AppStore.swift:642-672`) completely ignores `preferences.locationTimeZoneID` and always spawns a `Task` to load `PlaceIndex` and call `index.timeZoneID(nearLatitude: latitude, longitude: longitude)`.
  4. This creates two broken invariants:
     - **Boundary divergence:** Near a timezone border where a user picks City A (stored in `locationTimeZoneID`) or where coordinates were rounded to 4 decimal places, `index.timeZoneID(nearLatitude:longitude:)` can return a neighboring city's timezone while `SolarCalculator` uses `preferences.locationTimeZoneID`.
     - **Unvalidated imported `locationTimeZoneID`:** `AppPreferences.normalized()` (`lines 482-498`) only resets `locationTimeZoneID` when `parsedCoordinates == nil`. If a user imports a settings JSON with valid coordinates and an invalid `locationTimeZoneID` (e.g. `"Invalid/Zone"`), `ColorSchedule.resolved` falls back to `TimeZone.current` while `refreshLocationMismatch()` looks up the coordinate's timezone in `PlaceIndex` and displays a false `"Traveling?"` warning claiming the schedule is running in a foreign timezone when it is actually running in `TimeZone.current`.
- **Impact:**
  - The `"Traveling?"` warning card and `SolarCalculator` can disagree on which timezone the schedule is actually using.
- **Remediation plan:**
  - In `AppPreferences.normalized()`, when `!locationTimeZoneID.isEmpty && TimeZone(identifier: locationTimeZoneID) == nil`, clear `locationTimeZoneID = ""`.
  - In `AppStore.refreshLocationMismatch()`, if `!preferences.locationTimeZoneID.isEmpty, TimeZone(identifier: preferences.locationTimeZoneID) != nil`, evaluate `LocationStaleness.check(placeZoneID: preferences.locationTimeZoneID, ...)` synchronously without loading `PlaceIndex`; only fall back to `index.timeZoneID(nearLatitude:longitude:)` when `locationTimeZoneID` is empty (raw coordinate entry or legacy saved preferences).
- **Regression proof:**
  - Add tests in [`Tests/MonitorFluxTests/PreferencesMigrationTests.swift`](../../Tests/MonitorFluxTests/PreferencesMigrationTests.swift) and [`Tests/MonitorFluxTests/LocationStalenessTests.swift`](../../Tests/MonitorFluxTests/LocationStalenessTests.swift) verifying invalid `locationTimeZoneID` normalization and direct `locationTimeZoneID` precedence in `refreshLocationMismatch()`.

---

#### `F-07` — `P2` Bug: `PreferencesStore.load` leaks orphaned corrupt-recovery blobs in `UserDefaults`

- **Files:**
  - [`Sources/MonitorFlux/Stores/PreferencesStore.swift`](../../Sources/MonitorFlux/Stores/PreferencesStore.swift) (lines `50-71`, `90-99`)
- **Broken invariant & root cause:**
  - In `PreferencesStore.load(defaults:)` (`lines 58-66`), when a corrupt payload at `MonitorFlux.preferences.v1` differs from an existing `pendingRecovery.data`, `PreferencesStore` allocates a new `UUID().uuidString`, writes the new corrupt bytes to `MonitorFlux.preferences.v1.corrupt.<newUUID>`, and overwrites `MonitorFlux.preferences.v1.corrupt.currentID` with `<newUUID>`.
  - It never calls `defaults.removeObject(forKey: corruptKeyPrefix + existing.identifier)`. Because `resolveCorruptRecovery(identifier:defaults:)` (`lines 90-99`) only deletes the blob referenced by `currentCorruptIDKey`, the previous `MonitorFlux.preferences.v1.corrupt.<oldUUID>` entry is permanently orphaned in the app's `UserDefaults` domain.
- **Impact:**
  - Repeated corrupt-preference incidents leave uncollectable raw data blobs in the user's preferences plist forever.
- **Remediation plan:**
  - In `PreferencesStore.load(defaults:)`, when `existing?.data != raw`, remove `corruptKeyPrefix + existing.identifier` before writing the new incident key.
- **Regression proof:**
  - Extend `testDistinctCorruptIncidentGetsDistinctIdentifier` in [`Tests/MonitorFluxTests/PreferencesStoreRecoveryTests.swift`](../../Tests/MonitorFluxTests/PreferencesStoreRecoveryTests.swift) to assert `defaults.data(forKey: "MonitorFlux.preferences.v1.corrupt.\(first.identifier)")` is `nil` once the second corrupt incident replaces it.

---

#### `F-08` — `P2` Bug: `finishTopologyRefresh` triggers an intermediate `reconcileColor()` before `reconcileBuiltInDimming()` and `applyScheduledHardware()`

- **Files:**
  - [`Sources/MonitorFlux/Stores/AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift) (lines `773-783`, `2784-2828`)
- **Broken invariant & root cause:**
  - In `finishTopologyRefresh` (`lines 773-783`):
    ```swift
    let seeded = seedMissingDisplayPreferences()
    let reconciledBuiltInDim = reconcileBuiltInDimming()
    applyScheduledHardware()
    if !seeded, !reconciledBuiltInDim {
        reconcileColor()
    }
    ```
  - When a display is newly seeded (such as on first launch or hotplug), `seedMissingDisplayPreferences()` assigns `preferences = next.normalized()` (`line 2805`), which synchronously triggers `preferences.didSet` → `reconcileColor()` **before** `reconcileBuiltInDimming()` and `applyScheduledHardware()` have run.
  - If the built-in display has a legacy sub-100 `gammaBrightness` that `reconcileBuiltInDimming()` is about to normalize to `100` on the very next line (`line 776`), `seedMissingDisplayPreferences()` first writes the stale sub-100 gamma LUT to the built-in display, and `reconcileBuiltInDimming()` immediately overwrites it with `100` — causing an avoidable gamma flash on launch/wake.
- **Impact:**
  - Back-to-back gamma LUT writes during topology completion when both `seedMissingDisplayPreferences()` and `reconcileBuiltInDimming()` (or `applyScheduledHardware()`'s software-brightness path) mutate `preferences`.
- **Remediation plan:**
  - Combine display seeding and built-in dimming normalization into a single `preferences` mutation pass in `finishTopologyRefresh` (or compute the combined post-topology `preferences` before assigning once), then run `applyScheduledHardware()`, and ensure `reconcileColor()` runs at most once against the settled post-topology state.
- **Regression proof:**
  - Add a test in [`Tests/MonitorFluxTests/AppStoreHardwareTests.swift`](../../Tests/MonitorFluxTests/AppStoreHardwareTests.swift) verifying that a topology refresh with both an unseeded external display and a legacy built-in sub-100 gamma state performs only a single settled gamma pass.

---

### 3.2 Performance Issues

---

#### `F-09` — `P2` Performance: `DisplayService.listDisplays()` performs redundant IORegistry walks per display on `@MainActor`

- **Files:**
  - [`Sources/MonitorFlux/Services/DisplayService.swift`](../../Sources/MonitorFlux/Services/DisplayService.swift) (lines `12-71`)
  - [`Sources/MonitorFlux/Support/DisplayIdentity.swift`](../../Sources/MonitorFlux/Support/DisplayIdentity.swift) (lines `76-152`)
  - [`Sources/MonitorFlux/Stores/AppStore.swift`](../../Sources/MonitorFlux/Stores/AppStore.swift) (lines `722-727`)
- **Root cause & measurement:**
  1. During `AppStore.refreshDisplays()` on `@MainActor`, `displayService.listDisplays()` calls `DisplayIdentity.edidInfo(for: id)` (`DisplayService.swift:26`) for each active display. On Apple Silicon, `DisplayIdentity.arm64EDIDInfo(for:)` (`DisplayIdentity.swift:114-141`) opens a full recursive `IORegistryEntryCreateIterator(kIOMainPortDefault, "IOService", kIORegistryIterateRecursively, ...)` walk over the entire `IOService` plane **per display** (`O(N_displays * N_registry_nodes)`).
  2. On the very next line (`DisplayService.swift:28`), if `edid?.name == nil`, `displayName(for:isBuiltIn:edidName:)` calls `ioKitProductName(for: id)` (`lines 43, 52-71`), which iterates `IOServiceMatching("IODisplayConnect")` and calls `IODisplayCreateInfoDictionary` a second time for the same display.
  3. Immediately afterward (`AppStore.swift:726`), `ddcBackend.ddcCapableDisplays(displays)` performs another full recursive `IORegistry` traversal on `@MainActor` (measured at `p50 = 8.474 ms`, `p95 = 12.160 ms` for 2 displays in `AuditPerformanceProbeTests`).
- **Impact:**
  - Multi-monitor setups pay multiple redundant full-plane `IORegistry` walks synchronously on `@MainActor` during every topology refresh.
- **Remediation plan:**
  - Batch EDID discovery in `DisplayIdentity` across all queried `CGDirectDisplayID`s in a single `IORegistry` pass (or share the `DCPAVServiceProxy` / `IODisplayConnect` traversal across the display list), and remove the duplicate `ioKitProductName(for:)` `IODisplayConnect` scan when `DisplayIdentity.iokitEDIDInfo(for:)` already inspected the same service entries.
- **Verification proof:**
  - Add a probe for `DisplayService().listDisplays()` in [`Tests/MonitorFluxTests/AuditPerformanceProbeTests.swift`](../../Tests/MonitorFluxTests/AuditPerformanceProbeTests.swift) and verify `p95` latency drops with single-pass EDID discovery while all `DisplayIdentityTests` pass.

---

#### `F-10` — `P2` Performance: `FluxCurveEditor` and `HardwareScheduleChart` evaluate the 24-hour curve twice per frame and call `Color.resolve(in:)` 290 times per drag tick

- **Files:**
  - [`Sources/MonitorFlux/Views/FluxCurveEditor.swift`](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift) (lines `62-66`, `185-224`, `240-256`, `285-296`)
  - [`Sources/MonitorFlux/Views/HardwareScheduleChart.swift`](../../Sources/MonitorFlux/Views/HardwareScheduleChart.swift) (lines `41-46`, `140-182`)
- **Root cause:**
  1. In `FluxCurveEditor`, every drag event on a curve handle, slider, or preview scrubber redraws the `Canvas` (`lines 62-66`):
     - `drawTemperatureFill` calls `temperaturePath(size:)` (`145` calls to `ColorSchedule.scheduledValue`), and then builds `145` `Gradient.Stop` values where each stop calls `blendedFillColor(from:to:progress:)` (`lines 240-250`), which calls `fillColor(for:).resolve(in: environment)` **twice** (`290` `Color.resolve(in:)` evaluations per frame for 3 static phase colors).
     - `drawTemperatureCurve` then calls `temperaturePath(size:)` a **second** time in the same `Canvas` pass (`145` more calls to `ColorSchedule.scheduledValue`).
  2. In `HardwareScheduleChart`, `drawFill` (`line 141`) and `drawCurve` (`line 156`) both call `valuePath(size:)`, evaluating `ColorSchedule.scheduledHardwareLevel` `290` times per chart per drag tick (`580` times when both brightness and contrast charts are open).
- **Impact:**
  - Avoidable CPU and allocation churn on `@MainActor` at 60–120 Hz mouse-drag rate while scrubbing the preview marker or dragging curve handles.
- **Remediation plan:**
  - In `FluxCurveEditor`, compute `let curve = temperaturePath(size: canvasSize)` once per `Canvas` closure and pass `curve` into `drawTemperatureFill` and `drawTemperatureCurve`; resolve the three `ColorPhase` colors (`Color.Resolved`) once before the `0...144` loop.
  - In `HardwareScheduleChart`, compute `let curve = valuePath(size: canvasSize)` once per `Canvas` closure and pass `curve` into `drawFill` and `drawCurve`.
- **Verification proof:**
  - Verify visual equivalence in `ColorScheduleView` and `DisplayDetailView` (via `--safe` / smoke test) and `swift test`.

---

### 3.3 Engineering Smells & Maintainability Risks

---

#### `F-11` — `P2` Engineering Smell: Unmanaged `passUnretained(self)` pointers without teardown in `CarbonHotKeyRegistrar` / `HotKeyCenter` and `KeyboardControlService`

- **Files:**
  - [`Sources/MonitorFlux/Services/HotKeyCenter.swift`](../../Sources/MonitorFlux/Services/HotKeyCenter.swift) (lines `71-160`)
  - [`Sources/MonitorFlux/Services/KeyboardControlService.swift`](../../Sources/MonitorFlux/Services/KeyboardControlService.swift) (lines `92-144`)
- **Root cause:**
  1. `CarbonHotKeyRegistrar.installHandlerIfNeeded()` (`HotKeyCenter.swift:126-159`) registers an application-global Carbon event handler via `InstallEventHandler(GetApplicationEventTarget(), ..., Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef)`. Neither `CarbonHotKeyRegistrar` nor `HotKeyCenter` implements `deinit` to call `RemoveEventHandler(eventHandlerRef)` or unregister active `EventHotKeyRef` tokens. If an instance is ever deallocated, the Carbon event target retains a dangling pointer to freed memory.
  2. `KeyboardControlService.start()` (`KeyboardControlService.swift:106`) passes `Unmanaged.passUnretained(self).toOpaque()` to `CGEvent.tapCreate(...)`. Its `stop()` method (`lines 121-136`) disables the tap and removes `runLoopSource` from `CFRunLoopGetMain()`, but never calls `CFMachPortInvalidate(tap)` before setting `eventTap = nil`, and `KeyboardControlService` has no `deinit` to stop/invalidate the tap if deallocated while active.
- **Impact:**
  - Latent use-after-free hazard if either service is instantiated/torn down outside the singleton app lifetime (e.g. in integration tests) and incomplete `CFMachPort` teardown on `stop()`.
- **Remediation plan:**
  - Call `CFMachPortInvalidate(tap)` inside `KeyboardControlService.stop()` and add `deinit` cleanup.
  - Add `deinit` to `CarbonHotKeyRegistrar` calling `RemoveEventHandler(eventHandlerRef)` when non-nil, and `deinit` to `HotKeyCenter` unregistering any remaining tokens.
- **Verification proof:**
  - Unit test lifecycle creation/deallocation in `HotKeyCenterTests` and `MediaBindingDispatchTests`.

---

#### `F-12` — `P2` Engineering Smell: `DiagnosticsView` duplicates formatting between UI rows and `reportText()`, producing malformed `"detected ()"` output and inconsistent display ordering

- **Files:**
  - [`Sources/MonitorFlux/Views/DiagnosticsView.swift`](../../Sources/MonitorFlux/Views/DiagnosticsView.swift) (lines `23-25`, `81-88`, `254-322`)
- **Root cause:**
  1. `DiagnosticsView` maintains two separate implementations of its diagnostics dump: the SwiftUI `Form` sections (`lines 36-140`) and `reportText()` (`lines 254-322`).
  2. They have already drifted:
     - In `colorSection` (`lines 81-88`), when `store.gammaConflictDetected == true` and `store.gammaConflictApps.isEmpty` (e.g. macOS Night Shift or an unknown process altered the LUT), the UI displays `"Foreign gamma change detected"`.
     - In `reportText()` (`line 287`), the string interpolation writes `"detected (\(store.gammaConflictApps.joined(separator: ", ")))"`, which outputs `"Gamma conflict: detected ()"` with empty parentheses when `gammaConflictApps` is empty.
  3. Additionally, `DiagnosticsView` iterates `store.displays` (`lines 23, 295`) rather than `store.orderedDisplays` (used by `ContentView` and `QuickControlsView`), so the display order in Diagnostics does not match the sidebar or popup.
- **Impact:**
  - Bug reports copied via "Copy Diagnostics Report" contain `"Gamma conflict: detected ()"` when Night Shift triggers conflict detection, and list displays in raw CoreGraphics order rather than the user's configured display order.
- **Remediation plan:**
  - Extract shared formatting helpers (including `gammaConflictSummary`) and iterate `store.orderedDisplays` in both `DiagnosticsView.body` and `reportText()`.
- **Verification proof:**
  - Add a unit test for the diagnostics report formatting covering `gammaConflictDetected == true` with empty vs. non-empty `gammaConflictApps`.

---

#### `F-13` — `P2` Engineering Smell: Duplicated `TimelineView` marker and drag-strip implementation across `FluxCurveEditor` and `HardwareScheduleChart`

- **Files:**
  - [`Sources/MonitorFlux/Views/FluxCurveEditor.swift`](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift) (lines `90-162`)
  - [`Sources/MonitorFlux/Views/HardwareScheduleChart.swift`](../../Sources/MonitorFlux/Views/HardwareScheduleChart.swift) (lines `66-125`)
- **Root cause:**
  - `timeMarkers(in:)`, `marker(at:in:prominent:draggable:)`, and `minuteOfDay(from:)` (~70 lines of SwiftUI layout, `TimelineView(.everyMinute)` scheduling, and `DragGesture` math) are copy-pasted between `FluxCurveEditor.swift` and `HardwareScheduleChart.swift`.
- **Impact:**
  - Any bug fix, performance tweak, or accessibility improvement to the schedule preview scrubber (see `F-15`) must be duplicated across both files.
- **Remediation plan:**
  - Extract a shared `ScheduleTimeMarkersOverlay` view (and shared `minuteOfDay(from:)` helper) in `Views/` used by both `FluxCurveEditor` and `HardwareScheduleChart`.
- **Verification proof:**
  - Compile and verify both charts render and scrub identically in `ColorScheduleView` and `DisplayDetailView`.

---

### 3.4 Bad UX & Accessibility Gaps

---

#### `F-14` — `P2` UX / Accessibility: `ShortcutRecorder` hides conflict messages behind a hover-only icon and lacks VoiceOver labels on the recorder button and options menu

- **Files:**
  - [`Sources/MonitorFlux/Views/ShortcutRecorder.swift`](../../Sources/MonitorFlux/Views/ShortcutRecorder.swift) (lines `35-123`)
- **Root cause:**
  1. When a shortcut fails to register with Carbon (`conflictMessage != nil`, `lines 44-48`), `ShortcutRecorder` only renders a small yellow `exclamationmark.triangle.fill` icon with `.help(conflictMessage)` — no visible text and no `.accessibilityLabel`. Users who do not hover the icon (and all keyboard/VoiceOver users) cannot tell why the warning icon is shown or which shortcut conflicted.
  2. The recorder `Button` (`lines 49-57`) wraps `shortcutLabel` (which renders separate `keyCap` `Text` tiles like `["⌃", "⌥", "⌘", "U"]` or `"Record"`) without `.accessibilityLabel(label)` or `.accessibilityValue(...)`, so VoiceOver reads fragmented key-cap tokens disconnected from the action name (`label`).
  3. The trailing `"ellipsis.circle"` `Menu` (`lines 59-84`) has no `.accessibilityLabel` or `.help` tooltip, announcing only as an unlabeled menu button next to 20 identical rows in `KeyboardSettingsView`.
- **Impact:**
  - Poor discoverability when a global shortcut conflicts with another app, and confusing VoiceOver navigation across the 20 shortcut rows in the Keyboard pane.
- **Remediation plan:**
  - Render `conflictMessage` as a visible secondary caption (or inline label) and attach it to the row's accessibility value/hint.
  - Add `.accessibilityElement(children: .ignore)`, `.accessibilityLabel("\(label) shortcut")`, and `.accessibilityValue(accessibilityShortcutValue)` on the recorder `Button`, plus `.accessibilityLabel("\(label) shortcut options")` and `.help("Shortcut options")` on the trailing `Menu`.
- **Verification proof:**
  - Verify in `KeyboardSettingsView` that conflict text is visible without hovering and that each recorder button and menu exposes a distinct accessibility label/value.

---

#### `F-15` — `P2` UX / Accessibility: Schedule preview scrubber ("now" line) in `FluxCurveEditor` and `HardwareScheduleChart` is pointer-only and invisible to VoiceOver

- **Files:**
  - [`Sources/MonitorFlux/Views/FluxCurveEditor.swift`](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift) (lines `90-145`)
  - [`Sources/MonitorFlux/Views/HardwareScheduleChart.swift`](../../Sources/MonitorFlux/Views/HardwareScheduleChart.swift) (lines `66-120`)
- **Root cause:**
  - The phase handles in both charts expose `.accessibilityLabel`, `.accessibilityValue`, and `.accessibilityAdjustableAction` (`FluxCurveEditor.swift:318-325`, `HardwareScheduleChart.swift:211-216`), and `MonitorSlider` does the same (`Components.swift:295-309`).
  - However, the draggable time marker (`marker(at:in:prominent:draggable:)`) is constructed from raw `Capsule` + `Circle` shapes with a `DragGesture` and has no accessibility modifiers at all.
- **Impact:**
  - Keyboard and VoiceOver users have no way to scrub or preview the schedule timeline in either `ColorScheduleView` or `DisplayDetailView`.
- **Remediation plan:**
  - On the shared draggable marker (from `F-13`), add `.accessibilityElement()`, `.accessibilityLabel("Schedule preview time")`, `.accessibilityValue(MinuteFormatting.label(for: minute))`, and `.accessibilityAdjustableAction` that steps the preview minute by `±15` minutes (wrapping across `0..<1440`), and mark the non-draggable reference marker `.accessibilityHidden(true)`.
- **Verification proof:**
  - Verify the marker exposes an adjustable accessibility element in both charts.

---

#### `F-16` — `P2` UX: `ColorScheduleView` phase segmented picker does not follow handle drags on `FluxCurveEditor`, leaving the top slider bound to a different phase

- **Files:**
  - [`Sources/MonitorFlux/Views/ColorScheduleView.swift`](../../Sources/MonitorFlux/Views/ColorScheduleView.swift) (lines `105-166`)
  - [`Sources/MonitorFlux/Views/FluxCurveEditor.swift`](../../Sources/MonitorFlux/Views/FluxCurveEditor.swift) (lines `298-326`, `391-409`)
- **Root cause:**
  - In `ColorScheduleView` (Automatic mode), the hero card displays a top slider (`editingLabel` + `temperatureSliderBinding`, `lines 105-117`) controlled by `@State private var selectedPhase: ColorPhase`, right above the `Phase` segmented picker (`lines 126-138`) and `FluxCurveEditor` (`lines 150-160`).
  - Dragging a phase handle on `FluxCurveEditor` (for example the **Bedtime** dot while `selectedPhase` is `.daytime`) updates `nightTemperature`, but never updates `selectedPhase`.
  - As a result, the top slider and its Kelvin readout remain on `"Daytime · 6500 K"` while the user is dragging the Bedtime dot; if the user then drags the top slider to fine-tune the dot they just touched, they unintentionally overwrite `dayTemperature`.
- **Impact:**
  - Disjointed two-control interaction inside the same hero card: the curve handles and the phase picker/slider right above them get out of sync on every handle drag.
- **Remediation plan:**
  - Add an `onSelectPhase: (ColorPhase) -> Void = { _ in }` callback on `FluxCurveEditor` called when a handle is dragged or adjusted via accessibility, updating `selectedPhase` in `ColorScheduleView`.
- **Verification proof:**
  - Dragging any of the three handles on `FluxCurveEditor` selects the corresponding segment (`Daytime`, `Sunset`, `Bedtime`) and binds the top slider to that phase.

---

#### `F-17` — `P3` UX / Accessibility: `ColorScheduleView` time steppers (`Wake`, `Sunset`, `Bedtime`) expose unlabeled `Stepper("")` controls to VoiceOver

- **Files:**
  - [`Sources/MonitorFlux/Views/ColorScheduleView.swift`](../../Sources/MonitorFlux/Views/ColorScheduleView.swift) (lines `569-607`)
- **Root cause:**
  - `timeStepper(_:title:tint:)` builds a custom `HStack` with `Text(title)`, a hidden sizing `Text` with an overlay `Text(MinuteFormatting.label(for: minute))`, and `Stepper("", onIncrement: ..., onDecrement: ...).labelsHidden()`.
  - Because the `Stepper` has an empty label `""` and `.labelsHidden()`, VoiceOver announces three bare unlabeled steppers disconnected from `"Wake"`, `"Sunset"`, and `"Bedtime"` and their current time values.
- **Impact:**
  - Screen-reader users cannot tell which stepper adjusts Wake, Sunset, or Bedtime or hear the updated time as they step.
- **Remediation plan:**
  - Add `.accessibilityLabel("\(title) time")` and `.accessibilityValue(MinuteFormatting.label(for: minute))` to the `Stepper` (and mark the visual label/time `HStack` `.accessibilityHidden(true)` so it isn't read twice).
- **Verification proof:**
  - Inspect accessibility hierarchy of `ColorScheduleView`'s `Day & night schedule` section.

---

#### `F-18` — `P3` UX: `LocationField` suggestion list has no Up/Down arrow-key selection from the search field

- **Files:**
  - [`Sources/MonitorFlux/Views/LocationField.swift`](../../Sources/MonitorFlux/Views/LocationField.swift) (lines `50-97`, `122-136`)
- **Root cause:**
  - In `LocationField.editor`, typing a query displays up to 5 inline suggestion buttons (`lines 62-78`), and pressing `Return` always commits `suggestions.first` (`acceptTopSuggestion()`, `lines 126-131`).
  - There is no highlighted suggestion index driven by `↓` / `↑` arrow keys while the `TextField` holds focus, forcing keyboard users to either type a more specific prefix until their city is `#1` or Tab through plain buttons.
- **Impact:**
  - Keyboard friction when picking the 2nd–5th city match (common for identically named cities in different states/countries).
- **Remediation plan:**
  - Add `@State private var selectedIndex = 0` in `LocationField` (clamped/reset on `suggestions` change), handle `.onKeyPress(.downArrow)` and `.onKeyPress(.upArrow)` on the `TextField` to move `selectedIndex`, highlight the selected suggestion row, and have `onSubmit` pick `suggestions[selectedIndex]`.
- **Verification proof:**
  - Verify `↑`/`↓` + `Return` selects the highlighted suggestion in `LocationField`.

---

## 4. Phased Execution Order

Execute and commit each phase as small, independently verified Conventional Commits:

1. **Phase 1 — Hardware, Topology & Gamma Invariants (`P0`–`P1`):**
   - `F-01`: Drain `DDCWriteScheduler.idleCallbacks` when `replaceValidConnections` or `pump` leaves `active == nil && pending.isEmpty`.
   - `F-02`: Advance `topologyGeneration` and reset settlement state on every `refreshDisplays()` entry, even when `topologyIsSettling` is already `true`.
   - `F-03`: Clear `mirroredSnapshots`, `lastSetTables`, and `ownershipByDisplayID` on gamma session end and in `ensureSessionStarted()`.
   - `F-04` & `F-05`: Pass `displays` into `restoreColorTables()`, surface restore failures accurately, and run `gammaRecovery` whenever `gammaService.hasPendingRestore` is true.
2. **Phase 2 — Location, Persistence & Topology Normalization Correctness (`P1`–`P2`):**
   - `F-06`: Validate `locationTimeZoneID` in `AppPreferences.normalized()` and honor `preferences.locationTimeZoneID` in `AppStore.refreshLocationMismatch()`.
   - `F-07`: Remove superseded corrupt-preference blobs in `PreferencesStore.load`.
   - `F-08`: Coalesce `seedMissingDisplayPreferences()` and `reconcileBuiltInDimming()` in `finishTopologyRefresh` so `reconcileColor()` runs once against settled state.
3. **Phase 3 — Lifecycle Hygiene, Performance & Deduplication (`P2`):**
   - `F-11`: Add `CFMachPortInvalidate` and `deinit` teardown to `KeyboardControlService`, `CarbonHotKeyRegistrar`, and `HotKeyCenter`.
   - `F-09`: Single-pass EDID/IORegistry lookup in `DisplayIdentity` / `DisplayService`.
   - `F-10` & `F-13`: Share `ScheduleTimeMarkersOverlay`, deduplicate curve path construction per `Canvas` frame, and pre-resolve phase colors outside the 145-stop loop.
   - `F-12`: Unify `DiagnosticsView` UI and `reportText()` formatting and iterate `store.orderedDisplays`.
4. **Phase 4 — UX & Accessibility Polish (`P2`–`P3`):**
   - `F-14`: Visible conflict caption and VoiceOver labels/values in `ShortcutRecorder`.
   - `F-15`: VoiceOver adjustable action on the shared schedule preview time marker.
   - `F-16`: Sync `ColorScheduleView.selectedPhase` when dragging `FluxCurveEditor` phase handles.
   - `F-17` & `F-18`: VoiceOver labels/values on `ColorScheduleView` time steppers and `↑`/`↓` keyboard selection in `LocationField`.

---

## 5. Verification Matrix

Every remediation commit must pass the following gates before closure:

| Gate | Command | Requirement |
| :--- | :--- | :--- |
| Unit & integration tests | `swift test` | `0` failures; new regression test per finding |
| Strict compiler check | `swift build -Xswiftc -warnings-as-errors` | `0` warnings or errors |
| Isolated launch & persistence guard | `./script/build_and_run.sh --verify` | Exits `0`; no preferences written |
| Window & Dock policy smoke test | `./script/smoke_test.sh` | `open`, `reopen`, and `dock` scenarios PASS |
| Release performance probes | `MONITORFLUX_RUN_PERFORMANCE_PROBES=1 swift test -c release --filter AuditPerformanceProbeTests` | All `p95` budgets (`≤ 8 ms` query, `≤ 25 ms` provider) pass |

---

## 6. Closure Ledger

| ID | Severity | Category | Summary | Status | Commit | Verification |
| :--- | :---: | :--- | :--- | :---: | :---: | :--- |
| `F-01` | `P0` | Bug | `DDCWriteScheduler.replaceValidConnections` can strand `whenIdle` callbacks forever | Open | — | — |
| `F-02` | `P1` | Bug | Direct `refreshDisplays()` during settlement skips `beginTopologySettlement()` | Open | — | — |
| `F-03` | `P1` | Bug | `GammaTemperatureService` retains `mirroredSnapshots` across session resets | Open | — | — |
| `F-04` | `P1` | Bug | `restoreColorTables()` masks failures, skips ownership reconciliation, desyncs UI | Open | — | — |
| `F-05` | `P1` | Bug | `startGammaRecovery()` skips recovery when `mayWriteGamma == false` & restore failed | Open | — | — |
| `F-06` | `P1` | Bug | `refreshLocationMismatch()` ignores `locationTimeZoneID`; `normalized()` skips zone check | Open | — | — |
| `F-07` | `P2` | Bug | `PreferencesStore.load` leaks superseded corrupt-recovery blobs in `UserDefaults` | Open | — | — |
| `F-08` | `P2` | Bug | `finishTopologyRefresh` fires intermediate `reconcileColor()` before built-in normalization | Open | — | — |
| `F-09` | `P2` | Performance | `DisplayService.listDisplays()` performs redundant per-display `IORegistry` walks | Open | — | — |
| `F-10` | `P2` | Performance | `FluxCurveEditor` & `HardwareScheduleChart` duplicate path math & 290 `Color.resolve` calls/frame | Open | — | — |
| `F-11` | `P2` | Smell | Unmanaged `passUnretained(self)` without `deinit` / `CFMachPortInvalidate` cleanup | Open | — | — |
| `F-12` | `P2` | Smell | `DiagnosticsView` `reportText()` outputs `"detected ()"` and uses unordered `displays` | Open | — | — |
| `F-13` | `P2` | Smell | `FluxCurveEditor` & `HardwareScheduleChart` duplicate `TimelineView` marker implementation | Open | — | — |
| `F-14` | `P2` | UX / A11y | `ShortcutRecorder` hides conflict text in tooltip & lacks VoiceOver labels on button/menu | Open | — | — |
| `F-15` | `P2` | UX / A11y | Schedule preview marker in both charts is pointer-only and invisible to VoiceOver | Open | — | — |
| `F-16` | `P2` | UX | `ColorScheduleView` phase picker & top slider do not follow `FluxCurveEditor` handle drags | Open | — | — |
| `F-17` | `P3` | UX / A11y | `ColorScheduleView` time steppers (`Wake`/`Sunset`/`Bedtime`) have empty VoiceOver labels | Open | — | — |
| `F-18` | `P3` | UX | `LocationField` lacks `↑`/`↓` arrow-key selection across inline suggestion rows | Open | — | — |
