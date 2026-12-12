# Developing, testing, and shipping MonitorFlux

Everything you need to run the app without fighting your real displays, drive its UI from
scripts for screenshots/verification, and cut a distributable build.

## Safe mode

Safe mode runs the **full UI** while performing **no display-hardware writes** — no gamma, no
DDC, no backlight. The gamma table is a single, shared, system-wide resource, so a live app
clears it on launch (a flicker), writes its own warmth/brightness over whatever color app you
use, and restores on quit (another flicker). Safe mode makes every `build → launch → quit`
cycle inert, so you can develop without stomping f.lux / MonitorControl or strobing your screen.

It's one launch-time environment variable, read once in `AppStore.init` and never re-checked:

```
MONITORFLUX_SAFE_MODE=1
```

Every hardware-writing path in `AppStore` is guarded on `safeMode` — `reconcileColor` (gamma;
see the test seam below), `runDDCCommand` (brightness/contrast), `applyVolume`, `setNativeBrightness`,
Follow built-in brightness (offsets still tracked, no external writes), `reconcileShades`
(AirPlay overlays), and the media-key `CGEventTap` (not started). What still
runs: all windows/controls, preferences load/save, the display list + hotplug, location/solar
scheduling, and the *computation* of the scheduled temperature (`currentTemperature` updates so
the UI shows the warmth it would apply — it just isn't written). Backlight *reads*
(`DisplayServicesGetBrightness`) still happen; reads have no side effects.

**Test seam (unit tests only).** `AppStore.init` accepts an injected `gammaService`, and with
`allowsSafeModeGammaIO: true` `reconcileColor` drives it even in safe mode, so store tests can
count LUT writes. The injected service **must** be built with fake `GammaTableIO`: one built with
the default `.system` I/O would write real gamma. The flag is ignored without an injected
service, so production cannot opt in, and every other writer stays safe-mode gated.
`withSafeAppStore(gammaService:)` sets it; it also accepts `gammaRestoreRetry` and
`displayRefreshSleep` to drive the restore-retry window and topology quiet periods without real
timers.

The dev scripts set it for you:

| Command | Mode | Touches hardware? |
|---|---|---|
| `./script/build_and_run.sh` | live | **yes** — for actually using the app |
| `./script/build_and_run.sh --safe` | safe | no |
| `./script/build_and_run.sh --test` | isolated UI test | no |
| `./script/build_and_run.sh --verify` | safe | no |
| `./script/smoke_test.sh` | safe | no |
| `swift test` | n/a | no (never launches the app) |

`--verify` and `smoke_test.sh` also use a separate bundle identifier/defaults domain, set
`MONITORFLUX_SUPPRESS_PERSISTENCE=1`, and terminate only the process each script launched. They also
enable `MONITORFLUX_TEST=1` through `launch_test_app.swift`. Test mode implies safe mode and
suppressed persistence even when those flags are omitted. Settings, onboarding, popup-content,
and OSD fixtures are placed on the **non-primary, unmirrored built-in display before showing**,
without activation. A missing/primary/mirrored built-in refuses the launch; there is no fallback
to the work display. Losing the eligible screen terminates the test instance. These launches do
not consume onboarding, write the main-window autosave frame, or stop an already-running copy.
Interactive `--safe` deliberately keeps normal preference persistence; safe mode is a hardware-write
guard, not a disposable profile.

To set it by hand: `MONITORFLUX_SAFE_MODE=1 open -n dist/MonitorFlux.app` (`open` forwards the
shell environment to the launched app). Live `run` is intentionally *not* safe — that's when you
want MonitorFlux to actually control your displays.

## Intel DDC hotplug probe

Use [the hotplug probe](../script/verify_intel_ddc_hotplug.sh) from a Terminal session on a
physical Intel Mac with macOS 14 or later and the Swift 6 development tools. The probe uses the
production Intel backend with direct framebuffer lookup forced to miss. Quit MonitorFlux and any
other monitor-control apps so their reconnect behavior cannot change the replacement’s settings.

1. Enable DDC/CI on two external monitors with distinct EDID serials. Keep Terminal on a
   separate screen. Connect each monitor on the test cable and run the list command to save
   its full identity key. Set `original` and `replacement` to those keys.

   ```sh
   ./script/verify_intel_ddc_hotplug.sh list
   ```

2. Reconnect the original and run a positive control. **This sends a real brightness command.**
   Choose a level from 10 to 90 a few points from the current setting. Verify the change in the
   monitor’s own menu and restore the previous level there. Safe mode disables this command.

   ```sh
   ./script/verify_intel_ddc_hotplug.sh write "$original" 44
   ```

3. Leave the original on the test cable and start the swap test. The probe verifies the original
   monitor’s live EDID before prompting and keeps that I²C connection open. Wait for the prompt,
   connect the replacement on the same cable and port, wait for its picture, then press Enter.

   ```sh
   ./script/verify_intel_ddc_hotplug.sh swap "$original" "$replacement"
   ```

Swap mode forwards only synchronous EDID base-block reads, including the offset byte sent to
the EDID device. The probe checks every bus the backend tries.

- **Pass (exit `0`)** requires the original EDID before the prompt and the specified replacement’s
  EDID rejected by the fallback on that same open bus, with zero write attempts across all buses.
- **Fail (exit `1`)** means the fallback reported success or attempted a disallowed transaction.
  The probe blocks every such transaction before IOKit, including a DDC/CI write to `0x6E` on
  a later retry. A link that keeps reporting the original EDID can trigger this write attempt.
- **Inconclusive (exit `2`)** covers an unverified original, a disconnected bus, or a replacement
  seen only on another bus, provided no write was attempted.

For on-wire confirmation, first capture the positive control on the display-facing link.
Then capture through the swap and probe exit and check for zero writes to DDC/CI address
`0x37` in seven-bit notation. The probe exercises replacement between the two live EDID reads.

Run `./script/verify_intel_ddc_hotplug.sh self-test` on either architecture to check the
write veto and result handling with simulated I²C.

## UI test / screenshot hooks

Use `./script/build_and_run.sh --test` for background captures. It creates an isolated
`MonitorFlux-Test.app` and prints the child PID; terminate that PID after capture, never a
same-name running user app. The default opens the settings window; set `MONITORFLUX_OPEN_MAIN=0`
for popup/OSD/onboarding-only fixtures. The real system popup and native OSD are replaced with
the same popup content/custom OSD in test panels, so these captures do not prove native menu-bar
anchoring or native bezel behavior. Window shortcuts and activation/⌘-Tab tests require a
separately coordinated interactive run; test mode never activates, even with `OPEN_MAIN=activate`.
File dialogs, permission requests, and links that open System Settings are inert in test mode:
their system-owned windows cannot be placed by the app. Self-snapshots require Screen Recording
permission to be granted beforehand; test mode refuses capture instead of requesting it.

Placement verification (2026-10-24): 362 unit tests (two optional probes skipped, no failures)
and the strict Swift build passed. A combined background capture showed settings (800×652),
onboarding (460×488), popup content (312×586), and custom OSD (200×200) wholly on the secondary
built-in display. All four window-ID screenshots were inspected, and the foreground process
remained unchanged through forced Dock policy changes and an `OPEN_MAIN=activate` request.
The isolated launch verifier passed on that arrangement. After the host changed to a built-in-only
primary screen, final verify/smoke attempts correctly refused at preflight; the full reopen/Dock
smoke matrix remains to be run with a secondary built-in display. These checks do not establish
native menu-bar anchoring, native OSD appearance, interactive keyboard behavior, or physical
display-disconnect timing.

Launch-time environment variables that jump the app straight into a state, so a screenshot or
smoke run doesn't have to script the sidebar. All are read once at launch. Combine freely, e.g.
`MONITORFLUX_TEST=1 MONITORFLUX_FAKE_DISPLAYS=2 MONITORFLUX_SELECT=display
MONITORFLUX_OPEN_MAIN=1`.

| Variable | Value | Effect |
|---|---|---|
| `MONITORFLUX_TEST` | `1` | non-activating, hardware-safe, nonpersistent UI fixtures on the non-primary built-in display only; automatically set by the test launcher |
| `MONITORFLUX_OPEN_MAIN` | `1` / `reopen` / `activate` | open the main window on launch; `reopen` closes and reopens it. Test mode treats `activate` as non-activating too |
| `MONITORFLUX_SELECT` | `general` / `keyboard` / `color` / `diagnostics` / `display` / `display:<name>` | select a sidebar pane (`display` = first external; `display:<substr>` targets one by name) |
| `MONITORFLUX_FAKE_DISPLAYS` | count (1–4) | inject mock displays (index 0 DDC, 1 non-DDC, 2 AirPlay/virtual…) alongside the real ones |
| `MONITORFLUX_EXPAND_ADVANCED` | `1` | force a display pane's Advanced block open (persisted toggle is bypassed for the shot) |
| `MONITORFLUX_SCROLL_TO` | `warmth` / `brightness` / `advanced` / `schedule` (display/Schedule panes), `backup` (General), `shortcuts` (Keyboard), `color` / `ddc` (Diagnostics) | scroll a display pane's section into view on launch, so below-the-fold content (e.g. the schedule charts) is captured by window id with no live-UI scrolling; pair with `EXPAND_ADVANCED` for the `advanced`/`schedule` anchors |
| `MONITORFLUX_SNAPSHOT` | `<path>` / `1` | capture the settings window's *own* pixels to a PNG (ScreenCaptureKit) then quit — a faithful, self-contained shot with no external capture script and no live-UI control; frame it with `SELECT` / `EXPAND_ADVANCED` / `SCROLL_TO`. `1` → a default temp path. **Needs the app to hold Screen Recording permission** (the first run registers it and may return nothing; grant it once, then it's reliable) |
| `MONITORFLUX_ZOOM_STEP` | `0`–`8` | settings-window zoom step |
| `MONITORFLUX_OPEN_POPUP` | `1` | in test mode, show popup content in a background panel on the built-in display |
| `MONITORFLUX_SHOW_OSD` / `MONITORFLUX_OSD_FRACTION` / `MONITORFLUX_OSD_HOLD` | — / 0…1 / `1` | drive the OSD bezel for capture; test mode always uses the custom panel on the built-in (`OSD_HOLD` keeps it up ~60 s) |
| `MONITORFLUX_FORCE_DOCK` / `MONITORFLUX_DOCK_OFF_AFTER` / `MONITORFLUX_DOCK_ON_AFTER` | on-off / seconds / seconds | force Dock presence / drop it after a delay / raise it after a delay (the two `_AFTER` hooks drive the real toggle for a recording, with persistence suppressed) |
| `MONITORFLUX_LOCATION_DEMO` / `MONITORFLUX_LOCATION_QUERY` | search query / prefix | pin a searched place in Follow-sunset (`tokyo` trips the traveling hint on a Pacific-time Mac) / open the Location row mid-search showing the suggestion list. Both in-memory only; pair with `SELECT=color SCROLL_TO=schedule` |
| `MONITORFLUX_SHOW_ONBOARDING` / `MONITORFLUX_ONBOARDING_PAGE` | `1` / page index | show onboarding at a given page |
| `MONITORFLUX_SHORTCUT_WARNING_DEMO` | `unsafe` / `internal` / `external` | seed the Keyboard pane's unsafe-import warning or an internal/external recorder conflict; in-memory only |
| `MONITORFLUX_APPEARANCE` | `light` / `dark` | force a snapshot fixture appearance without changing the Mac's setting; in-memory only |
| `MONITORFLUX_LOCATION_RECOVERY_DEMO` | `1` | seed the persistent invalid-location recovery warning in Follow-sunset; in-memory only |
| `MONITORFLUX_CORRUPT_PREFERENCES_DEMO` | `1` / `2` | seed one (or two) corrupt-settings recovery incidents in General ▸ Backup; pair with `MONITORFLUX_SCROLL_TO=backup`; in-memory only |
| `MONITORFLUX_GAMMA_CONFLICT_DEMO` | `unknown` / `app` | safe mode only: hold a detected gamma conflict with an unknown writer (or "f.lux") for the Diagnostics row and conflict banner; in-memory only |
| `MONITORFLUX_POPUP_SCROLL_TO_LAST` | `1` | scroll the popup card viewport to the last display for reachability captures; pair with `MONITORFLUX_OPEN_POPUP=1` |
| `MONITORFLUX_NATIVE_BRIGHTNESS_FAILURE_DEMO` | `read` or `unread` | seed the built-in backlight failure card without calling DisplayServices; in-memory only |
| `MONITORFLUX_DDC_FAILURE_DEMO` | `brightness`, `contrast`, or `volume` | seed a scoped external-display write failure without calling DDC; pair with fake displays |
| `MONITORFLUX_HARDWARE_PREVIEW_DEMO` | `1` | seed scheduled brightness/contrast and hold a 10:00 PM preview for the display-pane Reset row; pair with a fake DDC display |
| `MONITORFLUX_DISMISS_HINT_AFTER` | seconds | auto-dismiss the "no external monitors" hint |

Screenshots are taken by window id (`script/_shot_sck.swift`), or the app can shoot *itself* —
`MONITORFLUX_SNAPSHOT` renders its real composited window to a PNG in one launch, so a
below-the-fold check needs no external capture tool and never drives the live UI. (Both go
through ScreenCaptureKit, so both are faithful to window materials/vibrancy — an offscreen
`ImageRenderer` pass would flatten those. See `Services/WindowSnapshot.swift`.) The zoom harness
lives in [`prototype-zoom-matrix/`](../prototype-zoom-matrix/). `swift test` covers the pure logic
(schedule resolution, hybrid-brightness math, preference migration, color signature) — it renders
nothing, so it says nothing about layout; deeper "a control exists and moving it changes state"
assertions need XCUITest (an Xcode UITest target).

## Launch smoke test

`./script/smoke_test.sh` builds the app and runs three scenarios to catch the window
regressions unit tests can't (not opening, opening blank/duplicated/off-screen):

- `MONITORFLUX_OPEN_MAIN=1` — open the detailed window once.
- `MONITORFLUX_OPEN_MAIN=reopen` — open, close, then reopen (the path users hit by clicking
  Settings again after closing).
- A Dock-policy pass (`MONITORFLUX_FORCE_DOCK` on/off), asserting the LaunchServices app type is
  Foreground vs UIElement with the window on screen either way.

For each it asserts via `CGWindowList` that exactly one sizable window is on screen **and
contained on the non-primary built-in display** — the containment check is what catches a reopened window that
orders front off-screen or oversized. A passing smoke test checks *geometry only*; it does not
prove the window rendered, so screenshot and read the actual window for content. Deeper "a
control exists and moving it changes state" assertions need XCUITest (an Xcode UITest target),
which a pure SwiftPM package doesn't provide.

## Distributing (Developer ID signing + notarization)

`./script/make_dmg.sh` builds a universal app with both arm64 and x86_64 slices and checks them
before packaging. Interactive builds stay native for fast iteration; set `UNIVERSAL_BUILD=1`
to verify a universal bundle locally without creating a DMG.

With no signing arguments it produces an **ad-hoc signed** `.dmg` — it works, but
Gatekeeper blocks a normal double-click (right-click ▸ Open the first time). For a
double-click-to-open download, sign with a **Developer ID** certificate, notarize, and staple.

### No entitlements needed

Notarization requires the **hardened runtime**, and MonitorFlux uses private APIs — but the
hardened runtime doesn't break them:

- **IOAVService** (Apple Silicon DDC) and **CGDisplayIOServicePort** (Intel DDC) are bound with
  `@_silgen_name`, resolved at **link time** against already-linked Apple frameworks.
- **DisplayServices** (backlight), **OSD.framework** (`OSDManager`), and **CoreDisplay** (AirPlay
  detection) are `dlopen`'d at runtime from system paths. Under the hardened runtime `dlopen` is
  governed by **library validation**, which permits Apple- or team-signed libraries; all three
  are Apple-signed. Verified by `dlopen`ing DisplayServices from a hardened-runtime binary with
  no entitlements, and by running the app re-signed with `--options runtime`.

So **no entitlements file and no `disable-library-validation`**. (Accessibility, Location, and
global hotkeys are runtime TCC permissions the user grants, not entitlements.) Notarization is a
malware scan, not an API-policy review — private-API use doesn't cause rejection (MonitorControl
ships notarized with the same IOAVService approach).

### One-time setup

1. A paid **Apple Developer Program** membership.
2. A **Developer ID Application** certificate in your login keychain — confirm with
   `security find-identity -v -p codesigning`.
3. Store notary credentials once with an **app-specific password** (not your Apple ID password):

   ```sh
   xcrun notarytool store-credentials "MonitorFlux" \
     --apple-id "you@example.com" --team-id "TEAMID" --password "abcd-efgh-ijkl-mnop"
   ```

### Build a notarized .dmg

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="MonitorFlux" \
  ./script/make_dmg.sh
```

The script builds an optimized release `.app`, re-signs it with your Developer ID + hardened
runtime (`--options runtime`) + secure `--timestamp`, assembles and signs the `.dmg`, submits it
to Apple's notary service (`notarytool submit --wait`, a few minutes), then staples the ticket
so it verifies offline. Check with:

```sh
spctl -a -t open --context context:primary-signature -v dist/MonitorFlux-0.1.0.dmg
xcrun stapler validate dist/MonitorFlux-0.1.0.dmg
```

Notes: pass only `SIGN_IDENTITY` (omit `NOTARY_PROFILE`) to sign without notarizing, for a quick
local check. The app has no embedded frameworks or helper tools, so a single `codesign` of the
`.app` is enough (no `--deep`). If you ever add a bundled framework or XPC helper, sign nested
code inside-out before the app and re-test notarization.
