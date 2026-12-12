# Agent Guide

This repo is a SwiftPM macOS app. Treat display control as a high-risk surface:
small mistakes can flicker monitors, leave gamma tables altered, or send bad DDC
commands to hardware.

## Commit workflow

A request to change code includes authorization to make local commits. Commit automatically;
do not wait for a separate commit request or confirmation unless the user explicitly asks to
leave the work uncommitted.

- Commit each completed independent unit of work before starting another or handing off.
  Keep each commit focused, with its tests and related documentation together.
- Run the checks appropriate to the change before committing. Do not commit knowingly broken
  or incomplete work merely to satisfy this rule; explain any unfinished work and verification
  gaps in the handoff.
- Stage only the files or hunks belonging to the task. Preserve unrelated user-owned changes
  and never bundle them into a commit without explicit authorization.
- Use a lowercase Conventional Commit subject: `<type>: <concise lowercase summary>`. Add a
  body when it records useful context, constraints, or verification the subject cannot convey;
  report only checks actually run and their results.
- Pass multi-paragraph commit bodies with repeated `-m` arguments or `-F`; never embed literal
  `\n` escapes in a shell argument. Inspect `git log -1 --format=raw` after committing.
- Include the commit hash and working-tree status in the handoff. Local commit authorization
  does not authorize pushing, tagging, releasing, or merging; those require an explicit request.

## Commands

- Build and run the app bundle: `./script/build_and_run.sh`
- Verify launch: `./script/build_and_run.sh --verify`
- Background UI fixture on the non-primary built-in display: `./script/build_and_run.sh --test`
- Run tests: `swift test`
- Smoke-test the detailed window opens (not blank / not duplicated): `./script/smoke_test.sh`
- Run without touching hardware: `./script/build_and_run.sh --safe`
- Make Accessibility (media keys) survive rebuilds: `./script/make_dev_cert.sh` (once)

**Safe mode** (`MONITORFLUX_SAFE_MODE=1`, set by `--safe`, `--verify`, and `smoke_test.sh`)
drives the full UI but performs **no gamma/DDC/backlight writes** — so testing doesn't
flicker the screen or fight f.lux/MonitorControl. Use it for any iteration where you only
need to see the UI. All hardware-writing paths in `AppStore` are gated on `safeMode`. Full
breakdown: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

Stop the running dev app before doing risky gamma work (or just use `--safe`):

```sh
pkill -x MonitorFlux || true
```

## Architecture

- `App/`: SwiftUI app entrypoint and AppKit delegate. Launches menu-bar-first
  (`LSUIElement`). **Dock policy = "Show in Dock" AND the settings window is open**: with the
  setting on the app is `.regular` (Dock icon, ⌘-Tab, ⌘Q quits) *while the settings window is
  open* and drops to `.accessory` when it closes, so the icon follows the window; with the
  setting off it's always `.accessory` (menu-bar only, not ⌘-Tab-able). Re-evaluated on the
  toggle, on `showMainWindow`, and on the window's `willClose` (deferred, since `isVisible` is
  still true inside willClose). Entering `.regular` parks the app at the *end* of the ⌘-Tab
  list unless an `NSApp.activate` is issued **after** the policy flip (the switcher promotes on
  a post-registration activation, not a pre-flip one). So `showMainWindow` **orders the window
  on screen without activating → flips to `.regular` → then activates** (`activateMainWindow`),
  which lands the app at the front — verified with a real ⌘-Tab (see `docs/DESIGN.md` "⌘-Tab
  switcher promotion"; this regressed twice on the false premise that a nonactivating popup
  promotes "for free" — it does not, in either entry state). The Show in Dock **toggle** has no
  window-opening activation to reorder (the window is already up), so it synthesizes one:
  `promoteInAppSwitcher` bounces activation off the windowless Dock (nothing visible moves) and
  takes it straight back. `MainWindow.performKeyEquivalent` owns ⌘Q for the settings
  window (a MenuBarExtra app has no reliable menu Quit): terminate in `.regular`, close-window
  in `.accessory`. `MONITORFLUX_FORCE_DOCK=on|off` pins `showsDockIcon` for the smoke test. The
  only SwiftUI scene is the `MenuBarExtra`. The detailed window is an AppKit `NSWindow` +
  `NSHostingController` managed by `AppStore.showMainWindow()` — NOT a `WindowGroup`/
  `Settings` scene, because `openWindow` from a `.window` `MenuBarExtra` in an accessory
  app opens blank, duplicate windows. All app-level settings live in the window's panes so
  they're reachable without an app menu: Dock/login/window options and settings export/import
  ("Backup") in "General", the media-key toggle and custom shortcut recorders in "Keyboard";
  Diagnostics keeps only the developer actions (report, gamma restore, factory reset). **Window-sizing
  gotcha (regressed twice — do not change without screenshotting):** the content MUST be an
  `NSHostingController` (a bare `NSHostingView` renders a `NavigationSplitView` blank), its
  default `sizingOptions` MUST stay (clearing them also blanks the columns), and the root
  view is `.frame(idealWidth:idealHeight:)`-pinned so the controller doesn't size the window
  to the tall detail pane (that produced an off-screen ~880x3305 "blank" window). Detail
  panes scroll internally (every pane is a full-bleed grouped `Form` — no extra `.padding()`
  around it, and `ColorScheduleView`'s hero rides in the form as its first section so its
  edges align with the cards below). Default content size is
  `mainWindowDefaultSize` (800×600) — a comfortable default, not a constraint: the grouped
  forms cap and center their own content width, so wider windows stay well-formed. A detail-pane
  row that cannot shrink (fixed-size children, a fixed `.frame(width:)`) makes the split view
  wider than the window at large zoom and clips the sidebar and cards on both sides — give such
  rows a `ViewThatFits` fallback and check zoom steps 5 and 8 (`MONITORFLUX_ZOOM_STEP`). The sidebar
  width scales with the zoom only up to a cap (`settingsSidebarWidth`, 340 pt ideal) so the
  detail pane keeps most of the default window at 200%. The sidebar is collapsible by dragging
  the divider, so `ContentView` binds `columnVisibility` and adds a toolbar sidebar toggle (⌃⌘S)
  — otherwise a collapsed sidebar can't be brought back.
- **Window zoom** (`⌘+`/`⌘-`/`⌘0`, persisted as `AppPreferences.fontSizeStep`): semantic
  sizing only — root `.font(.system(size:))` + stepped `.controlSize` on `ContentView`,
  explicit fonts on the sidebar rows/headers (the sidebar list style ignores the environment
  font — the font must sit on the `Text` inside each `Label`), and `zoomFont(...)`
  (`Support/ZoomFont.swift`) instead of fixed text styles like `.font(.caption)` in
  settings-window views. Dynamic Type is inert on macOS (measured — pixel-identical A/B), so
  don't reach for `.dynamicTypeSize`. NEVER reintroduce a geometric zoom: NSView bounds
  scaling, CALayer transforms, `NSScrollView.magnification`, and `.scaleEffect` were each
  tried and ALL break click routing for SwiftUI content in a large `NSHostingView` — sidebar
  clicks surviving is a false positive (it's NSTableView-backed). Evidence + regression
  harness: [docs/DESIGN.md](docs/DESIGN.md), `prototype-zoom-matrix/`.
- `Services/HotKeyCenter.swift`: custom global shortcuts via Carbon `RegisterEventHotKey`
  (no Accessibility needed). Behind a `HotKeyRegistering` protocol so conflict bookkeeping is
  unit-tested with a fake. `Views/ShortcutRecorder.swift` captures combos with an app-level
  `NSEvent` local monitor — NOT an `NSViewRepresentable` (SwiftUI doesn't route key events to
  an embedded NSView, so capture silently never fires).
- `Services/AudioCapabilityService.swift`: CoreAudio detection of which displays have
  speakers (HDMI/DisplayPort output device, exact normalized name match) — gates the DDC
  volume slider so speakerless monitors don't show one.
- `Support/DisplayIdentity.swift`: stable per-display key from EDID (vendor/model/serial),
  NOT `CGDirectDisplayID` (which churns across reconnect/reboot). Preferences are keyed by it.
- `Models/`: persisted app/display preferences and navigation selection. Three
  color phases (Daytime/Sunset/Bedtime) via `ColorPhase`; `ScheduleSource`.
- `Stores/AppStore.swift`: main actor state owner and mutation gateway. Owns the
  `LocationService`. The extractable machinery lives beside it in focused, tested units it
  delegates to: `App/WindowCoordinator.swift` (builds/re-anchors the settings + onboarding
  windows; `MainWindow` lives there), `Services/DDCWriteScheduler.swift` (the 45 ms
  leading-edge throttle + trailing settle for live DDC drags), and the pure planners below —
  the store executes what they return.
- `Support/ScheduledHardware.swift`: pure planning for the day/night brightness/contrast
  schedule — which writes are due at a minute, with the "only write when the target changes"
  tracking that lets manual tweaks hold, and the built-in/backlight skip rules.
- `Support/SchedulePreview.swift`: pure planning for the scrub preview — the warmth, the
  preview copy of the preferences carrying the software brightness component (stored prefs
  are never mutated, by construction), and the transient DDC writes. Warmth is only overridden
  to the previewed minute's color when it's actually **scheduled** (`colorMode == .clock`); in
  Off/Fixed a hardware-chart scrub previews brightness/contrast but leaves warmth exactly as it
  applies live, so it never warms the screen to a value the user's mode will never use.
- `Support/BuiltInDimming.swift`: pure normalization of legacy built-in dimming state
  (migrated `.automatic`, stale sub-100 gamma) for backlight-driven built-ins.
- `Support/BuiltInBrightnessFollow.swift`: pure planning for **Follow built-in brightness** —
  one-way, offset-based tracking of the built-in backlight by eligible externals (the built-in
  is read-only to it; see the backlight rule below and `docs/DESIGN.md`). Driven by a ~2 s poll
  while enabled; scheduled displays are skipped; a follower with no offset is adopted where it
  sits, so on/off/reconnect never moves anything by itself.
- `Support/DisplayControlSync.swift`: pure planning for the linked-contrast fanout (absolute
  copy, external-DDC-only, skips contrast-scheduled displays).
- `Support/HotkeyBindings.swift`: pure derivation of the active Carbon/media shortcut maps
  from the saved bindings (defaults vs. customs, `.disabled`, the fine-adjustments gate).
- `Services/GammaPlan.swift`: pure gamma intent planning.
- `Support/GammaCompositor.swift`: pure math for warmth + brightness + contrast.
- `Support/HybridBrightness.swift`: pure math for the **unified brightness** scale — one
  0…1 position per display covering hardware (DDC/backlight) above the fixed 25% handoff
  notch and software (gamma, floored at 15% or 0 with "Allow dimming to black") below.
  `AppStore.brightnessControlKind(for:)` routes each display (hybrid / hardware-only /
  software-only / shade / unavailable) from its capabilities + per-display `DimmingMode`
  (resolved by `DimmingMode.resolved(_:isBuiltIn:)`: externals default `.automatic`, the
  built-in defaults `.hardware` and is **binary** — all-backlight or all-software, never
  hybrid, so flicker-sensitive users can park the backlight and dim purely in software);
  the slider, media keys, OSD fraction, and scheduled brightness targets all speak this
  scale via `unifiedBrightness`/`setUnifiedBrightness`/`scheduledComponents`.
- `Support/SolarCalculator.swift`: pure NOAA sunrise/sunset from lat/long.
- `Support/PlaceIndex.swift`: pure offline city/ZIP search behind the Follow-sunset **Location**
  row (`Views/LocationField.swift`). Reads the committed `Resources/places.tsv` (regenerated by
  `script/make_place_index.swift` from GeoNames + the US Census ZCTA gazetteer): diacritic-folded
  prefix search ranked by population, 5-digit-ZIP and raw-`lat,lon` classification, and
  `nearest(...)` to name a Core Location fix (and borrow its IANA timezone) with no reverse
  geocode. Loaded once off-main via `AppStore.loadedPlaceIndex`. **No geocoding service** — this
  is what keeps the schedule "computed on-device"; MapKit/`CLGeocoder` were rejected (network,
  and `CLGeocoder` is deprecated below the macOS 26 `MKGeocodingRequest`). See `docs/DESIGN.md`.
- `Support/LocationStaleness.swift`: pure traveling detection — `check(placeZoneID:systemZone:
  now:)` warns only when the schedule's place and the Mac's clock differ by ≥1 h **at now**
  (offsets, not zone ids, so Madrid/Paris stay quiet and Phoenix/Denver differ only in summer).
  Drives `AppStore.locationMismatch` → a dismissible `WarningCard`; a searched location is never
  overwritten automatically (`locationFollowsDevice` gates the every-launch Core Location re-fix).
- `Services/GammaTemperatureService.swift`: the only CoreGraphics gamma writer.
- `Services/NativeDDCBackend.swift`: Intel IOKit IOFramebuffer DDC/CI writes. If CoreGraphics
  supplies no framebuffer, brightness and contrast can use a unique EDID identity captured in
  the complete display inventory. Verify live EDID on the same open I²C bus before any
  fallback write and recheck the scheduler's connection token after the read.
- `Services/Arm64DDCBackend.swift`: Apple Silicon DDC via the private `IOAVService`.
- `Services/HardwareDDCBackend.swift`: arch-selected native DDC (`#if arch(arm64)`).
- `Services/NativeBrightnessBackend.swift`: real backlight for the built-in/Apple
  panels via the private DisplayServices framework (resolved with `dlopen`/`dlsym`).
- `Services/LocationService.swift`: CoreLocation one-shot fix for the solar schedule.
- `Services/KeyboardControlService.swift`: a `CGEventTap` that routes the brightness/
  volume media keys to the display under the cursor (needs Accessibility permission).
  Two delivery paths exist: external USB keyboards send `NSSystemDefined` subtype 8
  (key code in the high 16 bits of `data1`, `isKeyDown == (keyFlags & 0xFF00) >> 8 == 0x0A`),
  the **built-in** keyboard sends brightness as plain `keyDown` 144/145 — the tap handles both.
  The shortcut **recorder** (`ShortcutRecorder.mediaShortcut(from:)`) normalizes the same two
  paths, so recording a brightness key always yields a media binding rather than a stray Carbon
  key-code-144 keyboard shortcut, and Option+brightness still passes through to macOS.
- `Services/OSDController.swift` + `Services/NativeOSD.swift`: the on-screen bezel.
  Brightness/volume use the **private `OSDManager`** (OSD.framework) so they're pixel-identical
  to macOS's own bezel (the MonitorControl approach); contrast and color/warmth have no native
  bezel, so they use a custom tinted SwiftUI panel (also the fallback if the private API is absent).
  `NativeOSD` binds `OSDManager` dynamically (dlopen + IMP cast), no bridging header. The custom
  panel and the native bezel share the exact same screen spot, and the native bezel sits at window
  level ~2005, so a native brightness/volume bezel still fading would cover a contrast/warmth panel
  shown right after. The custom panel counters that by living **just below the shielding level**
  (above the native bezel, below the lock-screen shield), so a lingering native bezel is covered
  and simply fades out underneath. Do **not** dismiss the native bezel via
  `-[OSDManager fadeClassicImageOnDisplay:]`: on a bezel that's already mid-fade it re-brightens it
  to full first, which reads as a blink (verified empirically; it's a private, undocumented API).
  Full writeup + the glyph optical-sizing note: see `docs/DESIGN.md`.
- `Services/ShadeController.swift` + `Services/CoreDisplayInfo.swift`: software dimming for
  **AirPlay/virtual** displays. They ignore gamma, so `CoreDisplayInfo` detects them (private
  `CoreDisplay_DisplayCreateInfoDictionary`, `kCGDisplayIsAirPlay`/virtual) and `ShadeController`
  dims them with a black overlay window at `CGShieldingWindowLevel()` — the MonitorControl "shade".
- `Support/DragReorder.swift`: pure swap math for the popup's iOS-style drag-to-reorder (cards
  lift and siblings spring aside). The gesture lives on the card grip in `QuickControlsView` and
  reads the global coordinate space (not local — the grip rides the lifted card, which would feed back).
- `Views/Components.swift`: shared `MonitorSlider` (MonitorControl-style, no tick
  marks), `InfoButton` (jargon explainers), `WarningCard` (the one inline warning
  treatment — every in-window warning renders through it), and `GammaConflictBanner`
  (built on `WarningCard`).
- `Views/`: SwiftUI window, the `QuickControlsView` menu-bar popup (drag-to-reorder cards;
  the Warmth card mirrors the display cards), settings, and per-display controls. AirPlay/virtual
  displays get a stripped-down detail pane (overlay dimming only — no warmth/DDC/gamma/schedule,
  since those have no effect there).
- `Views/FluxCurveEditor.swift` + `Services/ColorSchedule.swift`: the schedule curve. A "now"
  marker (`Views/SchedulePreviewMarkers.swift`, shared with `HardwareScheduleChart`) scrub-previews
  how the screen will look at any time — by drag, or as an adjustable "Preview time" (arrow keys
  once focused with keyboard navigation, VoiceOver increment/decrement, a quarter-hour cyclic step
  from `Support/SchedulePreviewStep.swift`, Escape / "Reset preview" to end it) — warmth via
  `AppStore.previewScheduleColor` (`schedulePreviewMinute`, a gamma override that doesn't touch
  stored prefs), plus each DDC external display's **scheduled brightness/contrast** at that time,
  sent transiently to the monitor firmware via `previewHardwareDDC` with **no stored-pref writes**
  (the live schedule is suspended while previewing; `restoreScheduledHardwareAfterPreview` puts the
  now-targets back on exit). Dragging the marker, or dragging a warmth **curve dot's temperature**,
  adopts Automatic mode (`colorMode = .clock`) via `scheduleEditBinding` — editing a warmth value
  means you want the warmth schedule. The **shared timeline** controls — the wake/sunset/bedtime
  **times**, the Set-times/Follow-sunset source, and the fade — use plain bindings and deliberately
  do **not** change warmth's mode: the same times drive each monitor's scheduled brightness/contrast
  too, so adjusting Wake for a scheduled brightness must not flip warmth from Off/Fixed into
  Automatic. Time edits (curve dot drags and the steppers) go through `commitTimeEdit`, and the
  rows *read* the solar-adjusted ("effective") anchor via `displayedMinutes(for:)`, so in
  Follow-sunset mode the curve, dots, and steppers show the computed sunrise/sunset
  (`ColorSchedule.resolved`). The preview is always temporary: `clearSchedulePreview` restores the
  live values whenever the Schedule pane reloads, the settings window loses key focus, or Refresh
  is tapped — plus when warmth **leaves** clock mode. That last one is a *transition* test
  (`SchedulePreview.endsPreview`), not `colorMode != .clock`: hardware-chart scrubs run with
  warmth Off/Fixed, and a state test cancelled them on the next unrelated preference write.
- `Views/HardwareScheduleChart.swift`: the per-display brightness/contrast schedule chart (display
  pane ▸ Advanced), the smaller sibling of `FluxCurveEditor`. Its "now" line is draggable and
  scrub-previews through `AppStore.previewHardwareSchedule` (the same preview with
  `adoptClockMode: false` hard-coded) so scrubbing the hardware timeline never flips Warmth into
  Automatic. When a display's brightness or contrast schedule is on, the **popup** slider
  re-levels the *active phase* (via
  `AppStore.setScheduledPhaseBrightness`/`setScheduledPhaseContrast`, reading through
  `scheduledBrightnessPosition`/`scheduledContrastValue`) and stays on schedule — the exact
  analogue of the popup warmth slider re-warming the live phase. Gated by `isBrightnessScheduled`/
  `isContrastScheduled`. See "Scheduled brightness/contrast behave like warmth" in `docs/DESIGN.md`.
- `script/make_icon.swift`: regenerates `Assets/AppIcon.icns` from code.
- `Tests/`: pure behavior tests; avoid tests that write real gamma or DDC.

## Engineering Rules

- Route every gamma-affecting feature through `GammaPlan` and
  `GammaCompositor`. Never add a second gamma writer.
- `GammaTemperatureService` must avoid repeated identical writes. Repeated gamma
  writes can cause visible flicker.
- Keep gamma-conflict *detection* off the per-drag path. `reconcileColor` runs on every
  warmth/software-dim slider tick, so the LUT read-back + running-app scan that spot a foreign
  gamma app live in `AppStore.refreshGammaConflictState` (driven by the 60s timer and display
  refreshes), never in `reconcileColor`. A foreign gamma app is a persistent condition, so a
  periodic check is enough — and detection must run before `apply` re-asserts our table.
- Normalize preferences with `ControlRanges` before saving or using values.
- **No no-op `@Published` writes on drag paths.** `objectWillChange` fires on every set — equal
  or not — and re-renders every observer of the store. Route preference edits through
  `updateGlobalPreferences`/`updateDisplayPreferences` (they skip equal values), and coalesce
  chatty status text through `reportDDCStatus` instead of assigning `ddcMessage` per write.
  Redundant publishes at mouse-event rate were the original slider-lag bug.
- Keep hardware DDC separate from gamma in naming and state. The unified Brightness control
  is the one deliberate blend of the two, and it goes through `HybridBrightness` +
  `AppStore.setUnifiedBrightness` only — never mix DDC and gamma ad hoc in a view or feature.
- Do not make Homebrew tools required. Keep DDC writes bound to the display route identity.
  Tools such as `ddcctl` resolve numeric positions anew for each write, so a discovery check
  cannot bind a later write to the verified monitor.
- The menu bar popup is `QuickControlsView` with `.menuBarExtraStyle(.window)` and
  live sliders (MonitorControl-style). Continuous drags go through the 45 ms
  leading-edge throttle in `AppStore.scheduleDDC` (a trailing write settles on the
  final value), so the monitor tracks the drag without flooding the I2C bus. Don't
  regress it to a trailing-only debounce — that only updates the monitor on release.
- Keep DDC writes off the main thread; gamma writes stay routed through the single
  `GammaTemperatureService` writer.
- **Logging** goes through `Support/AppLog.swift` (categories `gamma`/`ddc`/`schedule`/`keyboard`
  on subsystem `app.monitorflux.MonitorFlux`, streamed by `build_and_run.sh --telemetry`). Level
  policy, to keep a bug report clean: `.notice` for *automatic*, low-frequency, screen-changing
  events (persisted → lands in a sysdiagnose); `.error` for write failures; `.debug` for
  drag-frequency or user-driven detail (per DDC/gamma write, schedule-slider edits) so a drag
  can't flood the log. Log automatic vs. user-driven at the trigger site — never at drag
  frequency on `.notice`. Mark display names `\(name, privacy: .public)`.
- Use `MonitorSlider` (not a stepped SwiftUI `Slider`) for the popup; a `step:` on a
  macOS `Slider` draws tick marks. Round in the setter instead.
- Gamma is a single-owner resource: surface the `GammaConflictBanner` so users disable
  Night Shift / other color apps. Explain gamma vs DDC with `InfoButton` (assume the
  reader doesn't know the jargon).
- The media-key tap (`KeyboardControlService`) needs Accessibility permission. Ad-hoc dev
  builds drop the grant after each rebuild because the code hash changes; run
  `./script/make_dev_cert.sh` once to create a stable "MonitorFlux Dev" cert (build_and_run.sh
  then signs with it, or with `SIGN_IDENTITY` if set) so the grant persists. Custom hotkeys
  (`HotKeyCenter`, Carbon) need no Accessibility — prefer them when testing a **live** build.
  Note they are **not** available under `--safe`: `refreshHotKeys` registers nothing in safe mode,
  so a shortcut has to be exercised on a live run (or the store method called directly).
- A `ShortcutRecorder` that's armed **claims the media-key tap** (`AppStore.beginRecordingShortcut`
  → `KeyboardControlService.onRecordShortcut`). The tap is a session tap at the head of the queue,
  so without this an already-bound combo is consumed by its current action and never reaches the
  recorder's `NSEvent` monitor — making an assigned media key impossible to reassign. While armed
  the key is swallowed, so testing a combination never moves brightness or volume.
- **Never drive the built-in panel's real backlight automatically.** macOS manages it
  (auto-brightness, Night Shift); the *schedule* and the *media keys* must leave it alone —
  forcing a level fights macOS and jumps brightness on launch. Only *user-initiated* actions
  touch it: the manual native-backlight slider, and custom hotkeys (which pass
  `allowBuiltIn: true` to `adjustBrightnessUnderCursor`, since a custom combo has no macOS
  fallback). Follow built-in brightness only ever *reads* the backlight — a mode that wrote it
  would loop through the ambient sensor and drift every display (tried and removed). External
  **contrast** always goes through DDC. Wired external displays without DDC can use gamma for
  manual and scheduled brightness. AirPlay and virtual displays use shade dimming outside the
  day/night schedule.
- Saved DDC brightness/contrast is re-applied to **external** displays on launch/reconnect
  (`restoreHardwareSettings`); never re-apply to the built-in.
- **AirPlay/virtual displays ignore gamma.** Detect them with `CoreDisplayInfo.isVirtual` and
  dim them through `ShadeController` (overlay), not gamma. `GammaPlan` excludes them, and their
  detail/popup UI hides the controls that don't work (warmth, DDC, gamma, schedule). The shade is
  plain dimming, independent of warmth's mode, and darker-only.
- **Mirror sets:** gamma/shade writes target `DisplayInfo.effectiveID` (the mirror master via
  `CGDisplayMirrorsDisplay`), and `GammaPlan` dedupes a mirror set to one write through the master
  — never write gamma to a mirrored child.
- **OSD:** brightness/volume go through the native `OSDManager` bezel; contrast/color use the
  custom panel (no native bezel exists for them). Don't expect the native path to draw a glyph for
  contrast — macOS has none. The custom panel copies the native bezel's placement exactly:
  200×200, horizontally centered, **bottom edge 140 pt above the screen's bottom edge** (measured
  from OSDUIHelper's window frame) — not a percentage of screen height, which drifts per display.
- New behavior should get focused tests unless it directly touches real display
  hardware. The arm64 DDC packet builder and `SolarCalculator` are pure and tested
  (`GammaPlanTests` covers virtual-exclusion + mirror dedup; `DragReorderTests` the reorder math).

## UX bar — design like a senior Apple designer

Hold every user-facing change to what an Apple HI designer would ship. Outcomes over machinery,
restraint over options, and never trap the user:

- **Clarity first.** One obvious thing per surface. Plain-language labels (Warmth, not "gamma");
  jargon lives only in ⓘ tooltips, and those stay to **2–3 sentences** — deeper detail goes in the
  README, not the UI.
- **Restraint.** Don't add chrome, a toggle, or a third line when a sensible default will do. The
  popup stays calm; the slider and the schedule curve are the heroes. Reuse existing components
  (card layout, `MonitorSlider`, slider/stepper rows) instead of inventing one-offs, and keep
  sibling controls visually consistent (e.g. the Warmth card matches the display cards).
- **Reversible & safe.** Anything temporary or hardware-touching (a live preview, a gamma
  override) must read as temporary, be trivially undoable, and never silently persist — e.g. the
  schedule preview resets when the settings window reloads. Never leave the screen in a surprising
  state.
- **Native feel.** Prefer real system affordances (the `OSDManager` bezel, an `NSWindow` shade)
  over hand-rolled look-alikes; honor light/dark and accessibility; animations are spring-based and
  quick (like the card reorder).
- **Show, don't tell.** A visible cue (the "now" line on the curve, the warm/cool tint) beats a
  paragraph. When you must explain, use the fewest words that work.

When a change is UI, hold it to this bar — and screenshot it before calling it done.

## Verifying UI changes (hard-won)

- **Never show verification UI on the main work display or steal focus.** Use
  `./script/build_and_run.sh --test` or `script/launch_test_app.swift`; both set
  `MONITORFLUX_TEST=1`, as do the verify/smoke launches. This implies safe mode and suppressed
  persistence, places settings/onboarding/popup-content/OSD fixtures on the non-primary built-in
  display **before showing them**, and disables activation. If the built-in is absent, primary,
  or mirrored, refuse the UI run; never fall back to another screen. Interactive `--safe` is not
  a UI-test launch. Keep the printed child PID and terminate only that fixture after capture.
  File dialogs, permission requests, and System Settings links are inert in this mode because
  macOS controls their placement. Do not work around this by activating another app or requesting
  permissions mid-run; coordinate those interactive checks separately.
- **A passing smoke test does NOT mean the UI renders.** `smoke_test.sh` only checks window
  *geometry* (on-screen, sane size) via `CGWindowList` — it has twice passed on a window that
  was blank or wrongly sized. Always screenshot the actual window and read it.
- **Screenshot pipeline (this machine is multi-display; plain `screencapture` misses/occludes
  the window):** UI-test windows are non-activating on the built-in; capture by window id:
  ```sh
  swift script/_shot_winid.swift              # list MonitorFlux windows: id x y w h layer title
  swift script/_shot_sck.swift <id> out.png   # ScreenCaptureKit capture by id (occlusion-proof)
  ```
  The popup is ≈312 wide; the main window is large/titled. Note: `_shot_sck` renders the OSD's
  `.hudWindow` vibrancy as flat gray (no blur) — judge the OSD with `_shot_crop.swift` over a real
  `screencapture` instead.
- **Launch hooks (env vars), set under `MONITORFLUX_TEST=1`:**
  - `MONITORFLUX_OPEN_MAIN=1|reopen` opens without activation. The legacy `activate` value is
    deliberately non-activating in UI-test mode; actual shortcut/⌘-Tab/activation proof needs a
    separately coordinated interactive run. `MONITORFLUX_SELECT=general|color|display|diagnostics`
    (or `display:<name substring>`, e.g. `display:AirPlay`, to target a specific display pane),
    `MONITORFLUX_ZOOM_STEP=N` (0…8, in-memory only) to render at a non-default zoom,
    `MONITORFLUX_EXPAND_ADVANCED=1` to open the display pane's Advanced disclosure on launch
  - `MONITORFLUX_LOCATION_DEMO=<query>` (in-memory only) puts the Schedule pane in Follow-sunset
    with that place pinned as if picked in the location search — `tokyo` trips the traveling hint
    on a Pacific-time Mac. `MONITORFLUX_LOCATION_QUERY=<prefix>` opens the Location row mid-search
    showing the suggestion list. Pair with `MONITORFLUX_SELECT=color MONITORFLUX_SCROLL_TO=schedule`
    to frame the rows for a snapshot.
  - `MONITORFLUX_SCROLL_TO=shortcuts` frames the Keyboard pane's recorder rows (pair with
    `MONITORFLUX_SHORTCUT_WARNING_DEMO=internal|external` for conflict cards).
  - `MONITORFLUX_OPEN_POPUP=1` opens the real popup **content** in a non-activating test panel on
    the built-in display ~1s after launch. This verifies layout, not the system menu-bar anchor
    or activation behavior. Pair with `MONITORFLUX_FAKE_DISPLAYS=N` for mock
    cards (even index = DDC, odd = non-DDC, index 2 = AirPlay/virtual) to exercise multi-display
    layouts. Close the fixture using its exact child PID when done.
  - `MONITORFLUX_SHOW_OSD=brightness|color` (+ `MONITORFLUX_OSD_HOLD=1` holds it and forces the
    custom panel, since the native bezel can't be held or captured by id),
    `MONITORFLUX_SHOW_ONBOARDING=1` (+ `MONITORFLUX_ONBOARDING_PAGE=0|1` to open on a specific card).
  - `MONITORFLUX_DOCK_OFF_AFTER=<seconds>` / `MONITORFLUX_DOCK_ON_AFTER=<seconds>` flip Show in
    Dock through the real toggle path after a delay, for recording the `.regular`↔`.accessory`
    policy changes. Test mode suppresses the activation bounce; actual ⌘-Tab behavior needs a
    coordinated interactive run. Both are in-memory only (persistence is suppressed).
  - `MONITORFLUX_DISMISS_HINT_AFTER=<seconds>` dismisses the popup's "no external monitors" hint
    through its real animated ✕ path after a delay, for recording the collapse. In-memory only
    (persistence suppressed) so it never permanently hides the user's hint.
- To drive a SwiftUI button in a test, use accessibility **`AXPress`** (find it by its `help`
  string — SwiftUI buttons often expose no AX title), not synthetic coordinate clicks (they
  miss). Actual shortcut recording needs a coordinated interactive run, not test-window activation.
- **Don't spam GUI launches.** Each `open` pops the window onto the user's screen and (for the
  interactive path) steals focus. Batch verification into one background UI-test launch and
  reuse that instance. Never use activating launch hooks to work around a capture failure.

## Before Handing Off

Run:

```sh
swift test
./script/build_and_run.sh --verify
```

If you cannot run either command, say exactly why in the handoff.
