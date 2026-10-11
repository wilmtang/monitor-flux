# Codebase audit follow-up — 2026-10-10

Status: all eight findings implemented; local regression checks passed. Physical-hardware and
distribution proof remains open as listed below. This follow-up does not close the remaining
items in the [2026-08-11 audit](codebase-audit-2026-08-11.md).

Audit baseline: clean commit `ec69f24`. Implementation is recorded in focused local commits;
no push or publication was performed.

## Findings and disposition

| Finding | Result | Regression evidence | Commits |
| --- | --- | --- | --- |
| Gamma cleanup can restore a departed display's LUT onto a recycled route or mirror child. | Only current physical/profile owners with a verified effective master can receive restoration. Mirror-child baselines are parked by owner and reused when independent again. Incomplete inventories cannot trigger a session-wide reset. | Fake LUT tests cover recycled IDs, migrated mirror children, missing masters, and mirror-to-independent restoration without compounding. | `b314f0a`, `9e5c019`, `e58e821` |
| Lazy DDC matching lets a weak match consume another monitor's service. | Capability discovery atomically reserves the complete one-to-one route map. Serial/model contradictions are rejected; stronger and constrained matches precede broad model matches. Writes and retries use the same reserved owner map. Ambiguous metadata-free routes remain unavailable. | Packet/matching/cache tests cover exact-vs-weak reservation, constrained ties, distinct serialless assignments, contradictory metadata, ambiguous fallbacks, and route-owner changes. | `37c4603`, `173b5bf` |
| An old DDC-idle callback can release a newer topology barrier early. | Every display callback advances the refresh revision, including while settling. Older idle completions cannot finish the new refresh. | A safe-store integration test holds an old backend operation across two callbacks and checks the newest quiet period. | `fa0f9ca` |
| Termination during settlement defers gamma restoration until after exit. | Normal quit and SIGTERM stop replay and synchronously restore gamma using a fresh display inventory. Old refresh work is invalidated. | Fake LUT tests cover moved/profile-changed owners at quit; a safe-store test proves delayed topology replay remains blocked after termination. Safe launch verification exercises SIGTERM cleanup. | `fa0f9ca` |
| Native-only release packaging does not produce the advertised Intel executable. | DMG builds request both arm64 and x86_64. The builder and release workflow require both slices before continuing. Interactive builds remain native for speed. | Both architectures compile with warnings treated as errors; the local release bundle is checked with `lipo -verify_arch arm64 x86_64`. | `dba1a83` |
| Ending a schedule preview replaces a held manual override with the calculated schedule target. | The journal captures actual live brightness/contrast and exact hardware/software brightness components. Inactive-phase edits preserve the snapshot; a changed live scheduled output rebases it. Manual adjustment ends preview before accepting the new value. | Safe-store/journal tests cover manual 30% against an 80% schedule, contrast restoration, exact hybrid/software components, inactive-phase edits, and manual adjustment during preview. | `7c051c5` |
| A failed native-backlight read discards the accepted level and presents an invented midpoint. | The last known level survives only for the same physical owner; failure/recovery is surfaced. Unknown built-in levels cannot seed brightness shortcut steps. | Injected read tests cover 20%-failure-70% recovery and recycled-route rejection. | `40d5a82` |
| An old custom OSD fade can hide a newly shown bezel. | Presentation revisions guard timer/fade completion, and a new presentation supersedes the in-flight alpha animation. | A delayed-completion test rejects the old fade; a real AppKit timing probe confirms the renewed bezel stays visible at alpha 1 after the old fade completes. | `ab619b5` |

## Local verification

- `swift test`: 348 tests, two optional host-specific performance probes skipped, zero failures.
- `swift build -Xswiftc -warnings-as-errors`: passed for arm64.
- `swift build --arch x86_64 -Xswiftc -warnings-as-errors` with a separate scratch directory: passed.
- `./script/build_and_run.sh --verify`: passed using its isolated safe-mode bundle and preferences
  domain. The verifier cleans up its exact child PID.
- `UNIVERSAL_BUILD=1 BUILD_CONFIG=release ./script/build_and_run.sh --bundle`: passed for the
  isolated `dist/MonitorFlux-Universal-Check.app`; its executable contains both x86_64 and arm64,
  verified with `lipo -verify_arch arm64 x86_64`. The app icon and offline place resource bundle
  are included.
- `bash -n script/build_and_run.sh script/make_dmg.sh` and `git diff --check`: passed.
- The settings window and renewed custom OSD were captured with ScreenCaptureKit and visually
  inspected. The populated settings window rendered correctly; the bezel showed the renewed
  contrast value. ScreenCaptureKit flattens HUD vibrancy, so these captures do not prove its blur.

Tests use fake LUT/DDC boundaries or safe-mode mock displays. No real gamma, DDC, or backlight
writes were used for this remediation's verification.

## Proof still open

- Real hotplug/mirroring/profile changes, gamma restoration, and DDC/backlight behavior on physical
  monitors, docks, and KVMs. Identical serialless monitors still require physical routing checks.
- Runtime launch and native Intel DDC on an Intel Mac; cross-compilation and a universal slice do
  not prove runtime behavior.
- Remote CI/release workflow execution, Developer ID signing, notarization, and distribution. The
  local bundle was built only; no release or publication was attempted.

The implementation addresses the reported defects. These external checks remain separate from
the local regression evidence and from the older audit's open items.
