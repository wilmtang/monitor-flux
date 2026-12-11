// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import Combine
import CoreGraphics
import CoreLocation
import Foundation
import SwiftUI

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var preferences: AppPreferences {
        didSet {
            // Self-heal an un-normalized assignment. This inner set does NOT re-enter didSet
            // (Swift suppresses re-entry into a property's own observer), so we deliberately
            // fall through and run the change-handling body below against the normalized value
            // — the old early `return` here silently skipped the save + gamma reconcile whenever
            // a caller happened to assign a raw value. `private(set)` keeps that path internal.
            let normalized = preferences.normalized()
            if normalized != preferences {
                preferences = normalized
            }
            // Coalesce disk writes and skip the gamma recompute unless a color-affecting
            // field actually changed. A continuous brightness/contrast/volume drag fires
            // this dozens of times a second; doing a synchronous save + full gamma pass on
            // every tick is what made the controls feel laggy next to MonitorControl.
            schedulePreferencesSave()
            // Remember the mode to come back to when warmth is switched off and on again, so a
            // Fixed user isn't silently converted to Automatic by the General toggle.
            if preferences.colorMode != .off {
                lastNonOffColorMode = preferences.colorMode
            }
            // *Leaving* the clock schedule (to Fixed/Off) ends any scrub preview — there's no live
            // warmth schedule left to preview. The transition-not-state rule is the pure, tested
            // `SchedulePreview.endsPreview`; see there for why a bare `colorMode != .clock` was wrong.
            let endPreview = schedulePreviewMinute != nil
                && SchedulePreview.endsPreview(
                    previousMode: oldValue.colorMode,
                    newMode: preferences.colorMode
                )
            if endPreview {
                schedulePreviewMinute = nil
            }
            let endedHardwarePreview = endPreview ? hardwarePreviewJournal.end() : [:]
            if oldValue.colorSignature != preferences.colorSignature, !colorOutputDeferred {
                reconcileColor()
                // The per-display software-brightness value (gammaBrightness) is part of the
                // color signature, so an AirPlay slider drag lands here — push it to the shade.
                reconcileShades()
            }
            // The shared day/night timeline (times, source, fade, solar inputs) also drives each
            // display's scheduled brightness/contrast, so a timeline edit in the Schedule pane must
            // re-apply them now — not up to a minute later at the next timer tick. Per-display
            // target edits already re-apply through `reapplySchedule`; this covers the shared times.
            if oldValue.timelineSignature != preferences.timelineSignature {
                if schedulePreviewMinute != nil {
                    rebaseHardwarePreviewAndReapply()
                } else {
                    applyScheduledHardware(
                        automatic: false,
                        timelineRevisionPolicy: .synchronizeWhenTargetUnchanged
                    )
                }
            }
            if endPreview {
                // Restore the now scheduled brightness/contrast the preview overrode, deferred so
                // the restore's hardware writes don't re-enter this didSet.
                let resetGeneration = colorResetGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.restoreHardwarePreview(
                        endedHardwarePreview, restoreSoftwareBrightness: self.colorResetGeneration == resetGeneration
                    )
                }
            }
        }
    }
    @Published private(set) var currentTemperature: Int?
    /// While non-nil, the schedule curve is being scrubbed to preview the warmth at this
    /// minute-of-day, and gamma shows that instead of the live color. Cleared when the settings
    /// window reloads (`clearSchedulePreview`), so a preview never silently persists.
    @Published private(set) var schedulePreviewMinute: Int?
    @Published private(set) var colorMessage = "Off"
    @Published private(set) var ddcMessage = "DDC idle"
    @Published private(set) var ddcWriteFailures: [DDCWriteKey: DDCWriteFailure] = [:]
    /// Unresolved unreadable-settings incidents, oldest first. Each keeps its exact bytes until
    /// the user resolves *that* incident; the newest is the one shown (and exported/resolved).
    @Published private(set) var corruptPreferencesRecoveries: [PreferencesStore.CorruptRecovery] = []
    var corruptPreferencesRecovery: PreferencesStore.CorruptRecovery? { corruptPreferencesRecoveries.last }
    @Published private(set) var loginItemMessage = LoginItemService.statusLabel()
    /// True for a dev build that LaunchServices doesn't know as installed, so the login item
    /// can't register — drives the explanatory caption in General.
    var loginItemNeedsInstall: Bool { LoginItemService.needsInstall() }
    @Published private(set) var locationStatus = "Not requested"
    /// Non-nil when the Mac's clock zone and the Follow-sunset place disagree (traveling with
    /// a searched city pinned). Drives the dismissible hint in the Schedule pane — never an
    /// automatic location change. See `LocationStaleness`.
    @Published private(set) var locationMismatch: LocationStaleness.Mismatch?
    @Published private(set) var keyboardStatus = "Off"
    /// Whether the app currently has Accessibility permission (needed only for the media-key
    /// tap). Tracked live so Settings can warn when it's missing and clear the warning once
    /// the user grants it. Re-checked when the app reactivates (e.g. after System Settings).
    @Published private(set) var accessibilityTrusted = false
    /// Cached real backlight level (0...1) per display that supports DisplayServices.
    @Published private(set) var nativeBrightness: [CGDirectDisplayID: Double] = [:]
    private var nativeBrightnessOwners: [CGDirectDisplayID: String] = [:]
    @Published private(set) var nativeBrightnessFailures: [CGDirectDisplayID: String] = [:]
    /// Displays that expose an audio output (monitor speakers). Drives whether the DDC
    /// volume slider is shown — a speakerless monitor gets no volume control.
    @Published private(set) var displaysWithAudio: Set<CGDirectDisplayID> = []
    /// Real per-external-display DDC support, probed non-destructively on connect (whether an
    /// IOAVService resolves). Drives canUseDDC so the software-dimming default and popup fallback
    /// reflect actual capability instead of assuming every external speaks DDC.
    @Published private(set) var ddcCapableByID: [CGDirectDisplayID: Bool] = [:]
    /// Custom-shortcut actions whose combo another app already owns, so they couldn't be
    /// registered. Surfaced as a warning next to the recorder.
    @Published private(set) var hotkeyConflicts: Set<HotKeyAction> = []
    @Published private(set) var hotkeyConflictNotices: [HotKeyAction: HotkeyConflictPresentation.Notice] = [:]
    /// True when any action has a `.media(...)` binding but `keyboardControlEnabled` is off.
    var hasInactiveMediaBindings: Bool {
        !preferences.keyboardControlEnabled
            && preferences.hotkeys.values.contains(where: { $0.asMedia != nil })
    }
    /// True when another app is also editing gamma (detected by reading the LUT back).
    @Published private(set) var gammaConflictDetected = false
    /// Known gamma apps running when the conflict was seen — the likely cause, named in the
    /// banner. Empty when none of the known apps is running (e.g. Night Shift, or an unknown app).
    @Published private(set) var gammaConflictApps: [String] = []
    /// The user closed the conflict banner; it reappears only when a fresh conflict is seen.
    @Published private(set) var gammaConflictBannerDismissed = false
    /// A settings pane requested from the menu-bar popup (e.g. tapping a display card). ContentView
    /// observes this, applies it to the sidebar selection, then clears it.
    @Published var requestedSelection: AppSelection?
    /// Whether the menu-bar popup is on screen, tracked by `QuickControlsView`'s appear/disappear.
    /// Read by the ⌘, Settings menu command so it only toggles the status item to dismiss the
    /// popup when the popup is actually open (a blind toggle would open it). Not `@Published` —
    /// nothing renders from it.
    var quickControlsPopupVisible = false

    /// Set by `MONITORFLUX_SAFE_MODE=1`. Skips every gamma/DDC/backlight hardware write so
    /// tests don't fight f.lux/MonitorControl or flicker the screen — the UI still updates.
    let safeMode: Bool

    /// True for an explicit isolated verifier launch or a capture hook that mutates test-only
    /// state. Every preferences save is skipped; `WindowCoordinator` applies the same contract to
    /// AppKit frame autosave, which otherwise writes around this store.
    let persistenceSuppressed: Bool
    private let shortcutWarningDemo: String?
    /// Safe-mode-only `MONITORFLUX_GAMMA_CONFLICT_DEMO` fixture: the known app names to report
    /// (empty = unknown writer). Never set outside safe mode, so it can't mask real detection.
    private var gammaConflictDemo: [String]?

    let locationService = LocationService()
    let keyboardService = KeyboardControlService()
    private let displayService = DisplayService()
    private let ddcBackend = HardwareDDCBackend()
    private let nativeBrightnessBackend: any NativeBrightnessControlling
    private let loginItemWriter: (Bool) throws -> Void
    private let audioCapabilityService = AudioCapabilityService()
    private let osd = OSDController()
    private let hotKeyCenter = HotKeyCenter()
    private let shortcutRecordingSession = ShortcutRecordingSession()
    private let gammaService: GammaTemperatureService
    private let gammaRecovery = GammaRecoveryScheduler()
    /// Bounded retry episode for failed restores, independent of `gammaRecovery` (which observes
    /// late topology resets and only runs while output is desired). Armed once per new failure,
    /// topology settle, or explicit retry — never restarted by its own ticks.
    private let gammaRestoreRetry: GammaRecoveryScheduler
    private var armedRestoreOwners: Set<GammaOwnership> = []
    /// Test seam, see `init(allowsSafeModeGammaIO:)`. Safe mode still blocks every other writer.
    private let safeModeAllowsGammaIO: Bool
    /// Software dimming for AirPlay/virtual displays, which ignore gamma (see `ShadeController`).
    private let shadeController = ShadeController()
    /// Builds and re-anchors the settings and onboarding windows (see `WindowCoordinator`).
    private let windows = WindowCoordinator()
    private var timer: Timer?
    /// One-shot warmth timer: two-second updates during a fade, next phase on plateaus.
    /// Separate from the minute timer so DDC and conflict detection keep their cadence.
    private var scheduledColorTimer: Timer?
    private var scheduledColorGeneration = 0
    /// Throttles live DDC slider drags per control (leading edge + trailing settle), so the
    /// monitor tracks a drag without flooding the I2C bus. See `DDCWriteScheduler`.
    private let ddcWriteScheduler: DDCWriteScheduler
    /// Last brightness/contrast targets the schedule wrote per display. We only re-apply when
    /// the scheduled target changes, so a manual adjustment between phase transitions sticks
    /// (f.lux-style) instead of being snapped back on the next tick. See `ScheduledHardware`.
    private var scheduledHardwareState = ScheduledHardware.State()
    private var hardwarePreviewJournal = HardwarePreviewJournal()
    private var colorResetGeneration = 0
    /// Caches the one-time off-main parse of the offline place index; see `loadedPlaceIndex()`.
    private var placeIndexTask: Task<PlaceIndex, Never>?
    private let placeIndexLoader: @Sendable () -> PlaceIndex
    private var pendingPreferencesSave: DispatchWorkItem?
    private var pendingDDCMessage: DispatchWorkItem?
    private var ddcWriteJournal = DDCWriteJournal()
    private struct DDCRequest: Sendable {
        var kind: DDCControlKind
        var value: Int
        var display: DisplayInfo
        var displayIndex: Int
    }
    private struct DDCPreviewRestore {
        var request: DDCRequest
        let entry: DDCPreviewEntry
    }
    /// The worker can enter after quit has captured its candidates. Check this only after
    /// the worker has drained so queued previews that never entered cannot cause a write.
    private final class DDCPreviewEntry: @unchecked Sendable {
        private let lock = NSLock()
        private var didEnter = false

        func markEntered() { lock.withLock { didEnter = true } }
        var entered: Bool { lock.withLock { didEnter } }
    }
    /// Previewed controls still owed a live write, including when focus loss has already
    /// cleared the visible preview and queued a restoration behind another command.
    private var previewDDCRestores: [DDCWriteKey: DDCPreviewRestore] = [:]
    private let fakeDDCWrite: (@Sendable (DDCControlKind, Int, DisplayInfo) throws -> Void)?
    private var previewQuitCompletion: (@MainActor @Sendable () -> Void)?
    private var previewQuitDeadline: Timer?
    private var displayRefreshGeneration = 0
    private var topologyGeneration = 0
    private var topologyRefreshRevision = 0
    private(set) var topologyIsSettling = false
    /// Native backlight has no persisted desired value. If the user moves it during the display
    /// barrier, retain the intent by stable key and replay it only if that owner survives settle.
    private var pendingNativeBrightness: [String: Double] = [:]
    /// Owns the one in-flight offline place-zone resolution; a newer place, fix, or import
    /// supersedes an older lookup even if it finishes last.
    private var locationZoneResolutionGeneration = 0
    /// While a screen wake is settling, display callbacks extend the wake quiet period instead
    /// of replacing it with the shorter hotplug debounce.
    private var wakeRefreshPending = false
    /// True from `scheduleDisplayRefresh` until its debounced pass runs (or termination cancels
    /// it). While set, an explicit `refreshDisplays()` joins the pending pass and its deadline.
    private var scheduledRefreshPending = false
    private enum DisplaySleepSource: Sendable { case system, screens }
    private var displaySleepSources: Set<DisplaySleepSource> = []
    /// The quiet-period wait in `scheduleDisplayRefresh`; injectable so tests control deadlines.
    private let displayRefreshSleep: @MainActor (Duration) async throws -> Void
    /// While set, preference changes skip their immediate gamma/shade reconcile; the owner of
    /// the deferral commits one final reconcile afterwards (see `finishTopologyRefresh`).
    private var colorOutputDeferred = false
    /// Set by `prepareForTermination`; no later refresh request may reopen the barrier.
    private var preparedForTermination = false
    /// Per-display brightness offsets for "Follow built-in brightness" (follower's unified
    /// position minus the built-in's backlight level). Runtime-only and self-healing: a
    /// follower without an entry is adopted at its current level on the next follow pass,
    /// so offsets never persist a stale relationship across relaunch or reconnect.
    private var builtInFollowOffsets: [CGDirectDisplayID: Double] = [:]
    /// Polls the built-in backlight (~2 s) while Follow built-in brightness is on, catching
    /// the changes macOS makes itself — ambient light, the bare brightness keys.
    private var followTimer: Timer?
    /// Consecutive dirty LUT reads seen by `refreshGammaConflictState`. A conflict is declared
    /// only at 2+, so a one-shot difference (wake-from-sleep, an ICC profile change) doesn't
    /// flash the banner: the dirty read invalidates the gamma apply-cache, the following
    /// reconcile re-writes our table, and the next check is clean — resetting the streak. A
    /// persistent foreign writer re-dirties between writes and still trips it across checks.
    private var gammaConflictStreak = 0
    /// The warmth mode to restore when General's "Enable warmth" is switched back on — so
    /// Fixed → off → on returns to Fixed instead of silently becoming Automatic. Session-only
    /// on purpose: `colorMode` stays the single persisted source of truth for warmth.
    private var lastNonOffColorMode: ColorMode = .clock
    private var cancellables = Set<AnyCancellable>()

    /// Observers for an in-flight Dock-transition smoothing pass — the `.regular`→`.accessory`
    /// drop (see `refreshActivationPolicyKeepingWindowFront`) or the ⌘-Tab promotion bounce
    /// (see `promoteInAppSwitcher`); non-empty means a pass is active.
    private var dockTransitionSmoothing = Set<AnyCancellable>()

    /// - Parameters:
    ///   - gammaService: test seam for the single gamma writer. Production passes nil and gets
    ///     the system LUT I/O.
    ///   - allowsSafeModeGammaIO: lets `reconcileColor` drive the injected `gammaService` even in
    ///     safe mode. Only for tests whose injected service uses **fake** `GammaTableIO`: passing
    ///     a service built with the default `.system` I/O here would write real gamma in safe mode.
    ///     Ignored when `gammaService` is nil, so production can never opt in.
    ///   - displayRefreshSleep: test seam for the 400 ms / 1.5 s topology quiet period.
    ///   - placeIndexLoader: test seam for the offline place index (default: the bundled TSV).
    init(
        nativeBrightnessBackend: any NativeBrightnessControlling = NativeBrightnessBackend(),
        ddcWriteScheduler: DDCWriteScheduler? = nil,
        gammaService: GammaTemperatureService? = nil,
        gammaRestoreRetry: GammaRecoveryScheduler? = nil,
        allowsSafeModeGammaIO: Bool = false,
        displayRefreshSleep: (@MainActor (Duration) async throws -> Void)? = nil,
        placeIndexLoader: (@Sendable () -> PlaceIndex)? = nil,
        fakeDDCWrite: (@Sendable (DDCControlKind, Int, DisplayInfo) throws -> Void)? = nil,
        loginItemWriter: @escaping (Bool) throws -> Void = LoginItemService.setEnabled
    ) {
        self.placeIndexLoader = placeIndexLoader ?? { PlaceIndex.loadBundled() ?? PlaceIndex() }
        self.displayRefreshSleep = displayRefreshSleep ?? { try await Task.sleep(for: $0) }
        self.nativeBrightnessBackend = nativeBrightnessBackend
        self.ddcWriteScheduler = ddcWriteScheduler ?? DDCWriteScheduler()
        self.fakeDDCWrite = fakeDDCWrite
        self.loginItemWriter = loginItemWriter
        self.gammaService = gammaService ?? GammaTemperatureService()
        safeModeAllowsGammaIO = allowsSafeModeGammaIO && gammaService != nil
        self.gammaRestoreRetry = gammaRestoreRetry ?? GammaRecoveryScheduler()
        let environment = ProcessInfo.processInfo.environment
        safeMode = LaunchEnvironment.usesSafeMode(environment)
        persistenceSuppressed = LaunchEnvironment.suppressesPersistence(environment)
        shortcutWarningDemo = environment["MONITORFLUX_SHORTCUT_WARNING_DEMO"]
        let preferencesLoad = PreferencesStore.load(persistRecovery: !persistenceSuppressed)
        preferences = preferencesLoad.preferences.normalized()
        corruptPreferencesRecoveries = preferencesLoad.corruptRecoveries
        // `1` seeds one in-memory incident; `2` seeds two, to show the multi-copy sentence.
        if let demo = environment["MONITORFLUX_CORRUPT_PREFERENCES_DEMO"], let count = Int(demo), count > 0 {
            corruptPreferencesRecoveries = (1...min(count, 2)).map { index in
                PreferencesStore.CorruptRecovery(
                    identifier: "safe-mode-demo-\(index)",
                    data: Data("{ invalid safe-mode fixture \(index)".utf8)
                )
            }
        }
        if safeMode, let demo = environment["MONITORFLUX_GAMMA_CONFLICT_DEMO"] {
            gammaConflictDemo = demo == "app" ? ["f.lux"] : []
            gammaConflictDetected = true
            gammaConflictApps = gammaConflictDemo ?? []
        }
        if environment["MONITORFLUX_LOCATION_RECOVERY_DEMO"] == "1" {
            preferences.scheduleSource = .solar
            preferences.recoveredInvalidLocation = true
            preferences.locationFollowsDevice = false
        }
        switch shortcutWarningDemo {
        case "unsafe":
            preferences.unsafeShortcutRecoveryActions = [HotKeyAction.brightnessUp.rawValue]
        case "internal":
            let duplicate = GlobalShortcut(keyCode: 11, carbonModifiers: 256)
            preferences.hotkeys[HotKeyAction.brightnessUp.rawValue] = .keyboard(duplicate)
            preferences.hotkeys[HotKeyAction.contrastUp.rawValue] = .keyboard(duplicate)
        default:
            break
        }
        // Seed the restore-on-re-enable mode explicitly: property observers don't run during
        // initialization, so the `preferences` didSet that normally maintains this hasn't fired.
        lastNonOffColorMode = preferences.colorMode == .off ? .clock : preferences.colorMode
        // Test hook: `MONITORFLUX_ZOOM_STEP=N` opens the window at a given zoom step
        // (0…8) without persisting it, so a screenshot run can verify zoom rendering
        // at a non-default scale. In-memory only; the saved preference is untouched.
        if let raw = ProcessInfo.processInfo.environment["MONITORFLUX_ZOOM_STEP"],
           let step = Int(raw) {
            preferences.fontSizeStep = step.clamped(to: AppPreferences.fontSizeStepRange)
        }
        // Test hook: `MONITORFLUX_LOCATION_DEMO=<search query>` renders the Schedule pane in
        // Follow-sunset with that place pinned, as if picked in the location search — e.g.
        // "tokyo" exercises the traveling hint on a Pacific-time machine. In-memory only
        // (persistence is suppressed above), screenshot verification only.
        if let demo = environment["MONITORFLUX_LOCATION_DEMO"], !demo.isEmpty {
            preferences.scheduleSource = .solar
            Task { [weak self] in
                guard let self, let place = await self.loadedPlaceIndex().search(demo).first else {
                    return
                }
                self.applyPlace(place)
            }
        }
        refreshDisplays()
        if let demo = environment["MONITORFLUX_NATIVE_BRIGHTNESS_FAILURE_DEMO"],
           let builtIn = displays.first(where: { $0.isBuiltIn }) {
            setNativeBrightnessFailure(
                demo == "read"
                    ? "The backlight rejected the change. The current hardware level was restored."
                    : "The backlight rejected the change and could not be read. The last accepted level is still shown.",
                displayID: builtIn.id
            )
        }
        if let control = environment["MONITORFLUX_DDC_FAILURE_DEMO"],
           let external = displays.first(where: { !$0.isBuiltIn && !$0.isVirtual }),
           let connection = currentDDCConnection(for: external) {
            let key = DDCWriteKey(connection: connection, control: control)
            _ = ddcWriteJournal.complete(
                key: key,
                desiredValue: 65,
                completion: .failed("The display did not accept the command.")
            )
            ddcWriteFailures = ddcWriteJournal.failures
        }
        if environment["MONITORFLUX_HARDWARE_PREVIEW_DEMO"] == "1" {
            // The display pane deliberately clears any stale preview in `onAppear`. Seed this
            // screenshot fixture after that lifecycle reset so it exercises the visible active
            // state rather than being immediately (and correctly) canceled.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard let self,
                      let external = self.displays.first(where: { !$0.isBuiltIn && !$0.isVirtual })
                else { return }
                self.updateDisplayPreferences(for: external) { displayPreferences in
                    displayPreferences.scheduleBrightness = true
                    displayPreferences.scheduleContrast = true
                }
                self.previewScheduleColor(atMinute: 22 * 60, adoptClockMode: false)
            }
        }
        startTimer()
        reconcileFollowTimer()

        locationStatus = locationService.statusMessage
        locationService.$statusMessage
            .receive(on: RunLoop.main)
            .sink { [weak self] message in
                self?.locationStatus = message
            }
            .store(in: &cancellables)
        locationService.onLocation = { [weak self] coordinate in
            self?.applyLocation(coordinate)
        }

        accessibilityTrusted = keyboardService.hasAccessibilityPermission
        if safeMode {
            keyboardStatus = "Off (safe mode)"
        } else if preferences.keyboardControlEnabled {
            keyboardStatus = keyboardService.start() ? "Active" : "Needs Accessibility permission"
        }

        // Re-check Accessibility when the app comes forward, so granting it in System Settings
        // and switching back clears the warning (and starts the tap) without a relaunch.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.refreshAccessibilityStatus()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                self?.cancelShortcutRecording()
            }
            .store(in: &cancellables)

        // Sleep blocks live output until the settled wake reconcile. During deferred quit,
        // either notification revokes terminal DDC routes, including while AppKit is modal.
        let sleepNotifications: [(name: Notification.Name, source: DisplaySleepSource, sleeping: Bool)] = [
            (NSWorkspace.willSleepNotification, .system, true),
            (NSWorkspace.screensDidSleepNotification, .screens, true),
            (NSWorkspace.didWakeNotification, .system, false),
            (NSWorkspace.screensDidWakeNotification, .screens, false),
        ]
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        Publishers.MergeMany(sleepNotifications.map { event in
            workspaceNotifications.publisher(for: event.name).map { _ in event }
        })
        .sink { @Sendable [weak self] event in
            RunLoop.main.perform(inModes: [.common, .modalPanel]) { [weak self] in
                MainActor.assumeIsolated {
                    if event.sleeping {
                        self?.displaysWillSleep(event.source)
                    } else {
                        self?.displaysDidWake(event.source)
                    }
                }
            }
        }
        .store(in: &cancellables)

        // Traveling: a system timezone change invalidates the local-clock schedule math (and
        // often the stored location). See `handleSystemTimeZoneChange`.
        NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleSystemTimeZoneChange()
            }
            .store(in: &cancellables)

        // A big clock jump (NTP correction, manual date change) moves "now" inside the
        // schedule; recompute immediately instead of waiting out the current minute tick.
        NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.reconcileColor()
                self.applyScheduledHardware()
            }
            .store(in: &cancellables)

        // Catch "launched after landing": the zone-change notification only helps a running
        // instance, so evaluate the traveling hint once per launch too.
        refreshLocationMismatch()
        resolveStoredLocation(naming: false)

        // End any schedule-curve preview when the settings window loses key focus — switching
        // apps, clicking another window, or closing it — so a temporary preview never strands the
        // user on a previewed color.
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
            .sink { [weak self] notification in
                guard let self, (notification.object as? NSWindow) === self.windows.mainWindow else {
                    return
                }
                self.clearSchedulePreview()
                self.cancelShortcutRecording()
            }
            .store(in: &cancellables)

        // Coming back to the settings window re-reads the backlight, so the built-in display's
        // Brightness slider reflects any keyboard changes macOS handled while we weren't looking.
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .sink { [weak self] notification in
                guard let self, (notification.object as? NSWindow) === self.windows.mainWindow else {
                    return
                }
                self.refreshNativeBrightness()
            }
            .store(in: &cancellables)

        // Closing the settings window drops the Dock icon back off when "Show in Dock" is on
        // (the icon follows the window). Deferred to the next runloop turn so the window is
        // actually gone — `isVisible` is still true inside willClose.
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .sink { [weak self] notification in
                guard let self, (notification.object as? NSWindow) === self.windows.mainWindow else {
                    return
                }
                self.cancelShortcutRecording()
                DispatchQueue.main.async { self.refreshActivationPolicy() }
            }
            .store(in: &cancellables)

        // Custom global shortcuts use Carbon hot keys, which (unlike the media-key tap) need
        // no Accessibility permission, so they're registered independently of that toggle.
        hotKeyCenter.onAction = { [weak self] action in
            self?.performHotKeyAction(action)
        }
        // Media-key bindings use media-key semantics: bare brightness keys leave the built-in
        // panel to macOS unless the binding is for the built-in-display shortcut group.
        keyboardService.onAction = { [weak self] action in
            self?.performMediaKeyAction(action) ?? false
        }
        refreshHotKeys()

        CGDisplayRegisterReconfigurationCallback(
            displayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    deinit {
        CGDisplayRemoveReconfigurationCallback(
            displayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    private func displaysWillSleep(_ source: DisplaySleepSource) {
        guard !preparedForTermination else {
            finishPreviewQuit()
            return
        }
        displaySleepSources.insert(source)
        cancelScheduledDisplayRefresh()
        beginTopologySettlement()
    }

    private func displaysDidWake(_ source: DisplaySleepSource) {
        guard !preparedForTermination else {
            finishPreviewQuit()
            return
        }
        displaySleepSources.remove(source)
        guard displaySleepSources.isEmpty else { return }
        if source == .system {
            AppLog.schedule.notice("Woke from sleep; settling color and schedule")
            refreshNativeBrightness()
        }
        scheduleDisplayRefresh(afterWake: true)
    }

    private func cancelScheduledDisplayRefresh() {
        displayRefreshGeneration += 1
        scheduledRefreshPending = false
        wakeRefreshPending = false
    }

    /// macOS fires several reconfiguration callbacks for one hotplug or wake (begin/end, plus
    /// one per display). Debounce so the display list rebuilds once after the layout settles.
    /// A callback during wake must extend, never shorten, the longer wake quiet period.
    func scheduleDisplayRefresh(afterWake: Bool = false) {
        guard !preparedForTermination else {
            finishPreviewQuit()
            return
        }
        beginTopologySettlement()
        guard displaySleepSources.isEmpty else { return }
        if afterWake {
            wakeRefreshPending = true
            if !gammaConflictDetected {
                gammaConflictStreak = 0
            }
        }
        displayRefreshGeneration += 1
        scheduledRefreshPending = true
        let generation = displayRefreshGeneration
        let delay = wakeRefreshPending ? Duration.milliseconds(1_500) : .milliseconds(400)
        let sleep = displayRefreshSleep
        Task { @MainActor in
            try? await sleep(delay)
            guard self.displayRefreshGeneration == generation else {
                return
            }
            self.wakeRefreshPending = false
            self.scheduledRefreshPending = false
            self.runSettledInventoryPass()
        }
    }

    /// Sunrise/sunset for the stored coordinates today, or nil if it can't be computed
    /// (unparseable coordinates, or polar day/night). The solar day comes from the same
    /// `LocationZone` the traveling hint uses.
    var solarTimes: SolarCalculator.Times? {
        guard let latitude = Double(preferences.latitude),
              let longitude = Double(preferences.longitude)
        else {
            return nil
        }
        return SolarCalculator.times(
            latitude: latitude,
            longitude: longitude,
            date: Date(),
            locationTimeZone: LocationZone.placeZone(for: preferences) ?? .current,
            outputTimeZone: .current
        )
    }

    func requestLocation() {
        // The button's meaning is "follow this Mac again": a fix may now overwrite a searched
        // city, and the traveling hint re-arms for whatever the new situation is.
        updateGlobalPreferences { preferences in
            preferences.locationFollowsDevice = true
            preferences.dismissedLocationMismatchKey = ""
        }
        locationService.request()
    }

    /// Ask for location the first time the user picks the solar schedule. The shipped default
    /// coordinates are Seattle, so without this, "Follow sunset" silently uses the wrong city's
    /// sunset until the user notices. Only fires when permission was never asked — a denied
    /// choice is respected (the Location rows explain how to fix it).
    func requestLocationIfNeverAsked() {
        guard locationService.authorizationStatus == .notDetermined else {
            return
        }
        locationService.request()
    }

    /// A location fix refreshes the coordinates (keeping the solar schedule accurate when the
    /// machine moves) but never touches the schedule source: Core Location re-delivers a fix
    /// on *every* launch once authorized, and letting that flip `scheduleSource` back to
    /// `.solar` made "Set times" impossible to keep across a relaunch. Skipped entirely while
    /// a searched place holds the location (`locationFollowsDevice == false`) — the same
    /// every-launch re-delivery would silently clobber the manual choice.
    func applyLocation(_ coordinate: CLLocationCoordinate2D) {
        guard preferences.locationFollowsDevice else {
            return
        }
        let latitude = String(format: "%.4f", coordinate.latitude)
        let longitude = String(format: "%.4f", coordinate.longitude)
        guard latitude != preferences.latitude || longitude != preferences.longitude else {
            // Same place as stored: keep its name, but the hint may still need re-checking
            // (the system zone can have changed since the last evaluation).
            if preferences.recoveredInvalidLocation {
                updateGlobalPreferences { $0.recoveredInvalidLocation = false }
            }
            refreshLocationMismatch()
            return
        }
        updateGlobalPreferences { preferences in
            preferences.latitude = latitude
            preferences.longitude = longitude
            preferences.locationName = "" // the row shows coordinates until the naming below lands
            preferences.locationTimeZoneID = ""
            preferences.recoveredInvalidLocation = false
        }
        refreshLocationMismatch()
        resolveStoredLocation(naming: true)
    }

    /// Commit a picked search result: coordinates and display name in one publish. A manual
    /// pick pins the location — Core Location fixes stop overwriting it until the user taps
    /// "Use my location" again.
    func applyPlace(_ place: Place) {
        // The picked place's own zone wins over any nearest-city lookup still in flight.
        locationZoneResolutionGeneration += 1
        updateGlobalPreferences { preferences in
            preferences.latitude = String(format: "%.4f", place.latitude)
            preferences.longitude = String(format: "%.4f", place.longitude)
            preferences.locationName = place.displayName
            preferences.locationTimeZoneID = LocationZone.validatedID(place.timeZoneID)
            preferences.locationFollowsDevice = false
            preferences.dismissedLocationMismatchKey = ""
            preferences.recoveredInvalidLocation = false
        }
        // The place itself stays out of the log (it's the user's location); the event is
        // enough to explain a schedule change in a bug report.
        AppLog.schedule.notice("Location set from place search")
        refreshLocationMismatch()
    }

    /// The offline city/ZIP index, parsed off-main once on first use (~2 MB TSV) and cached
    /// for the session. Falls back to an empty index (search shows only "no matches", the
    /// app otherwise works) if the resource bundle is missing.
    func loadedPlaceIndex() async -> PlaceIndex {
        if let placeIndexTask {
            return await placeIndexTask.value
        }
        let loader = placeIndexLoader
        let task = Task.detached(priority: .utility) { () -> PlaceIndex in
            loader()
        }
        placeIndexTask = task
        let index = await task.value
        if index.isEmpty {
            AppLog.schedule.error("Place index resource missing; location search degraded to coordinates")
        }
        return index
    }

    /// The one offline place-zone resolution (no geocoding service). `naming: true` labels a
    /// fresh Core Location fix with the nearest indexed city and takes its zone; `naming: false`
    /// fills only a missing zone (legacy preferences, or an unrecognized id cleared by
    /// normalization on load/import) and leaves a valid stored zone — a user's pick — alone.
    /// Generation- and value-checked so a late result never overwrites a newer place, fix, or
    /// import; when it commits, the traveling hint re-checks against the zone just stored.
    private func resolveStoredLocation(naming: Bool) {
        let latitude = preferences.latitude
        let longitude = preferences.longitude
        guard let lat = Double(latitude), let lon = Double(longitude),
              naming || LocationZone.placeZone(for: preferences) == nil
        else { return }
        locationZoneResolutionGeneration += 1
        let generation = locationZoneResolutionGeneration
        Task { [weak self] in
            guard let self else { return }
            let index = await self.loadedPlaceIndex()
            guard self.locationZoneResolutionGeneration == generation,
                  self.preferences.latitude == latitude,
                  self.preferences.longitude == longitude,
                  naming ? self.preferences.locationFollowsDevice
                         : LocationZone.placeZone(for: self.preferences) == nil,
                  let place = index.nearest(latitude: lat, longitude: lon)
            else { return }
            self.updateGlobalPreferences {
                if naming {
                    $0.locationName = place.displayName
                }
                $0.locationTimeZoneID = LocationZone.validatedID(place.timeZoneID)
            }
            self.refreshLocationMismatch()
        }
    }

    func dismissInvalidLocationRecovery() {
        updateGlobalPreferences { $0.recoveredInvalidLocation = false }
    }

    /// Re-evaluate the traveling hint (system clock zone vs the schedule's place zone). It
    /// reads the same stored, validated zone the solar math uses (`LocationZone`), so the hint
    /// can never warn about a zone the schedule isn't computing in. Only Follow-sunset consumes
    /// the location, so every other mode clears the hint.
    func refreshLocationMismatch() {
        setLocationMismatch(LocationZone.mismatch(for: preferences, systemZone: .current, now: Date()))
    }

    func dismissLocationMismatch() {
        guard let mismatch = locationMismatch else {
            return
        }
        updateGlobalPreferences { $0.dismissedLocationMismatchKey = mismatch.dismissalKey }
        setLocationMismatch(nil)
    }

    private func setLocationMismatch(_ mismatch: LocationStaleness.Mismatch?) {
        // Equality-gated like every store publish: refresh runs on timers/notifications and
        // must not re-render observers when nothing changed.
        if locationMismatch != mismatch {
            locationMismatch = mismatch
        }
    }

    /// Travel handling. A system timezone change is both a math problem (the schedule
    /// resolves in local clock time, and Foundation caches the system zone per process — the
    /// minute timer would keep computing in the departure zone) and a location signal (the
    /// strongest one a Mac gets). Reset the cache, re-resolve now, then refresh the fix when
    /// the location follows the device, or check for staleness when a searched city pins it.
    private func handleSystemTimeZoneChange() {
        NSTimeZone.resetSystemTimeZone()
        AppLog.schedule.notice(
            "System time zone changed to \(TimeZone.current.identifier, privacy: .public); re-resolving schedule"
        )
        reconcileColor()
        applyScheduledHardware()
        if preferences.locationFollowsDevice, locationService.isAuthorized {
            locationService.request() // already authorized — refreshes silently, no prompt
        }
        refreshLocationMismatch()
    }

    var ddcStatus: DDCBackendStatus {
        ddcBackend.status
    }

    /// Request a display refresh (Refresh button, preference replacement, launch). Outside a
    /// pending quiet period this runs the inventory pass now. Inside one it joins the pending
    /// pass instead: running here would let this pass's idle completion open the barrier before
    /// the outstanding 400 ms / 1.5 s deadline, while the queued pass still runs again later.
    func refreshDisplays() {
        guard !preparedForTermination else { return }
        guard displaySleepSources.isEmpty, !scheduledRefreshPending else {
            beginTopologySettlement()
            discardSchedulePreview()
            return
        }
        runSettledInventoryPass()
    }

    /// The one inventory pass that may own the newest refresh revision and, once DDC quiesces,
    /// open the barrier. Only reached when no scheduled quiet period is outstanding.
    private func runSettledInventoryPass() {
        guard !preparedForTermination, displaySleepSources.isEmpty else { return }
        beginTopologySettlement()
        let refreshRevision = topologyRefreshRevision
        // A display change (or the Refresh button) ends any schedule preview, so the user isn't
        // stranded on a previewed color or brightness.
        discardSchedulePreview()
        // A wake/reconnect can reset a monitor while preserving its CGDirectDisplayID. Forget all
        // "already applied" targets so the schedule below really re-sends brightness/contrast;
        // restoreHardwareSettings deliberately skips scheduled controls, so retaining this state
        // would leave them out of sync indefinitely when the numeric target had not changed.
        scheduledHardwareState.clearAll()
        // The display layout may have changed; cached DDC service handles can be stale.
        ddcBackend.invalidateServiceCache()
        displays = displayService.listDisplays() + mockDisplaySpecs.map(\.display)
        // Display IDs churn across reconfiguration; drop the follow offsets and let the next
        // follow pass re-adopt every follower at its current level (no writes, no jumps).
        builtInFollowOffsets = [:]
        refreshNativeBrightness()
        refreshAudioCapability()
        refreshDDCCapability()
        // A backend call that entered before the barrier cannot be canceled. Keep generation N+1
        // non-authoritative until the globally serial executor quiesces; its old completion is
        // ignored, then the one settled reconcile below owns all replay.
        ddcWriteScheduler.whenIdle { [weak self] in
            self?.finishTopologyRefresh(revision: refreshRevision)
        }
    }

    private func beginTopologySettlement() {
        gammaRecovery.cancel()
        // Routes are about to change. The settled reconcile re-arms one fresh bounded episode
        // for any restore still owed by a surviving owner.
        gammaRestoreRetry.cancel()
        armedRestoreOwners.removeAll()
        cancelScheduledColorUpdate()
        // Every callback invalidates any older idle completion, including while the barrier
        // is already held. That completion must not bypass the newest callback's quiet period.
        topologyRefreshRevision += 1
        guard !topologyIsSettling else { return }
        topologyIsSettling = true
        topologyGeneration += 1
        ddcWriteScheduler.replaceValidConnections([])
        previewDDCRestores.removeAll()
        discardSchedulePreview()
        if ddcWriteJournal.clearForTopologyChange() {
            ddcWriteFailures = [:]
        }
    }

    private func finishTopologyRefresh(revision: Int) {
        guard topologyIsSettling, topologyRefreshRevision == revision else { return }
        let connections = Set(displays.filter(\.isDDCTransportEligible).map(ddcConnectionToken))
        ddcWriteScheduler.replaceValidConnections(connections)
        topologyIsSettling = false

        // Bind captured LUT baselines to physical/profile owners before any read-back or write.
        // `CGDirectDisplayID` is a recyclable route, so retaining its old journal across an
        // A→B dock/KVM replacement could otherwise apply A's calibration to B.
        gammaService.reconcileDisplayOwnership(displays: displays)
        // The non-drag entry point for conflict detection (reconcileColor no longer does it). Runs
        // before the re-apply below so it reads the on-screen LUT, not the one we're about to write.
        refreshGammaConflictState()
        // Prepare one final post-topology preference state before committing gamma/shade output.
        // Seeding (including legacy-key migration), built-in normalization, and every scheduled
        // software-brightness target each mutate `preferences`; reconciling after each would write
        // intermediate composite tables (e.g. a migrated stale dim, then its scheduled target).
        withColorOutputDeferred {
            seedMissingDisplayPreferences()
            // Fold any legacy built-in dimming state into the built-in's hardware default, so an
            // upgraded built-in never comes up dimmed in software.
            reconcileBuiltInDimming()
            // DDC components are still sent here, behind the settled routing fence.
            applyScheduledHardware()
        }
        reconcileColor()
        restoreHardwareSettings()
        // Match shade overlays to the current AirPlay/virtual displays (and drop any for
        // displays that just disconnected).
        reconcileShades()

        let nativeReplay = pendingNativeBrightness
        pendingNativeBrightness.removeAll()
        for (persistentKey, value) in nativeReplay {
            guard let display = displays.first(where: { $0.key == persistentKey }) else { continue }
            setNativeBrightness(value, for: display)
        }
        startGammaRecovery()
    }

    private func withColorOutputDeferred(_ body: () -> Void) {
        let wasDeferred = colorOutputDeferred
        colorOutputDeferred = true
        defer { colorOutputDeferred = wasDeferred }
        body()
    }

    private func startGammaRecovery() {
        guard !safeMode, preferences.mayWriteGamma else { return }
        gammaRecovery.start { [weak self] in
            guard let self else { return }
            guard !self.topologyIsSettling, self.preferences.mayWriteGamma else {
                self.gammaRecovery.cancel()
                return
            }
            // A profile can finish changing after the initial quiet period. Rebind before
            // reading or writing so a retry never applies the previous profile's baseline.
            self.gammaService.reconcileDisplayOwnership(displays: self.displays)
            if self.gammaService.invalidateChangedTables(displays: self.displays) {
                AppLog.gamma.notice("Color table reset after display change; reapplying affected displays")
            }
            // Also retries an initial read/write failure (which has no applied cache entry).
            // Clean displays stay cached. Preview and current preferences still own the target.
            self.reconcileColor()
        }
    }

    /// Drive each AirPlay/virtual display's shade overlay from its software-brightness value.
    /// These displays ignore gamma, so this is their only working brightness path. Independent of
    /// the Warmth master — a shade is plain dimming, not a color change.
    private func reconcileShades() {
        guard !safeMode, !topologyIsSettling else {
            shadeController.removeAll()
            return
        }
        var active: Set<CGDirectDisplayID> = []
        for display in displays where display.isVirtual {
            let fraction = Double(displayPreferences(for: display).gammaBrightness.clamped(to: 0...100)) / 100.0
            // Only materialize an overlay when the display is actually dimmed; at full brightness
            // it's dropped so there's no invisible full-screen window sitting at shield level.
            guard fraction < 1 else {
                continue
            }
            shadeController.setBrightness(fraction, for: display.effectiveID)
            active.insert(display.effectiveID)
        }
        shadeController.retainOnly(active)
    }

    /// Re-send each external display's saved brightness/contrast over DDC on launch and on
    /// reconnect, so the monitor returns to your last manual setting. The slider already
    /// shows the saved value, but DDC is otherwise only written when you move it — so without
    /// this, a relaunch leaves the monitor at whatever it last had. Schedule-driven controls
    /// are left to the schedule, and volume is left alone to avoid surprise audio changes.
    private func restoreHardwareSettings() {
        guard !safeMode else {
            return
        }
        for display in displays where !display.isBuiltIn {
            // Only DDC monitors have hardware settings to restore. Skipping the rest avoids
            // pushing a "doesn't expose DDC" status for every non-DDC/AirPlay external on each
            // refresh — which read like an error when nothing was actually attempted. Their
            // software brightness/shade is restored through the color/shade paths instead.
            guard canUseDDC(for: display) else {
                continue
            }
            let displayPreferences = displayPreferences(for: display)
            if !displayPreferences.scheduleBrightness {
                applyBrightness(for: display)
            }
            if !displayPreferences.scheduleContrast {
                applyContrast(for: display)
            }
        }
    }

    private func refreshAudioCapability() {
        let deviceNames = audioCapabilityService.displayAudioDeviceNames()
        var withAudio: Set<CGDirectDisplayID> = []
        for display in displays where !display.isBuiltIn {
            if audioCapabilityService.displayHasAudio(named: display.name, deviceNames: deviceNames) {
                withAudio.insert(display.id)
            }
        }
        displaysWithAudio = withAudio
    }

    /// Probe each external display's DDC capability non-destructively (does an IOAVService
    /// resolve?) and cache it. Runs on every refresh — i.e. on launch and on display-config
    /// changes — so a monitor moved to a port that can't carry DDC is re-evaluated.
    private func refreshDDCCapability() {
        let capable = ddcBackend.ddcCapableDisplays(displays)
        var map: [CGDirectDisplayID: Bool] = [:]
        for display in displays where !display.isBuiltIn {
            map[display.id] = capable.contains(display.id)
        }
        // Mock displays have no real IOAVService, so force their declared capability here.
        for spec in mockDisplaySpecs {
            map[spec.display.id] = spec.ddcCapable
        }
        ddcCapableByID = map
    }

    /// Dev/test hook: `MONITORFLUX_FAKE_DISPLAYS=N` injects up to 24 mock external monitors so the
    /// popup's multi-card behaviour (drag-to-reorder, tap-to-open) and the per-display control
    /// paths can be exercised on a machine with only the built-in panel. The mocks cover each
    /// brightness path: even index = DDC-capable, odd index = non-DDC (gamma software dimming),
    /// and index 2 is marked AirPlay/virtual (shade software dimming). Their hardware/shade writes
    /// are no-ops (no real service or `NSScreen`), so run under `MONITORFLUX_SAFE_MODE=1`. Inert
    /// unless the variable is set.
    private var mockDisplaySpecs: [(display: DisplayInfo, ddcCapable: Bool)] {
        guard let raw = ProcessInfo.processInfo.environment["MONITORFLUX_FAKE_DISPLAYS"],
              let count = Int(raw), count > 0 else {
            return []
        }
        return (0..<min(count, 24)).map { index in
            let isVirtual = index == 2
            let capable = !isVirtual && index % 2 == 0
            let label = isVirtual ? "Mock AirPlay" : (capable ? "Mock DDC" : "Mock non-DDC")
            return (
                DisplayInfo(
                    id: CGDirectDisplayID(0xF000_0001 + UInt32(index)),
                    name: "\(label) Monitor \(index + 1)",
                    persistentID: "mock-display-\(index)",
                    frameDescription: "2560 × 1440",
                    isBuiltIn: false,
                    isVirtual: isVirtual
                ),
                capable
            )
        }
    }

    /// Whether an audio output (monitor speakers) was detected for this display.
    func displayHasDetectedAudio(_ display: DisplayInfo) -> Bool {
        displaysWithAudio.contains(display.id)
    }

    /// Whether to show the DDC volume slider for a display: external, and either it reports
    /// an audio output (monitor speakers) or the user forced the control on.
    func shouldShowVolumeControl(for display: DisplayInfo) -> Bool {
        guard !display.isBuiltIn else {
            return false
        }
        return displayHasDetectedAudio(display) || displayPreferences(for: display).forceVolumeControl
    }

    func canUseNativeBrightness(_ display: DisplayInfo) -> Bool {
        nativeBrightnessBackend.canControl(display.id)
    }

    func nativeBrightnessValue(for display: DisplayInfo) -> Double {
        if nativeBrightnessOwners[display.id] == display.key, let known = nativeBrightness[display.id] {
            return known
        }
        return Double(nativeBrightnessBackend.brightness(of: display.id) ?? 0.5)
    }

    func setNativeBrightness(_ value01: Double, for display: DisplayInfo) {
        let clamped = value01.clamped(to: 0...1)
        guard !topologyIsSettling else {
            pendingNativeBrightness[display.key] = clamped
            return
        }
        if safeMode {
            // Explicit simulation only: safe mode never calls DisplayServices and never fans the
            // synthetic level out to real follower monitors.
            recordNativeBrightness(clamped, for: display)
            setNativeBrightnessFailure(nil, displayID: display.id)
            return
        }
        switch NativeBrightnessWrite.perform(
            requested: clamped,
            displayID: display.id,
            backend: nativeBrightnessBackend
        ) {
        case .accepted(let accepted):
            recordNativeBrightness(accepted, for: display)
            setNativeBrightnessFailure(nil, displayID: display.id)
            // Our own built-in slider/hotkey is a live drag — follow it now, but only after the
            // setter accepted the level. A rejected request must never drive real DDC followers.
            if display.isBuiltIn {
                applyBuiltInFollow(automatic: false)
            }
        case .rejected(let observed):
            if let observed {
                recordNativeBrightness(observed, for: display)
            }
            setNativeBrightnessFailure(observed == nil
                ? "The backlight rejected the change and could not be read. The last accepted level is still shown."
                : "The backlight rejected the change. The current hardware level was restored.",
                displayID: display.id
            )
            AppLog.gamma.error("Native brightness write failed on \(display.name, privacy: .public)")
        }
    }

    func retryNativeBrightnessRead(for display: DisplayInfo) {
        guard !safeMode else {
            setNativeBrightnessFailure(nil, displayID: display.id)
            return
        }
        guard let observed = nativeBrightnessBackend.brightness(of: display.id) else {
            setNativeBrightnessFailure(
                "The backlight still could not be read. The last accepted level is still shown.",
                displayID: display.id
            )
            return
        }
        recordNativeBrightness(Double(observed), for: display)
        setNativeBrightnessFailure(nil, displayID: display.id)
    }

    private func recordNativeBrightness(_ value: Double, for display: DisplayInfo) {
        nativeBrightnessOwners[display.id] = display.key
        if nativeBrightness[display.id] != value {
            nativeBrightness[display.id] = value
        }
    }

    private func setNativeBrightnessFailure(_ message: String?, displayID: CGDirectDisplayID) {
        var next = nativeBrightnessFailures
        next[displayID] = message
        if next != nativeBrightnessFailures {
            nativeBrightnessFailures = next
        }
    }

    /// Re-read the real backlight into the cache. Beyond each display refresh, this also runs
    /// when the popup opens and when the settings window becomes key: bare brightness keys on
    /// the built-in are handled by macOS (not us), so without a re-read the slider would show
    /// a stale level until the next display reconfiguration.
    func refreshNativeBrightness() {
        var levels: [CGDirectDisplayID: Double] = [:]
        var owners: [CGDirectDisplayID: String] = [:]
        for display in displays where nativeBrightnessBackend.canControl(display.id) {
            owners[display.id] = display.key
            if let value = nativeBrightnessBackend.brightness(of: display.id) {
                levels[display.id] = Double(value)
                setNativeBrightnessFailure(nil, displayID: display.id)
            } else {
                // A transient read failure does not revoke an accepted level. Numeric routes
                // can be reused, though, so preserve it only for the same physical owner.
                if nativeBrightnessOwners[display.id] == display.key {
                    levels[display.id] = nativeBrightness[display.id]
                }
                setNativeBrightnessFailure(levels[display.id] == nil
                    ? "The backlight could not be read. Try again before using brightness shortcuts."
                    : "The backlight could not be read. The last known level is still shown.",
                    displayID: display.id
                )
            }
        }
        nativeBrightnessOwners = owners
        // Skip the no-op publish: this runs on every popup open / window focus, and an
        // unchanged @Published set would still re-render every observer.
        if nativeBrightness != levels {
            nativeBrightness = levels
        }
    }

    private func currentBuiltInBrightnessLevel() -> Double? {
        guard let builtIn = displays.first(where: { $0.isBuiltIn }) else {
            return nil
        }
        return nativeBrightness[builtIn.id] ?? nativeBrightnessBackend.brightness(of: builtIn.id).map(Double.init)
    }

    /// One follow pass: reconcile the offsets (adopt new followers where they sit, drop stale
    /// entries) and drive each follower to the built-in's level plus its offset. The built-in
    /// is only ever *read* here — macOS keeps ownership of its backlight.
    /// - Parameter automatic: true for the poll (macOS moved the backlight — log at `.notice`
    ///   so an on-its-own change lands in a bug report); false when our own built-in slider or
    ///   hotkey triggered the pass (drag frequency — log at `.debug`).
    private func applyBuiltInFollow(automatic: Bool) {
        guard preferences.followBuiltInBrightness, !topologyIsSettling else {
            return
        }
        let plan = BuiltInBrightnessFollow.plan(
            builtInBrightness: currentBuiltInBrightnessLevel(),
            offsets: builtInFollowOffsets,
            displays: displays.map(followContext(for:))
        )
        builtInFollowOffsets = plan.offsets
        guard !safeMode else {
            return
        }
        for adjustment in plan.adjustments {
            guard let display = displays.first(where: { $0.id == adjustment.displayID }) else {
                continue
            }
            applyUnifiedBrightness(adjustment.targetBrightness, for: display)
        }
        if !plan.adjustments.isEmpty {
            if automatic {
                AppLog.ddc.notice(
                    "Follow built-in moved \(plan.adjustments.count, privacy: .public) external display(s)"
                )
            } else {
                AppLog.ddc.debug(
                    "Follow built-in moved \(plan.adjustments.count, privacy: .public) external display(s)"
                )
            }
        }
    }

    private func followContext(for display: DisplayInfo) -> BuiltInBrightnessFollow.DisplayContext {
        BuiltInBrightnessFollow.DisplayContext(
            id: display.id,
            isBuiltIn: display.isBuiltIn,
            isBrightnessScheduled: isBrightnessScheduled(display),
            canAdjustBrightness: brightnessControlKind(for: display) != .unavailable,
            currentBrightness: unifiedBrightness(for: display)
        )
    }

    /// A manual brightness edit on a follower re-anchors its offset: the new level is the
    /// relationship the user wants against the built-in.
    private func reanchorFollowOffset(for display: DisplayInfo) {
        guard preferences.followBuiltInBrightness else {
            return
        }
        guard let offset = BuiltInBrightnessFollow.anchoredOffset(
            builtInBrightness: currentBuiltInBrightnessLevel(),
            display: followContext(for: display)
        ) else {
            builtInFollowOffsets[display.id] = nil
            return
        }
        builtInFollowOffsets[display.id] = offset
    }

    func displayPreferences(for display: DisplayInfo) -> DisplayPreferences {
        preferences.displayPreferences[display.key, default: DisplayPreferences()]
    }

    /// The display's dimming mode with the per-kind default resolved: externals default to
    /// `.automatic` (hybrid — hardware first, software below the hardware floor); the
    /// built-in panel defaults to `.hardware` and only ever dims all-backlight or
    /// all-software (the Advanced toggle flips between the two — no hybrid).
    func dimmingMode(for display: DisplayInfo) -> DimmingMode {
        DimmingMode.resolved(displayPreferences(for: display).dimmingMode, isBuiltIn: display.isBuiltIn)
    }

    func setDimmingMode(_ mode: DimmingMode, for display: DisplayInfo) {
        clearSchedulePreview()
        updateDisplayPreferences(for: display) { displayPreferences in
            displayPreferences.dimmingMode = mode
            // Hardware-only means the image isn't darkened in software: clear any software
            // dimming (an Advanced >100 boost survives). Leaving it applied would keep the
            // screen dim with no main-slider way to lift it.
            if mode == .hardware {
                displayPreferences.gammaBrightness = max(displayPreferences.gammaBrightness, 100)
            }
        }
        reapplyScheduledBrightnessAfterRoutingChange(for: display)
    }

    /// Change the software floor and immediately re-split an active scheduled target. The target
    /// itself does not change, so the schedule planner would otherwise suppress the write and keep
    /// using the old floor until the next phase transition.
    func setDimToBlack(_ isEnabled: Bool, for display: DisplayInfo) {
        clearSchedulePreview()
        updateDisplayPreferences(for: display) { displayPreferences in
            guard displayPreferences.dimToBlack != isEnabled else { return }
            displayPreferences.dimToBlack = isEnabled
            // Turning on the opt-in must not apply an old sub-floor value. Turning it off
            // lifts the manual value immediately, or lets the schedule re-split its target.
            if isEnabled || !displayPreferences.scheduleBrightness {
                displayPreferences.gammaBrightness = HybridBrightness.restoredSafeGamma(
                    displayPreferences.gammaBrightness
                )
            }
        }
        reapplyScheduledBrightnessAfterRoutingChange(for: display)
    }

    /// The software floor (percent) for a display's unified brightness control.
    func softwareDimmingFloor(for display: DisplayInfo) -> Int {
        displayPreferences(for: display).softwareBrightnessRange.lowerBound
    }

    // MARK: - Unified brightness (the one Brightness slider per display)

    /// What a display's everyday Brightness slider drives, from its capabilities plus its
    /// dimming mode — so the popup card, the detail pane, and the media keys all route the
    /// same way.
    func brightnessControlKind(for display: DisplayInfo) -> BrightnessControlKind {
        // The routing matrix is the pure `BrightnessRouting.controlKind`; the store only
        // supplies this display's live capabilities and resolved mode.
        BrightnessRouting.controlKind(
            isVirtual: display.isVirtual,
            isBuiltIn: display.isBuiltIn,
            canUseNativeBrightness: canUseNativeBrightness(display),
            canUseDDC: canUseDDC(for: display),
            dimmingMode: dimmingMode(for: display)
        )
    }

    /// The unified brightness position (0…1) — the single scale the everyday slider, the
    /// media keys, the OSD, and (in Automatic mode) the schedule share.
    func unifiedBrightness(for display: DisplayInfo) -> Double {
        let displayPreferences = displayPreferences(for: display)
        let floor = softwareDimmingFloor(for: display)
        switch brightnessControlKind(for: display) {
        case .hybrid:
            return HybridBrightness.unified(hybridComponents(for: display), floor: floor)
        case .hardwareOnly:
            return display.isBuiltIn
                ? nativeBrightnessValue(for: display)
                : Double(displayPreferences.hardwareBrightness) / 100.0
        case .softwareOnly:
            return HybridBrightness.softwareOnlyFraction(
                gamma: displayPreferences.gammaBrightness,
                floor: floor
            )
        case .shade:
            return Double(min(100, displayPreferences.gammaBrightness)) / 100.0
        case .unavailable:
            return Double(displayPreferences.hardwareBrightness) / 100.0
        }
    }

    /// Drive a display's brightness to a unified position. On a hybrid track this maintains
    /// the handoff invariant via `HybridBrightness.resolve`; components are only written when
    /// they actually change, so a software-zone drag doesn't hammer DDC with repeated zeros
    /// (and vice versa for gamma).
    func setUnifiedBrightness(_ position: Double, for display: DisplayInfo) {
        clearSchedulePreview()
        applyUnifiedBrightness(position, for: display)
        // While following the built-in, a manual tweak on a follower re-anchors its offset
        // (the built-in's own writes trigger the follow pass inside `setNativeBrightness`).
        if !display.isBuiltIn {
            reanchorFollowOffset(for: display)
        }
    }

    private func applyUnifiedBrightness(_ position: Double, for display: DisplayInfo) {
        let floor = softwareDimmingFloor(for: display)
        switch brightnessControlKind(for: display) {
        case .hybrid:
            // Only DDC externals resolve to .hybrid (the built-in is binary — see
            // brightnessControlKind), so the hardware component is always a DDC write.
            let current = hybridComponents(for: display)
            let next = HybridBrightness.resolve(targetUnified: position, current: current, floor: floor)
            if next.hardware != current.hardware {
                setHardwareBrightness(next.hardware, for: display)
            }
            if next.gamma != current.gamma {
                updateDisplayPreferences(for: display) { displayPreferences in
                    displayPreferences.gammaBrightness = next.gamma
                }
            }
        case .hardwareOnly:
            if display.isBuiltIn {
                setNativeBrightness(position, for: display)
            } else {
                setHardwareBrightness(Int((position.clamped(to: 0...1) * 100).rounded()), for: display)
            }
        case .softwareOnly:
            let gamma = HybridBrightness.softwareOnlyGamma(fraction: position, floor: floor)
            updateDisplayPreferences(for: display) { displayPreferences in
                displayPreferences.gammaBrightness = gamma
            }
        case .shade:
            let value = Int((position.clamped(to: 0...1) * 100).rounded())
            updateDisplayPreferences(for: display) { displayPreferences in
                displayPreferences.gammaBrightness = value
            }
        case .unavailable:
            break
        }
    }

    /// Both dimming components as integer percents. Hybrid is DDC-external-only, so the
    /// hardware component is the stored DDC brightness.
    private func hybridComponents(for display: DisplayInfo) -> HybridBrightness.Components {
        let displayPreferences = displayPreferences(for: display)
        return HybridBrightness.Components(
            hardware: displayPreferences.hardwareBrightness,
            gamma: displayPreferences.gammaBrightness
        )
    }

    /// The popup's display cards in the user's chosen order (drag-to-reorder). Displays not yet
    /// in `displayOrder` — freshly connected ones — follow the ordered set in detection order.
    var orderedDisplays: [DisplayInfo] {
        let byKey = Dictionary(displays.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return DisplayOrdering.sorted(displays.map(\.key), by: preferences.displayOrder)
            .compactMap { byKey[$0] }
    }

    /// Persist the popup's full card order (the drag-to-reorder commit). `keys` is the complete
    /// set of currently-shown display keys in their new order.
    func setDisplayOrder(_ keys: [String]) {
        updateGlobalPreferences { $0.displayOrder = keys }
    }

    func updateGlobalPreferences(_ update: (inout AppPreferences) -> Void) {
        updateGlobalPreferencesReportingChange(update)
    }

    @discardableResult
    private func updateGlobalPreferencesReportingChange(_ update: (inout AppPreferences) -> Void) -> Bool {
        var next = preferences
        update(&next)
        let normalized = next.normalized()
        // Skip the no-op assignment: @Published fires objectWillChange on every set, even an
        // identical one, and both hot sliders round their raw drag value (warmth to 100 K,
        // DDC to whole percent) — so most drag ticks would otherwise re-render every view
        // observing the store at mouse-event rate. That was the visible slider lag.
        guard normalized != preferences else {
            return false
        }
        preferences = normalized
        return true
    }

    @discardableResult
    func updateDisplayPreferences(
        for display: DisplayInfo,
        _ update: (inout DisplayPreferences) -> Void
    ) -> Bool {
        var next = preferences
        var displayPreferences = next.displayPreferences[display.key, default: DisplayPreferences()]
        update(&displayPreferences)
        next.displayPreferences[display.key] = displayPreferences.normalized()
        let normalized = next.normalized()
        guard normalized != preferences else {
            return false
        }
        preferences = normalized
        return true
    }

    /// Persist preferences shortly after the last change rather than on every mutation, so
    /// a continuous slider drag doesn't encode + write the whole blob dozens of times a
    /// second. Flushed eagerly on quit so nothing is lost.
    private func schedulePreferencesSave() {
        guard !persistenceSuppressed else {
            return
        }
        pendingPreferencesSave?.cancel()
        let snapshot = preferences
        let item = DispatchWorkItem { PreferencesStore.save(snapshot) }
        pendingPreferencesSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    func flushPendingPreferencesSave() {
        guard !persistenceSuppressed else {
            return
        }
        guard let pending = pendingPreferencesSave else {
            return
        }
        pending.cancel()
        pendingPreferencesSave = nil
        PreferencesStore.save(preferences)
    }

    func exportedPreferencesData() throws -> Data {
        try PreferencesStore.exportData(preferences)
    }

    func originalCorruptPreferencesData() -> Data? {
        corruptPreferencesRecovery?.data
    }

    func keepDefaultsAfterCorruptPreferences() {
        guard let recovery = corruptPreferencesRecovery else {
            return
        }
        if !persistenceSuppressed {
            PreferencesStore.save(preferences)
            PreferencesStore.resolveCorruptRecovery(identifier: recovery.identifier)
        }
        dropResolvedCorruptRecovery(recovery)
    }

    /// Only the resolved incident leaves; any older one becomes the shown incident.
    private func dropResolvedCorruptRecovery(_ recovery: PreferencesStore.CorruptRecovery) {
        corruptPreferencesRecoveries.removeAll { $0.identifier == recovery.identifier }
    }

    /// Returns false only when macOS rejected the imported login-item change; all other
    /// preferences are still applied.
    func importPreferences(from data: Data) throws -> Bool {
        let recovery = corruptPreferencesRecovery
        let imported: AppPreferences
        if persistenceSuppressed {
            imported = try PreferencesStore.importData(data)
        } else {
            imported = try PreferencesStore.importData(
                data,
                resolvingCorruptRecovery: recovery?.identifier
            )
        }
        applyReplacementPreferences(imported)
        if let recovery {
            dropResolvedCorruptRecovery(recovery)
        }
        return preferences.startAtLogin == imported.startAtLogin
    }

    /// Factory-reset every saved setting to its default (from Diagnostics). This includes
    /// per-display brightness/contrast/color and the onboarding flag — a full clean slate.
    /// Uses the same side-effect re-application as an import.
    func resetAllSettingsToDefaults() {
        applyReplacementPreferences(AppPreferences())
    }

    /// Swap the whole preferences blob (an import or a reset) and re-run every applier whose
    /// state lives *outside* the struct. Assigning `preferences` re-applies gamma/shades via
    /// didSet, and `refreshDisplays()` below restores DDC values — but the media-key tap, the
    /// Carbon/media bindings, the Dock policy, and the login item all hold state elsewhere, so
    /// their appliers must re-run or the swapped-in toggles silently don't take effect.
    private func applyReplacementPreferences(_ next: AppPreferences) {
        var normalized = next.normalized()
        let previousStartAtLogin = preferences.startAtLogin
        // Only touch the login item when the value differs — re-registering unconditionally
        // would replace the friendly "install the app first" status with a raw service error
        // on development builds. Resolve this external state before saving the replacement;
        // if it fails, keep only the old login preference while applying everything else.
        if previousStartAtLogin != normalized.startAtLogin {
            do {
                try applyLoginItem(normalized.startAtLogin)
            } catch {
                normalized.startAtLogin = previousStartAtLogin
                loginItemMessage = error.localizedDescription
            }
        }
        // The replacement owns every target now; the settled refresh below replays it.
        discardSchedulePreview()
        preferences = normalized
        pendingPreferencesSave?.cancel()
        pendingPreferencesSave = nil
        // Honor the persistence guard here too: a reset/import triggered during a screenshot run
        // (mock displays, injected location) must apply in memory without overwriting real config.
        if !persistenceSuppressed {
            PreferencesStore.save(normalized)
        }

        refreshHotKeys()
        if !safeMode, !preparedForTermination {
            if preferences.keyboardControlEnabled {
                keyboardStatus = keyboardService.start() ? "Active" : "Needs Accessibility permission"
            } else {
                keyboardService.stop()
                keyboardStatus = "Off"
            }
            accessibilityTrusted = keyboardService.hasAccessibilityPermission
        }
        // Blink-safe: a reset flips Show in Dock back off, so if the Diagnostics window is up
        // with a Dock icon this is the same .regular→.accessory drop the toggle smooths.
        refreshActivationPolicyKeepingWindowFront()
        refreshDisplays()
        // Follow-built-in and the traveling hint keep state outside the preferences struct, so the
        // swapped-in blob has to re-reconcile them or an imported/reset toggle silently misbehaves:
        // start or stop the follow poll for the new value (dropping offsets so followers re-adopt
        // at their current level), and re-evaluate the traveling hint for the imported location.
        builtInFollowOffsets = [:]
        reconcileFollowTimer()
        refreshLocationMismatch()
        // The replacement owns the location now: fence any lookup still in flight (a device-fix
        // naming lookup with the same coordinates would otherwise commit over it). An imported
        // zone that normalization rejected (or a legacy one that never had a zone) then resolves
        // offline here, and the hint re-checks when it commits.
        locationZoneResolutionGeneration += 1
        resolveStoredLocation(naming: false)
    }

    func setStartAtLogin(_ isEnabled: Bool) {
        do {
            try applyLoginItem(isEnabled)
            updateGlobalPreferences { preferences in
                preferences.startAtLogin = isEnabled
            }
        } catch {
            loginItemMessage = error.localizedDescription
        }
    }

    private func applyLoginItem(_ isEnabled: Bool) throws {
        guard !persistenceSuppressed else { return }
        try loginItemWriter(isEnabled)
        loginItemMessage = LoginItemService.statusLabel()
    }

    func setShowInDock(_ isEnabled: Bool) {
        updateGlobalPreferences { preferences in
            preferences.showInDock = isEnabled
        }
        refreshActivationPolicyKeepingWindowFront()
    }

    /// Re-evaluate the Dock policy with the transition smoothed — used by the toggle and the
    /// reset, the paths that flip the policy while the user is looking at the active settings
    /// window. Dropping to `.accessory` must not **blink** the window: macOS deactivates the
    /// app as it loses its Dock presence — and not on the next runloop turn: measured at
    /// 60 fps, the deactivation lands several frames *after* the policy call, and the app then
    /// stays inactive for ~0.7 s before the system hands activation back. So a next-turn
    /// re-assert (the previous fix) runs while the app is still active and does nothing.
    /// Instead, watch for the deactivation itself and take activation straight back
    /// (`holdWindowFrontAcrossActivationDip`). Rising to `.regular` keeps the window front on
    /// its own, but parks the app at the end of the ⌘-Tab list; `promoteInAppSwitcher` fixes
    /// the ordering through the same smoothing pass.
    private func refreshActivationPolicyKeepingWindowFront() {
        if UITestPresentation.isEnabled {
            refreshActivationPolicy()
            return
        }
        let willBeRegular = showsDockIcon && windows.isMainWindowVisible
        let wasRegular = NSApp.activationPolicy() == .regular
        guard willBeRegular != wasRegular,
              NSApp.isActive,
              let window = windows.mainWindow, window.isVisible,
              dockTransitionSmoothing.isEmpty  // a pass is already holding the window front
        else {
            refreshActivationPolicy()
            return
        }
        if wasRegular {
            holdWindowFrontAcrossActivationDip(window)
            refreshActivationPolicy()
        } else {
            refreshActivationPolicy()
            promoteInAppSwitcher(window: window)
        }
    }

    /// Take activation straight back the moment the app resigns it, holding `window` on a
    /// temporary `.floating` level across the gap so it can't be reordered behind whatever
    /// briefly activates; everything is restored once we're active again (or after a timeout,
    /// if the deactivation never comes). Shared by both Dock transitions: the `.accessory`
    /// drop (macOS deactivates us as the Dock presence goes away) and the ⌘-Tab promotion
    /// bounce (we hand activation away on purpose — see `promoteInAppSwitcher`).
    private func holdWindowFrontAcrossActivationDip(_ window: NSWindow) {
        window.level = .floating

        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                // The deactivation just landed. The user interaction that got us here is
                // fresh, so cooperative activation lets us take it right back.
                NSApp.activate(ignoringOtherApps: true)
                self?.windows.mainWindow?.makeKeyAndOrderFront(nil)
            }
            .store(in: &dockTransitionSmoothing)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.endDockTransitionSmoothing()
            }
            .store(in: &dockTransitionSmoothing)
        // If the deactivation (or our re-activation) never arrives, don't leave the window
        // floating over other apps forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.endDockTransitionSmoothing()
        }
    }

    /// Tear down an in-flight Dock-transition smoothing pass: drop its observers and
    /// return the settings window to its normal level. Idempotent — the become-active
    /// observer and the timeout both funnel here.
    private func endDockTransitionSmoothing() {
        guard !dockTransitionSmoothing.isEmpty else { return }
        dockTransitionSmoothing.removeAll()
        windows.mainWindow?.level = .normal
    }

    /// Entering `.regular` appends the app to the **end** of the ⌘-Tab switcher, and the Dock
    /// only promotes it to the front on a subsequent activation *event*. On the window-open
    /// path that event arrives on its own: the menu-bar popup is a nonactivating panel (the
    /// app is not active while it's up), so `showMainWindow`'s `NSApp.activate` is granted
    /// *after* the synchronous policy flip and the switcher promotes us — no help needed, and
    /// bouncing there anyway is what made the opening window blink. The Show in Dock toggle
    /// is the one rise with no event coming: it's clicked inside the already-active settings
    /// window, so the app stays parked last — ⌘-Tab away and a single ⌘-Tab doesn't come
    /// back. Generate the missing event: hand activation to the Dock — which owns no regular
    /// windows, so nothing on screen moves — and take it straight back via the shared
    /// smoothing pass, the same brief dip as the `.accessory` drop. Only ever call this with
    /// the app active off a fresh click: without that cooperative-activation credit the
    /// take-back can be denied, leaving the window visibly unfocused.
    private func promoteInAppSwitcher(window: NSWindow) {
        guard let dock = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.dock"
        ).first else { return }
        holdWindowFrontAcrossActivationDip(window)
        dock.activate(from: .current, options: [])
    }

    func increaseFontSize() { setFontSizeStep(preferences.fontSizeStep + 1) }
    func decreaseFontSize() { setFontSizeStep(preferences.fontSizeStep - 1) }
    func resetFontSize() { setFontSizeStep(AppPreferences.defaultFontSizeStep) }

    private func setFontSizeStep(_ step: Int) {
        updateGlobalPreferences {
            $0.fontSizeStep = step.clamped(to: AppPreferences.fontSizeStepRange)
        }
    }

    /// The Dock icon follows "Show in Dock" **and** the settings window: with the setting on,
    /// the app is `.regular` (Dock icon, ⌘-Tab, ⌘Q quits) while the settings window is open,
    /// and drops back to `.accessory` when it closes — so the icon appears with the window and
    /// goes away with it. With the setting off it stays `.accessory` (menu-bar only, never in
    /// the Dock, not ⌘-Tab-able). Re-evaluated when the setting changes and when the window
    /// opens or closes.
    func refreshActivationPolicy() {
        let policy: NSApplication.ActivationPolicy =
            (showsDockIcon && windows.isMainWindowVisible) ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    /// Normally the saved preference. `MONITORFLUX_FORCE_DOCK=on|off` overrides it so the
    /// smoke test can pin the launch policy and read it back from LaunchServices without
    /// mutating the developer's saved prefs — the activation policy is process state that
    /// no unit test can reach, and a MenuBarExtra app's AX tree vends no toggle to script.
    private var showsDockIcon: Bool {
        switch ProcessInfo.processInfo.environment["MONITORFLUX_FORCE_DOCK"] {
        case "on": return true
        case "off": return false
        default: return preferences.showInDock
        }
    }

    /// Open the main window and jump straight to a settings pane — used by the popup's tappable
    /// cards so e.g. a display card deep-links into that display's own settings.
    func openSettings(_ selection: AppSelection) {
        requestedSelection = selection
        showMainWindow()
    }

    /// Show the detailed window (built and re-anchored by `WindowCoordinator` — see there for
    /// the AppKit-not-WindowGroup rationale and the `activating:` test path).
    ///
    /// **Order matters for the ⌘-Tab switcher.** The window is ordered on screen *without*
    /// activating, the Dock policy is flipped to `.regular` while the app is still inactive
    /// (which registers it in the switcher), and only *then* is the app activated. That final
    /// activation lands *after* the `.regular` registration, so the Dock lists the app at the
    /// **front** of the ⌘-Tab MRU instead of parking it at the end. Activating first — before
    /// the policy flip — requests the activation while the app is still `.accessory` and
    /// leaves it parked, whether or not it was already active. Verified end-to-end with a real
    /// ⌘-Tab; see docs/DESIGN.md "⌘-Tab switcher promotion".
    func showMainWindow(activating: Bool = true) {
        windows.showMainWindow(store: self, activating: false)
        refreshActivationPolicy()
        if activating {
            windows.activateMainWindow()
        }
    }

    func showQuickControlsTestWindow() {
        windows.showQuickControlsTestWindow(store: self)
    }

    /// Show the first-run welcome. Marked seen the moment it appears so it never pops twice —
    /// even if the user closes it with the window's close box instead of a button.
    func showOnboarding() {
        updateGlobalPreferences { preferences in
            preferences.hasSeenOnboarding = true
        }
        windows.showOnboarding(store: self)
    }

    /// Dismiss the welcome window (from a button or the close box). The seen flag was
    /// already set in `showOnboarding`.
    func completeOnboarding() {
        windows.completeOnboarding()
    }

    func setKeyboardControl(_ isEnabled: Bool) {
        updateGlobalPreferences { preferences in
            preferences.keyboardControlEnabled = isEnabled
        }
        // In safe mode the tap must stay down: a real CGEventTap would swallow brightness/volume
        // keys system-wide while writing no hardware, so the keys look dead. Mirrors init and
        // applyReplacementPreferences, and keeps onboarding's "Enable…" safe under safe mode.
        guard !safeMode else {
            keyboardStatus = "Off (safe mode)"
            return
        }
        // The tap was released for termination; it must stay down.
        guard !preparedForTermination else {
            return
        }
        if isEnabled {
            if keyboardService.start() {
                keyboardStatus = "Active"
            } else {
                requestAccessibility()
                keyboardStatus = "Grant Accessibility; MonitorFlux will start when you return"
            }
        } else {
            keyboardService.stop()
            keyboardStatus = "Off"
        }
        accessibilityTrusted = keyboardService.hasAccessibilityPermission
    }

    /// Turn Follow built-in brightness on/off. Enabling adopts every follower at its current
    /// level (offsets capture the *existing* relationship), so nothing moves until the built-in
    /// next changes; disabling just stops following — displays stay where they are, so there's
    /// nothing to restore.
    func setFollowBuiltInBrightness(_ isEnabled: Bool) {
        updateGlobalPreferences { preferences in
            preferences.followBuiltInBrightness = isEnabled
        }
        builtInFollowOffsets = [:]
        if isEnabled {
            refreshNativeBrightness()
            applyBuiltInFollow(automatic: false)
        }
        reconcileFollowTimer()
    }

    /// General's one-switch warmth on/off. Off is always `.off`; on restores the mode warmth was
    /// last in (`lastNonOffColorMode`) rather than always snapping to Automatic — the caption
    /// calls this "the same state as Off vs Fixed / Automatic", so a Fixed user must get Fixed
    /// back after an off/on round trip.
    func setWarmthEnabled(_ isEnabled: Bool) {
        let restored = lastNonOffColorMode
        updateGlobalPreferences { preferences in
            preferences.colorMode = isEnabled ? restored : .off
        }
    }

    /// Claim the media-key tap for a shortcut recorder: while armed, media keys are routed to
    /// `onRecord` and swallowed instead of firing their bound action, so an already-assigned
    /// combo can be reassigned (the tap sits ahead of every app, including our own monitors).
    func beginRecordingShortcut(
        onCancel: @escaping () -> Void,
        onRecord: @escaping (MediaKeyShortcut) -> Void
    ) -> ShortcutRecordingSession.Token {
        let token = shortcutRecordingSession.begin(cancel: onCancel)
        // Carbon registrations would fire the old action before the app-local recorder sees the
        // key. Suspend all of them for the exclusive session; media dispatch is claimed below.
        _ = hotKeyCenter.update([:])
        keyboardService.onRecordShortcut = { [weak self] media in
            guard let self, self.shortcutRecordingSession.owns(token) else { return }
            onRecord(media)
        }
        return token
    }

    func endRecordingShortcut(_ token: ShortcutRecordingSession.Token) {
        guard shortcutRecordingSession.end(token) else { return }
        keyboardService.onRecordShortcut = nil
        refreshHotKeys()
    }

    func cancelShortcutRecording() {
        guard shortcutRecordingSession.cancel() else { return }
        keyboardService.onRecordShortcut = nil
        refreshHotKeys()
    }

    func setContrastSyncAcrossDisplays(_ isEnabled: Bool) {
        updateGlobalPreferences { preferences in
            preferences.syncContrastAcrossDisplays = isEnabled
        }
    }

    /// Run the follow poll only while the mode is on. ~2 s keeps followers visually in step
    /// with macOS's own backlight moves (ambient light, bare brightness keys) without a
    /// private notification API; an idle tick is two cheap reads and no writes or publishes.
    private func reconcileFollowTimer() {
        guard preferences.followBuiltInBrightness else {
            followTimer?.invalidate()
            followTimer = nil
            return
        }
        guard followTimer == nil else {
            return
        }
        // `.common` mode so the follow poll keeps up with the backlight while a menu or panel is
        // open, matching the schedule timer (the default runloop mode pauses during those).
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshNativeBrightness()
                self.applyBuiltInFollow(automatic: true)
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        followTimer = timer
    }

    /// Re-read the Accessibility grant and reconcile the media-key tap. `start()` also checks
    /// whether a nominally active tap is still enabled, covering a revoke/regrant cycle that
    /// completed while the app was inactive without ever publishing the intermediate loss.
    func refreshAccessibilityStatus() {
        let trusted = keyboardService.hasAccessibilityPermission
        if trusted != accessibilityTrusted {
            accessibilityTrusted = trusted
        }
        guard trusted else {
            keyboardService.stop()
            if preferences.keyboardControlEnabled, !safeMode,
               keyboardStatus != "Needs Accessibility permission" {
                keyboardStatus = "Needs Accessibility permission"
            }
            return
        }
        guard preferences.keyboardControlEnabled, !safeMode, !preparedForTermination else {
            return
        }
        let status = keyboardService.start() ? "Active" : "Needs Accessibility permission"
        if keyboardStatus != status {
            keyboardStatus = status
        }
    }

    /// Show the system Accessibility prompt (only fires the first time per app identity) and
    /// open the Accessibility settings pane, so the user can grant it either way.
    func requestAccessibility() {
        guard !UITestPresentation.isEnabled else { return }
        keyboardService.requestAccessibilityPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Keyboard-control entry points, MonitorControl-style. Brightness/contrast target the
    /// external display under the cursor over DDC; the built-in panel's brightness is left
    /// to macOS. Color temperature is the global gamma warmth. Each returns true when
    /// handled, so the event tap swallows the key.
    /// - Parameter allowBuiltIn: when true, also drive the built-in panel's real backlight.
    ///   Media keys leave it false (macOS's own brightness keys handle the built-in); custom
    ///   hotkeys pass true, since there's no macOS fallback for a custom combo and the press
    ///   is user-initiated (so it's fine to override macOS, unlike the automatic schedule).
    func adjustBrightnessUnderCursor(by delta: Int, allowBuiltIn: Bool = false) -> Bool {
        guard let target = displayUnderCursor() else {
            return false
        }
        // Bare media keys leave the built-in panel to macOS (and a built-in with no backlight
        // API falls through too — `adjustBrightnessUnderCursor` is its custom-hotkey path).
        // With Follow built-in brightness on, macOS's own handling is exactly what we want:
        // the follow poll picks up the change and the externals track it.
        if target.isBuiltIn {
            guard allowBuiltIn, canUseNativeBrightness(target) else {
                return false
            }
        }
        return stepUnifiedBrightness(by: delta, for: target)
    }

    /// Step a display's brightness by `delta` points of the unified track and flash the OSD
    /// at the new position — so the keys walk the exact scale the slider shows: DDC (or the
    /// backlight) first, seamlessly across the notch into software dimming, holding at the
    /// floor. Returns false when the display has no adjustable path (non-DDC panel in
    /// Monitor-hardware mode), so the key falls through to macOS instead of being swallowed
    /// into a no-op.
    private func stepUnifiedBrightness(by delta: Int, for display: DisplayInfo) -> Bool {
        guard brightnessControlKind(for: display) != .unavailable else {
            return false
        }
        if display.isBuiltIn, brightnessControlKind(for: display) == .hardwareOnly,
           nativeBrightness[display.id] == nil,
           nativeBrightnessBackend.brightness(of: display.id) == nil {
            // The slider's placeholder is not an observed level from which a shortcut may step.
            return false
        }
        let next = (unifiedBrightness(for: display) + Double(delta) / 100.0).clamped(to: 0...1)
        setUnifiedBrightness(next, for: display)
        // Native-backlight rejection can synchronously restore a re-read/last-accepted value.
        // Show that authoritative position, never the failed request.
        osd.show(.brightness, fraction: unifiedBrightness(for: display), onDisplay: display.id)
        return true
    }

    func adjustContrastUnderCursor(by delta: Int) -> Bool {
        // Contrast is DDC-only for externals (there's no software-contrast path), so a non-DDC
        // monitor or the built-in panel lets the key fall through instead of swallowing a no-op.
        guard let target = displayUnderCursor(), !target.isBuiltIn, canUseDDC(for: target) else {
            return false
        }
        let current = displayPreferences(for: target).hardwareContrast
        let next = (current + delta).clamped(to: ControlRanges.hardwarePercent)
        setHardwareContrast(next, for: target)
        osd.show(.contrast, fraction: percentFraction(next), onDisplay: target.id)
        return true
    }

    /// Nudge the global color temperature by `delta` kelvin (±200 K normal, ±100 K fine),
    /// matching the Ambience slider: on a schedule it re-warms the phase that's active right
    /// now and stays Automatic; otherwise it pins a Fixed override. Positive cools (toward
    /// daylight), negative warms.
    func adjustColorTemperature(byKelvin delta: Int) -> Bool {
        // A key nudge is a "change it now" edit, so end any held scrub preview first — otherwise
        // the base below would read the previewed color and the nudge would persist it.
        clearSchedulePreview()
        let activePhase = ColorSchedule.currentPhase(preferences: preferences)
        // Nudge from the *stored* anchor for the active mode, never `currentTemperature`: mid-fade
        // that's the interpolated on-screen blend (and during a preview the scrubbed value), so
        // reading it back and writing it into the phase would corrupt the stored warmth by hundreds
        // of Kelvin across the ~2 h/day of fades. This mirrors the popup slider's `editableTemperature`,
        // which binds to the same stored anchor for exactly this reason.
        let base = preferences.colorMode == .clock
            ? preferences.temperature(for: activePhase)
            : preferences.manualTemperature
        let next = (base + delta).clamped(to: ControlRanges.kelvin)
        updateGlobalPreferences { preferences in
            if preferences.colorMode == .clock {
                preferences.setTemperature(next, for: activePhase)
            } else {
                // From Fixed or Off, a nudge pins a Fixed override (turning warmth on if it was off).
                preferences.colorMode = .manual
                preferences.manualTemperature = next
            }
        }
        let span = Double(ControlRanges.kelvin.upperBound - ControlRanges.kelvin.lowerBound)
        let fraction = Double(next - ControlRanges.kelvin.lowerBound) / span
        osd.show(.color, fraction: fraction, onDisplay: displayUnderCursor()?.id)
        return true
    }

    func adjustVolumeUnderCursor(by delta: Int) -> Bool {
        // Volume rides DDC; a non-DDC monitor has no path, so let the key reach macOS instead of
        // swallowing it into a no-op.
        guard let target = displayUnderCursor(),
              shouldShowVolumeControl(for: target),
              canUseDDC(for: target) else {
            return false
        }
        let current = displayPreferences(for: target).hardwareVolume
        let next = (current + delta).clamped(to: ControlRanges.hardwarePercent)
        setHardwareVolume(next, for: target)
        osd.show(.volume, fraction: percentFraction(next), onDisplay: target.id)
        return true
    }

    private func percentFraction(_ percent: Int) -> Double {
        let range = ControlRanges.hardwarePercent
        return Double(percent - range.lowerBound) / Double(range.upperBound - range.lowerBound)
    }

    /// Flash a sample OSD — used only by `MONITORFLUX_SHOW_OSD` to screenshot the overlay.
    /// Targets the main display so a capture run knows which screen to grab.
    func showSampleOSD(_ kind: OSDController.Kind = .brightness, fraction: Double = 0.7) {
        osd.show(kind, fraction: fraction, onDisplay: CGMainDisplayID())
    }

    // MARK: - Custom global hotkeys

    private static let keyboardStep = 6
    private static let kelvinStep = 200
    /// Small steps for the fine (⌥) shortcut variants — the keyboard equivalent of a gentle
    /// slider nudge, like ⌥⇧ on the Mac's own brightness keys.
    private static let fineKeyboardStep = 1
    private static let fineKelvinStep = 100

    func hotkey(for action: HotKeyAction) -> ShortcutBinding? {
        preferences.hotkeys[action.rawValue]
    }

    /// Assign (or clear, with nil) a custom shortcut binding for an action and re-register.
    func setHotkey(_ shortcut: ShortcutBinding?, for action: HotKeyAction) {
        updateGlobalPreferences { preferences in
            preferences.hotkeys[action.rawValue] = shortcut
            preferences.unsafeShortcutRecoveryActions.removeAll { $0 == action.rawValue }
        }
        refreshHotKeys()
    }

    func dismissUnsafeShortcutRecovery() {
        updateGlobalPreferences { $0.unsafeShortcutRecoveryActions = [] }
    }

    /// Turn the small-step (⌥) shortcut variants on or off and re-register bindings — off
    /// unregisters every fine shortcut, so ⌥ + media keys fall through to macOS again.
    func setFineAdjustments(_ isOn: Bool) {
        updateGlobalPreferences { preferences in
            preferences.fineAdjustmentsEnabled = isOn
        }
        refreshHotKeys()
    }

    private func refreshHotKeys() {
        guard !preparedForTermination else {
            return
        }
        if shortcutRecordingSession.hasActiveOwner {
            _ = hotKeyCenter.update([:])
            return
        }
        // The resolution rules (defaults vs. customs, `.disabled`, the fine-adjustments gate)
        // live in the pure `HotkeyBindings.maps`.
        let maps = HotkeyBindings.maps(
            bindings: preferences.hotkeys,
            fineAdjustmentsEnabled: preferences.fineAdjustmentsEnabled
        )
        let externalConflicts: Set<HotKeyAction>
        if shortcutWarningDemo == "external" {
            externalConflicts = [.brightnessUp]
            _ = hotKeyCenter.update([:])
        } else if safeMode {
            externalConflicts = []
            _ = hotKeyCenter.update([:])
        } else {
            externalConflicts = hotKeyCenter.update(maps.carbon)
        }
        let internalConflicts = Set(maps.internalConflictPartners.keys)
        hotkeyConflicts = externalConflicts.union(internalConflicts).union(maps.invalidActions)
        hotkeyConflictNotices = HotkeyConflictPresentation.notices(
            external: externalConflicts,
            internalPartners: maps.internalConflictPartners,
            invalid: maps.invalidActions
        )
        keyboardService.mediaBindings = safeMode ? [:] : maps.media
    }

    private func performHotKeyAction(_ action: HotKeyAction) {
        _ = performShortcutAction(action, allowBuiltInForPointerBrightness: true)
    }

    private func performMediaKeyAction(_ action: HotKeyAction) -> Bool {
        performShortcutAction(action, allowBuiltInForPointerBrightness: false)
    }

    private func performShortcutAction(
        _ action: HotKeyAction,
        allowBuiltInForPointerBrightness: Bool
    ) -> Bool {
        // Fine variants run the same adjustment as their base action, just with a small step.
        let step = action.isFine ? Self.fineKeyboardStep : Self.keyboardStep
        let kelvin = action.isFine ? Self.fineKelvinStep : Self.kelvinStep
        switch action {
        case .brightnessUp, .brightnessUpFine:
            return adjustBrightnessUnderCursor(by: step, allowBuiltIn: allowBuiltInForPointerBrightness)
        case .brightnessDown, .brightnessDownFine:
            return adjustBrightnessUnderCursor(by: -step, allowBuiltIn: allowBuiltInForPointerBrightness)
        case .contrastUp, .contrastUpFine:
            return adjustContrastUnderCursor(by: step)
        case .contrastDown, .contrastDownFine:
            return adjustContrastUnderCursor(by: -step)
        case .colorWarmer, .colorWarmerFine:
            return adjustColorTemperature(byKelvin: -kelvin)
        case .colorCooler, .colorCoolerFine:
            return adjustColorTemperature(byKelvin: kelvin)
        case .volumeUp:
            return adjustVolumeUnderCursor(by: step)
        case .volumeDown:
            return adjustVolumeUnderCursor(by: -step)
        case .builtInBrightnessUp, .builtInBrightnessUpFine:
            return adjustBuiltInBrightness(by: step)
        case .builtInBrightnessDown, .builtInBrightnessDownFine:
            return adjustBuiltInBrightness(by: -step)
        }
    }

    /// Built-in-set brightness: the unified walk over the backlight (continuing below its
    /// minimum in software when the hybrid opt-in is on), or software-only when the panel
    /// has no backlight API. Custom-hotkey-driven, so touching the backlight is fine.
    @discardableResult
    func adjustBuiltInBrightness(by delta: Int) -> Bool {
        guard let builtIn = displays.first(where: { $0.isBuiltIn }) else {
            return false
        }
        return stepUnifiedBrightness(by: delta, for: builtIn)
    }

    private func displayUnderCursor() -> DisplayInfo? {
        let mouse = NSEvent.mouseLocation
        for screen in NSScreen.screens where screen.frame.contains(mouse) {
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            if let number = screen.deviceDescription[key] as? NSNumber {
                let id = CGDirectDisplayID(number.uint32Value)
                if let match = displays.first(where: { $0.id == id }) {
                    return match
                }
            }
        }
        return displays.first(where: { !$0.isBuiltIn }) ?? displays.first
    }

    func canUseDDC(for display: DisplayInfo) -> Bool {
        guard display.isDDCTransportEligible else {
            return false
        }
        // Use the per-display probe (set on connect); assume capable until the first refresh.
        return ddcCapableByID[display.id] ?? true
    }

    /// Whether the display can dim its *real* backlight: the built-in panel through the native
    /// brightness API, or an external monitor through DDC (probed per-display on connect). When
    /// false, software (gamma) dimming is the fallback rather than an optional extra — it
    /// drives which brightness slider the popup shows.
    func canUseHardwareBrightness(_ display: DisplayInfo) -> Bool {
        if display.isBuiltIn {
            return canUseNativeBrightness(display)
        }
        return canUseDDC(for: display)
    }

    func applyBrightness(for display: DisplayInfo) {
        let displayPreferences = displayPreferences(for: display)
        runDDCCommand(
            kind: .brightness,
            label: "brightness",
            display: display,
            value: displayPreferences.hardwareBrightness,
            displayIndex: displayPreferences.ddcDisplayIndex
        )
    }

    func applyContrast(for display: DisplayInfo) {
        let displayPreferences = displayPreferences(for: display)
        runDDCCommand(
            kind: .contrast,
            label: "contrast",
            display: display,
            value: displayPreferences.hardwareContrast,
            displayIndex: displayPreferences.ddcDisplayIndex
        )
    }

    func applyVolume(for display: DisplayInfo) {
        guard canUseDDC(for: display) else {
            reportDDCStatus(ddcUnavailableMessage(for: display))
            return
        }
        guard !safeMode else {
            reportDDCStatus("Safe mode — DDC not sent")
            return
        }
        let value = displayPreferences(for: display).hardwareVolume
        guard let connection = currentDDCConnection(for: display) else { return }
        let backend = ddcBackend
        let displayName = display.name
        ddcWriteScheduler.schedule(
            key: DDCWriteKey(connection: connection, control: "volume"),
            operation: { try backend.setVolume(value, display: display) }
        ) { [weak self] outcome in
            self?.recordDDCCompletion(
                key: DDCWriteKey(connection: connection, control: "volume"),
                value: value,
                outcome: outcome
            )
            switch outcome {
            case .failed(let failureMessage):
                AppLog.ddc.error("volume write failed on \(displayName, privacy: .public): \(failureMessage, privacy: .public)")
                self?.reportDDCStatus("Volume failed on \(displayName): \(failureMessage)", immediate: true)
            case .succeeded:
                AppLog.ddc.debug("Wrote volume \(value)% to \(displayName, privacy: .public)")
                self?.reportDDCStatus("Applied volume \(value)% to \(displayName)")
            }
        }
    }

    /// Live slider entry points for the quick-controls popup: update state now and
    /// coalesce the (slow) DDC write so a continuous drag doesn't flood the I2C bus.
    func setHardwareBrightness(_ value: Int, for display: DisplayInfo) {
        updateDisplayPreferences(for: display) { displayPreferences in
            displayPreferences.hardwareBrightness = value.clamped(to: ControlRanges.hardwarePercent)
        }
        applyBrightness(for: display)
    }

    func setHardwareContrast(
        _ value: Int,
        for display: DisplayInfo,
        syncAcrossDisplays: Bool = true
    ) {
        if syncAcrossDisplays {
            clearSchedulePreview()
        }
        applyHardwareContrast(value, for: display)
        guard syncAcrossDisplays else {
            return
        }
        syncHardwareContrastAcrossDisplays(value, source: display)
    }

    private func applyHardwareContrast(_ value: Int, for display: DisplayInfo) {
        updateDisplayPreferences(for: display) { displayPreferences in
            displayPreferences.hardwareContrast = value.clamped(to: ControlRanges.hardwarePercent)
        }
        applyContrast(for: display)
    }

    private func syncHardwareContrastAcrossDisplays(_ value: Int, source: DisplayInfo) {
        let adjustments = DisplayControlSync.contrastAdjustments(
            sourceID: source.id,
            targetContrast: value,
            enabled: preferences.syncContrastAcrossDisplays,
            displays: displays.map { display in
                DisplayControlSync.ContrastContext(
                    id: display.id,
                    // A display on its own contrast schedule stays on it — the linked copy
                    // would just be overwritten at the next phase change anyway.
                    canAdjustContrast: !display.isBuiltIn && canUseDDC(for: display)
                        && !isContrastScheduled(display)
                )
            }
        )
        for adjustment in adjustments {
            guard let display = displays.first(where: { $0.id == adjustment.displayID }) else {
                continue
            }
            applyHardwareContrast(adjustment.targetContrast, for: display)
        }
    }

    func setHardwareVolume(_ value: Int, for display: DisplayInfo) {
        updateDisplayPreferences(for: display) { displayPreferences in
            displayPreferences.hardwareVolume = value.clamped(to: ControlRanges.hardwarePercent)
        }
        applyVolume(for: display)
    }

    /// Stop normal output and restore gamma immediately. Returns true when quit is waiting for
    /// a bounded DDC preview restoration, which invokes `completion` once it can exit.
    @discardableResult
    func prepareForTermination(
        restoringPreview completion: (@MainActor @Sendable () -> Void)? = nil,
        previewRestoreTimeout: TimeInterval = 2
    ) -> Bool {
        guard !preparedForTermination else { return previewQuitCompletion != nil }
        let restores = topologyIsSettling ? [:] : previewDDCRestores
        flushPendingPreferencesSave()
        gammaRecovery.cancel()
        gammaRestoreRetry.cancel()
        timer?.invalidate()
        cancelScheduledColorUpdate()
        followTimer?.invalidate()
        cancelScheduledDisplayRefresh()
        preparedForTermination = true
        topologyRefreshRevision += 1
        topologyIsSettling = true
        topologyGeneration += 1
        ddcWriteScheduler.replaceValidConnections([])
        pendingNativeBrightness.removeAll()
        discardSchedulePreview()
        previewDDCRestores.removeAll()
        // Release the global shortcut registrations and the media-key tap explicitly, before
        // their callback owners can go away; `refreshHotKeys` stays inert from here on.
        hotKeyCenter.stop()
        keyboardService.stop()
        if !safeMode {
            gammaService.restoreIfWritten(displays: displayService.listDisplays())
        }
        shadeController.removeAll()

        guard let completion, !restores.isEmpty else { return false }
        previewQuitCompletion = completion
        let deadline = Timer(timeInterval: previewRestoreTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                AppLog.ddc.error("Timed out restoring DDC preview before quit")
                self?.finishPreviewQuit()
            }
        }
        previewQuitDeadline = deadline
        RunLoop.main.add(deadline, forMode: .common)
        RunLoop.main.add(deadline, forMode: .modalPanel)
        ddcWriteScheduler.whenIdle { [weak self] in self?.restorePreviewDDCBeforeQuit(restores) }
        return true
    }

    private func restorePreviewDDCBeforeQuit(_ candidates: [DDCWriteKey: DDCPreviewRestore]) {
        guard previewQuitCompletion != nil else { return }
        let restores = candidates.filter { $0.value.entry.entered }
        guard !restores.isEmpty else {
            finishPreviewQuit()
            return
        }
        let online = displayService.listDisplays() + mockDisplaySpecs.map(\.display)
        let verified = restores.compactMap { key, restore -> (DDCWriteKey, DDCRequest)? in
            guard let display = online.first(where: {
                $0.id == key.connection.routingID && $0.effectiveID == key.connection.effectiveID
                    && $0.key == key.connection.persistentKey && $0.isDDCTransportEligible
            }) else { return nil }
            var request = restore.request
            request.display = display
            let terminalKey = DDCWriteKey(connection: ddcConnectionToken(display), control: key.control)
            return (terminalKey, request)
        }
        if verified.count != restores.count {
            AppLog.ddc.error("Could not verify every preview display before quit")
        }
        ddcWriteScheduler.replaceValidConnections(Set(verified.map { $0.0.connection }))
        for (key, request) in verified {
            ddcWriteScheduler.schedule(key: key, operation: ddcOperation(request, connection: key.connection)) { outcome in
                if case .failed(let message) = outcome {
                    AppLog.ddc.error("Could not restore preview \(key.control, privacy: .public) before quit: \(message, privacy: .public)")
                }
            }
        }
        ddcWriteScheduler.whenIdle { [weak self] in self?.finishPreviewQuit() }
    }

    private func finishPreviewQuit() {
        guard let completion = previewQuitCompletion else { return }
        previewQuitCompletion = nil
        previewQuitDeadline?.invalidate()
        previewQuitDeadline = nil
        ddcWriteScheduler.replaceValidConnections([])
        // Even if every route disappeared, send AppKit's reply after returning .terminateLater.
        RunLoop.main.perform(inModes: [.common, .modalPanel]) {
            MainActor.assumeIsolated { completion() }
        }
    }

    func disableColorAndRestore() {
        colorResetGeneration += 1
        // Detach the preview before changing preferences. Its snapshot still owns the DDC
        // restoration, while this reset owns the software brightness and warmth.
        let hadPreview = schedulePreviewMinute != nil
        let previewEntries = hardwarePreviewJournal.end()
        if hadPreview {
            schedulePreviewMinute = nil
        }
        // `didSet` -> `reconcileColor` restores the tables, nils the temperature,
        // and updates `colorMessage` from the gamma service.
        let changed = updateGlobalPreferencesReportingChange { preferences in
            preferences.colorMode = .off
            // Software dimming is independent of warmth's mode, so the escape hatch must also
            // neutralize it — otherwise the tables would stay darkened after "restore".
            for key in preferences.displayPreferences.keys {
                preferences.displayPreferences[key]?.gammaBrightness = 100
            }
        }
        // Even if preferences were already neutral, the preview may have applied a temporary LUT.
        // Pressing the button again also gives a failed restore a fresh bounded retry window.
        if !changed, hadPreview || !gammaService.pendingRestoreOwners.isEmpty {
            armedRestoreOwners.removeAll()
            reconcileColor()
        }
        restoreHardwarePreview(previewEntries, restoreSoftwareBrightness: false)
    }

    /// Arm one bounded restore-retry episode when a restore owner newly fails; cancel it once
    /// nothing is owed. Called after every apply, so it must not restart a running episode (that
    /// would turn a bounded window into indefinite polling): an owner already armed stays armed
    /// until it succeeds, leaves, or a topology change / explicit retry clears the armed set.
    private func reconcileRestoreRetry() {
        let pending = gammaService.pendingRestoreOwners
        armedRestoreOwners.formIntersection(pending)
        guard !pending.isEmpty else {
            gammaRestoreRetry.cancel()
            return
        }
        guard !pending.isSubset(of: armedRestoreOwners) else { return }
        armedRestoreOwners = pending
        AppLog.gamma.notice("Color restore failed; retrying briefly")
        gammaRestoreRetry.start { [weak self] in
            guard let self else { return }
            guard !self.topologyIsSettling else {
                self.gammaRestoreRetry.cancel()
                return
            }
            // Rebind first so a profile that changed since the failure fences the old baseline.
            self.gammaService.reconcileDisplayOwnership(displays: self.displays)
            // Current preferences (or a held preview) still own the target; this only retries.
            self.reconcileColor()
        }
    }

    private func reconcileColor(date: Date = Date()) {
        defer { scheduleNextColorUpdate(from: date) }
        // A held schedule preview wins: keep showing the scrubbed time. The 60s timer also lands
        // here, so without this it would snap the screen back to the live color mid-preview.
        if let minute = schedulePreviewMinute {
            applySchedulePreview(minute)
            return
        }
        // `.off` already resolves to nil here, so the mode is the only gate.
        let target = ColorSchedule.targetTemperature(preferences: preferences, date: date)
        // Publish only real changes — each @Published set is a full objectWillChange.
        if currentTemperature != target {
            currentTemperature = target
        }
        guard !topologyIsSettling else {
            colorMessage = "Waiting for displays…"
            return
        }
        guard !safeMode || safeModeAllowsGammaIO else {
            if colorMessage != "Safe mode — warmth not applied" {
                colorMessage = "Safe mode — warmth not applied"
            }
            return
        }
        // Ending all gamma output (Warmth off and no software dimming) clears the conflict banner
        // immediately — that's cheap (no LUT read), so it stays here for a responsive feel.
        // Detecting a *new* conflict is the expensive part (a per-display LUT read-back, plus a
        // running-app scan on a hit) and must NOT run here: this method fires on every
        // warmth/software-dim slider tick. `refreshGammaConflictState` does the detection on the
        // 60s timer and on display refresh, where an occasional check is plenty — a foreign gamma
        // app is a persistent condition, not one that appears between two drag frames.
        if !preferences.mayWriteGamma {
            gammaConflictDetected = false
            gammaConflictApps = []
        }
        let message = gammaService.apply(
            displays: displays,
            preferences: preferences,
            date: date
        )
        if colorMessage != message {
            colorMessage = message
        }
        reconcileRestoreRetry()
    }

    /// Read the gamma LUT back to notice another app (Night Shift, f.lux…) fighting us for the
    /// single-owner gamma tables, naming the likely culprit. Deliberately kept off the per-drag
    /// `reconcileColor` path: the read-back is a CoreGraphics round-trip per display and, on a hit,
    /// an `NSWorkspace` running-app scan — fine once on the 60s timer or after a display change,
    /// wasteful at slider-drag frequency. Must run *before* `gammaService.apply` re-asserts our table
    /// (which would mask the foreign change). A freshly-detected conflict un-dismisses the banner.
    private func refreshGammaConflictState() {
        if gammaConflictDemo != nil {
            return // safe-mode fixture: hold the seeded state
        }
        guard !safeMode, !topologyIsSettling, preferences.mayWriteGamma else {
            gammaConflictStreak = 0
            gammaConflictDetected = false
            gammaConflictApps = []
            return
        }
        // Require two consecutive dirty reads before declaring a conflict. A single dirty read is
        // ambiguous — waking from sleep or an ICC-profile change can momentarily leave the LUT
        // differing from what we last wrote. On a dirty read we drop that display's apply cache so
        // the reconcileColor that always follows this call re-writes our table (it would otherwise
        // skip an unchanged adjustment); a one-shot difference is then clean by the next check and
        // the streak resets. A persistent foreign writer re-dirties between our write and the next
        // read, so it still trips the banner within ~2 timer cycles — an acceptable steady-state delay.
        let dirty = gammaService.invalidateChangedTables(displays: displays)
        gammaConflictStreak = dirty ? gammaConflictStreak + 1 : 0
        let detected = gammaConflictStreak >= 2
        let wasDetected = gammaConflictDetected
        if detected, !wasDetected {
            gammaConflictBannerDismissed = false
        }
        gammaConflictDetected = detected
        // We can't ask the OS which process wrote the gamma table, so name any known gamma app
        // that's running as the likely cause.
        gammaConflictApps = detected ? GammaConflictApp.runningConflictingAppNames() : []
        // Log only the edges (detected / cleared), not every 60s poll while it persists.
        if detected, !wasDetected {
            let likely = gammaConflictApps.isEmpty ? "unknown app" : gammaConflictApps.joined(separator: ", ")
            AppLog.gamma.notice("Foreign gamma change detected (likely: \(likely, privacy: .public))")
        } else if !detected, wasDetected {
            AppLog.gamma.notice("Gamma conflict cleared")
        }
    }

    // MARK: - Schedule preview (scrub the curve to preview the screen's warmth)

    /// Scrub-preview the schedule: warm every gamma display to the curve's color at `minute` and
    /// drive each display's scheduled brightness/contrast to that time, so the user sees how the
    /// screen will look then. Temporary by design — `clearSchedulePreview` (called when the settings
    /// window reloads) restores the live values. The stored preferences are never touched, so
    /// nothing about the real schedule changes.
    ///
    /// - Parameter adoptClockMode: when true (the warmth curve's marker), scrubbing commits to the
    ///   warmth schedule by switching Warmth to Automatic — you're exploring the warmth curve. The
    ///   hardware charts pass false: scrubbing the brightness/contrast timeline previews the screen
    ///   but must not flip Warmth from Off/Fixed into Automatic as a side effect.
    func previewScheduleColor(atMinute minute: Int, adoptClockMode: Bool = true) {
        guard !preparedForTermination else { return }
        cancelScheduledColorUpdate()
        let clamped = minute.clamped(to: ControlRanges.minuteOfDay)
        schedulePreviewMinute = clamped
        // Scrubbing the warmth line commits to the schedule: adopt clock mode (from Off or Fixed),
        // so the preview reflects the schedule the user is now exploring. That mode change is real
        // and persists; the preview itself stays temporary.
        if adoptClockMode, preferences.colorMode != .clock {
            updateGlobalPreferences { preferences in
                preferences.colorMode = .clock
            }
            // updateGlobalPreferences → reconcileColor, which honors schedulePreviewMinute and
            // applies the preview.
        } else {
            applySchedulePreview(clamped)
        }
    }

    /// The hardware (brightness/contrast) charts' preview: the same shared preview, but it never
    /// adopts Warmth's clock mode — scrubbing a brightness timeline must not flip Warmth on. One
    /// entry point, so the policy can't be dropped at a call site.
    func previewHardwareSchedule(atMinute minute: Int) {
        previewScheduleColor(atMinute: minute, adoptClockMode: false)
    }

    /// End a schedule preview without restoring its captured live targets, for paths whose own
    /// settled replay re-applies the live state (topology refresh, preference replacement). The
    /// journal must end with the minute: a preview can begin while the barrier is held (capturing
    /// live targets, writing nothing), and a journal left active would make the next preview skip
    /// its capture and later restore that stale one.
    private func discardSchedulePreview() {
        if schedulePreviewMinute != nil {
            schedulePreviewMinute = nil
        }
        _ = hardwarePreviewJournal.end()
    }

    /// Drop any active schedule preview and restore the live color. Idempotent.
    func clearSchedulePreview() {
        guard schedulePreviewMinute != nil else {
            return
        }
        let hardwareEntries = hardwarePreviewJournal.end()
        schedulePreviewMinute = nil
        reconcileColor()
        restoreHardwarePreview(hardwareEntries)
    }

    private func applySchedulePreview(_ minute: Int) {
        // What to show is computed by the pure `SchedulePreview.plan`: the warmth, a preview
        // copy of the preferences carrying the *software* brightness component (stored prefs
        // are never touched), and the transient DDC writes for the hardware component. The
        // live (now) schedule is suspended while previewing (see `applyScheduledHardware`);
        // the transaction journal puts the captured live targets back when it ends.
        let plan = schedulePreviewPlan(at: minute)
        if !hardwarePreviewJournal.isActive {
            let calendar = Calendar.current
            let now = Date()
            let liveMinute = calendar.component(.hour, from: now) * 60
                + calendar.component(.minute, from: now)
            hardwarePreviewJournal.begin(
                liveTargets: currentPreviewTargets(from: plan),
                scheduledTargets: previewTargets(from: schedulePreviewPlan(at: liveMinute)),
                brightness: previewBrightness(from: plan, captureCurrent: true)
            )
        }
        hardwarePreviewJournal.updatePreviewTargets(previewTargets(from: plan))
        currentTemperature = plan.temperature
        guard !topologyIsSettling else {
            colorMessage = "Waiting for displays…"
            return
        }
        guard !safeMode || fakeDDCWrite != nil else {
            colorMessage = "Safe mode — preview not applied"
            return
        }
        if !safeMode {
            _ = gammaService.apply(displays: displays, preferences: plan.previewPreferences)
        }
        for write in plan.hardwareWrites {
            guard let display = displays.first(where: { $0.id == write.displayID }) else {
                continue
            }
            previewHardwareDDC(
                write.kind,
                value: write.value,
                label: write.kind == .brightness ? "brightness" : "contrast",
                for: display
            )
        }
        let warmthLabel = plan.temperature.map(KelvinFormatting.label(for:)) ?? "Off"
        colorMessage = "Preview · \(MinuteFormatting.label(for: minute)) · \(warmthLabel)"
    }

    /// Send a brightness/contrast value to a display's DDC firmware *without* persisting it — the
    /// transient path the schedule scrub-preview uses, so scrubbing the curve never rewrites the
    /// user's stored hardware prefs (unlike `setHardwareBrightness`/`setHardwareContrast`). Throttled
    /// under the same per-control key as the live drag, so a continuous scrub doesn't flood the I2C
    /// bus and the post-preview now-write cleanly supersedes any still-pending preview write.
    private func previewHardwareDDC(_ kind: DDCControlKind, value: Int, label: String, for display: DisplayInfo) {
        let key = HardwarePreviewKey(
            generation: topologyGeneration, routingID: display.id, persistentKey: display.key,
            control: kind == .brightness ? .brightness : .contrast
        )
        guard let entry = hardwarePreviewJournal.entries[key] else { return }
        let liveValue: Int? = switch kind {
        case .brightness: entry.brightness?.hardware
        case .contrast: entry.liveTarget
        }
        guard let liveValue else { return }
        runDDCCommand(
            kind: kind,
            label: label,
            display: display,
            value: value.clamped(to: ControlRanges.hardwarePercent),
            displayIndex: displayPreferences(for: display).ddcDisplayIndex,
            previewRestoreValue: liveValue
        )
    }

    private func schedulePreviewPlan(at minute: Int) -> SchedulePreview.Plan {
        SchedulePreview.plan(
            preferences: preferences,
            schedule: ColorSchedule.resolved(preferences: preferences),
            displays: displays.map { display in
                SchedulePreview.DisplayContext(
                    key: display.key,
                    id: display.id,
                    isBuiltIn: display.isBuiltIn,
                    isVirtual: display.isVirtual,
                    hasControllableBacklight: canUseNativeBrightness(display),
                    hasHardwareControl: canUseDDC(for: display),
                    dimmingMode: dimmingMode(for: display),
                    softwareFloor: softwareDimmingFloor(for: display)
                )
            },
            minuteOfDay: minute
        )
    }

    private func previewTargets(from plan: SchedulePreview.Plan) -> [HardwarePreviewKey: Int] {
        var targets: [HardwarePreviewKey: Int] = [:]
        for target in plan.scheduledTargets {
            guard let display = displays.first(where: { $0.id == target.displayID }) else { continue }
            let key = HardwarePreviewKey(
                generation: topologyGeneration,
                routingID: display.id,
                persistentKey: display.key,
                control: target.control
            )
            targets[key] = target.value
        }
        return targets
    }

    private func rebaseHardwarePreviewAndReapply() {
        guard let previewMinute = schedulePreviewMinute else { return }
        let calendar = Calendar.current
        let now = Date()
        let liveMinute = calendar.component(.hour, from: now) * 60
            + calendar.component(.minute, from: now)
        let livePlan = schedulePreviewPlan(at: liveMinute)
        hardwarePreviewJournal.rebaseLiveTargets(previewTargets(from: livePlan),
            brightness: previewBrightness(from: livePlan, captureCurrent: false))
        applySchedulePreview(previewMinute)
    }

    private func currentPreviewTargets(from plan: SchedulePreview.Plan) -> [HardwarePreviewKey: Int] {
        var targets = previewTargets(from: plan)
        for key in targets.keys {
            guard let display = displays.first(where: { $0.id == key.routingID && $0.key == key.persistentKey }) else {
                continue
            }
            targets[key] = key.control == .brightness
                ? Int((unifiedBrightness(for: display) * 100).rounded())
                : displayPreferences(for: display).hardwareContrast
        }
        return targets
    }

    /// Journal the exact components the preview will override. Reconstructing them from a
    /// rounded unified percent can change software dimming or an intentional mixed state.
    private func previewBrightness(
        from plan: SchedulePreview.Plan,
        captureCurrent: Bool
    ) -> [HardwarePreviewKey: HardwarePreviewJournal.Brightness] {
        var result: [HardwarePreviewKey: HardwarePreviewJournal.Brightness] = [:]
        for (key, target) in previewTargets(from: plan) where key.control == .brightness {
            guard let display = displays.first(where: { $0.id == key.routingID && $0.key == key.persistentKey }) else {
                continue
            }
            let routed = HybridBrightness.scheduledComponents(target: target,
                mode: dimmingMode(for: display), hasHardwareControl: canUseDDC(for: display),
                floor: softwareDimmingFloor(for: display))
            let saved = displayPreferences(for: display)
            result[key] = .init(
                hardware: routed.hardware.map { captureCurrent ? saved.hardwareBrightness : $0 },
                gamma: routed.gamma.map { captureCurrent ? saved.gammaBrightness : $0 }
            )
        }
        return result
    }

    private func restoreHardwarePreview(
        _ entries: [HardwarePreviewKey: HardwarePreviewJournal.Entry],
        restoreSoftwareBrightness: Bool = true
    ) {
        guard !topologyIsSettling else { return }
        for (key, entry) in entries {
            guard key.generation == topologyGeneration,
                  let display = displays.first(where: {
                      $0.id == key.routingID && $0.key == key.persistentKey
                  })
            else { continue }
            switch key.control {
            case .brightness:
                if let brightness = entry.brightness {
                    if let hardware = brightness.hardware {
                        setHardwareBrightness(hardware, for: display)
                    }
                    if restoreSoftwareBrightness, let gamma = brightness.gamma {
                        updateDisplayPreferences(for: display) { $0.gammaBrightness = gamma }
                    }
                } else if restoreSoftwareBrightness {
                    applyScheduledBrightness(entry.liveTarget, for: display)
                }
            case .contrast:
                setHardwareContrast(entry.liveTarget, for: display, syncAcrossDisplays: false)
            }
        }
    }

    /// Hide the gamma-conflict banner until another foreign gamma change is detected.
    func dismissGammaConflictBanner() {
        gammaConflictBannerDismissed = true
    }

    /// The banner shows only when a conflict is currently detected and not dismissed.
    var showsGammaConflictBanner: Bool {
        gammaConflictDetected && !gammaConflictBannerDismissed
    }

    private func startTimer() {
        timer?.invalidate()
        // `.common` mode so the schedule keeps advancing while a menu is tracking or a save/open
        // panel is up (the default runloop mode is suspended during those modal sessions).
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let previousTemperature = self.currentTemperature
                // Detection reads the LUT, so it must run before reconcileColor re-applies our table.
                self.refreshGammaConflictState()
                self.reconcileColor()
                // Log only the *automatic* clock advance (not manual drags, which never route
                // through this timer) so a bug report shows warmth changing on its own.
                if self.preferences.colorMode == .clock,
                   self.currentTemperature != previousTemperature,
                   let temperature = self.currentTemperature {
                    AppLog.gamma.notice("Scheduled warmth advanced to \(temperature, privacy: .public) K")
                }
                self.applyScheduledHardware()
            }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func cancelScheduledColorUpdate() {
        scheduledColorGeneration += 1
        scheduledColorTimer?.invalidate()
        scheduledColorTimer = nil
    }

    private func scheduleNextColorUpdate(from date: Date) {
        cancelScheduledColorUpdate()
        guard !topologyIsSettling, schedulePreviewMinute == nil,
              let delay = ColorSchedule.nextTemperatureUpdate(preferences: preferences, date: date)
        else { return }
        let generation = scheduledColorGeneration
        let timer = Timer(fire: date.addingTimeInterval(delay), interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                // An invalidated timer may already have queued this task. Preview, mode,
                // topology and termination changes must revoke it before it can re-arm.
                guard let self, self.scheduledColorGeneration == generation else { return }
                let previous = self.currentTemperature
                self.reconcileColor()
                if let temperature = self.currentTemperature, temperature != previous {
                    AppLog.gamma.debug("Scheduled warmth advanced to \(temperature, privacy: .public) K")
                }
            }
        }
        timer.tolerance = min(0.2, delay / 10)
        RunLoop.main.add(timer, forMode: .common)
        scheduledColorTimer = timer
    }

    /// Drive each display's scheduled brightness/contrast toward its day/night target.
    /// Called from the minute timer and after display/preference changes. The routing rules
    /// and the "only write when the target changes" tracking live in the pure
    /// `ScheduledHardware.plan`; this executes the writes it returns.
    /// - Parameter automatic: true for timer/wake/hotplug-driven runs (logged at `.notice`, so
    ///   an on-its-own change lands in a bug report); false when the user is editing a schedule
    ///   slider (logged at `.debug`, so a drag doesn't flood the report).
    func applyScheduledHardware(
        automatic: Bool = true,
        timelineRevisionPolicy: ScheduledHardware.TimelineRevisionPolicy = .emit
    ) {
        guard !displays.isEmpty, !topologyIsSettling else {
            return
        }
        // While a schedule preview is held it drives brightness/contrast to the previewed time;
        // don't let the live (now) schedule fight it. The preview transaction restores its
        // captured live targets once the preview ends.
        guard schedulePreviewMinute == nil else {
            return
        }
        let calendar = Calendar.current
        let now = Date()
        let schedule = ColorSchedule.resolved(preferences: preferences, date: now, calendar: calendar)
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)

        let contexts = displays.map { display in
            ScheduledHardware.DisplayContext(
                id: display.id,
                isBuiltIn: display.isBuiltIn,
                hasControllableBacklight: canUseNativeBrightness(display),
                hasControllableContrast: canUseDDC(for: display),
                preferences: displayPreferences(for: display)
            )
        }
        let (writes, state) = ScheduledHardware.plan(
            displays: contexts,
            schedule: schedule,
            minuteOfDay: minute,
            state: scheduledHardwareState,
            timelineRevisionPolicy: timelineRevisionPolicy
        )
        scheduledHardwareState = state

        for write in writes {
            guard let display = displays.first(where: { $0.id == write.displayID }) else {
                continue
            }
            let control = write.control == .brightness ? "brightness" : "contrast"
            if automatic {
                AppLog.schedule.notice("Schedule set \(control, privacy: .public) to \(write.target)% on \(display.name, privacy: .public)")
            } else {
                AppLog.schedule.debug("Schedule set \(control, privacy: .public) to \(write.target)% on \(display.name, privacy: .public)")
            }
            switch write.control {
            case .brightness:
                applyScheduledBrightness(write.target, for: display)
            case .contrast:
                setHardwareContrast(write.target, for: display, syncAcrossDisplays: false)
            }
        }
    }

    private func applyScheduledBrightness(_ value: Int, for display: DisplayInfo) {
        // The built-in backlight is macOS-managed (auto-brightness / ambient sensor). Forcing
        // a scheduled level onto it fights macOS and jumps the brightness on every launch, so
        // the schedule never drives it — not even the software zone of a hybrid opt-in. Only
        // built-ins with no backlight API at all fall through to software dimming below.
        if display.isBuiltIn, canUseNativeBrightness(display) {
            return
        }
        // AirPlay/virtual screens dim via the shade overlay (its own never-black cap lives in
        // ShadeController); the write rides the normal didSet → reconcileShades path.
        if display.isVirtual {
            updateDisplayPreferences(for: display) { displayPreferences in
                displayPreferences.gammaBrightness = value.clamped(to: ControlRanges.hardwarePercent)
            }
            return
        }
        // Wired panel: the target is a *unified* position, routed per dimming mode — DDC plus
        // the software zone in Automatic (a 20% night target lands below the notch instead of
        // clamping at DDC 0), DDC only in Monitor hardware, the floored software-only track in
        // Software dimming and on panels with no DDC path. The canonical split also heals any
        // mixed state the schedule encounters. Gamma rides didSet → reconcileColor.
        let (hardware, gamma) = HybridBrightness.scheduledComponents(
            target: value,
            mode: dimmingMode(for: display),
            hasHardwareControl: canUseDDC(for: display),
            floor: softwareDimmingFloor(for: display)
        )
        if let hardware {
            setHardwareBrightness(hardware, for: display)
        }
        if let gamma {
            updateDisplayPreferences(for: display) { displayPreferences in
                displayPreferences.gammaBrightness = gamma
            }
        }
    }

    /// Re-evaluate **one control's** schedule for a display immediately (the user toggled it on,
    /// dragged a day/night target, or changed how brightness is routed), bypassing the "unchanged
    /// target" guard so it applies now instead of at the next minute tick.
    ///
    /// Always per-control: brightness and contrast are independent channels, and these callers sit
    /// on drag paths (a chart handle, a target slider, the popup thumb). Clearing both would push a
    /// redundant contrast write down the I²C bus on every throttled tick of a brightness drag.
    func reapplySchedule(for display: DisplayInfo, control: ScheduledHardware.Control) {
        scheduledHardwareState.clear(displayID: display.id, control: control)
        // User-initiated (editing a schedule slider), so log the writes at .debug, not .notice.
        applyScheduledHardware(automatic: false)
    }

    /// Schedule enablement is a preview transaction boundary. End and restore captured live
    /// targets before changing ownership, so a disabled schedule reveals a matching manual value
    /// and an enabled sibling never joins a session without its own live snapshot.
    func setHardwareScheduleEnabled(
        _ enabled: Bool,
        for display: DisplayInfo,
        control: ScheduledHardware.Control
    ) {
        clearSchedulePreview()
        let changed = updateDisplayPreferences(for: display) { displayPreferences in
            switch control {
            case .brightness:
                displayPreferences.scheduleBrightness = enabled
            case .contrast:
                displayPreferences.scheduleContrast = enabled
            }
        }
        if changed {
            reapplySchedule(for: display, control: control)
        }
    }

    func setScheduledTarget(
        _ value: Int,
        keyPath: WritableKeyPath<DisplayPreferences, Int>,
        for display: DisplayInfo
    ) {
        let changed = updateDisplayPreferences(for: display) { displayPreferences in
            displayPreferences[keyPath: keyPath] = value
        }
        guard changed else { return }
        if schedulePreviewMinute != nil {
            rebaseHardwarePreviewAndReapply()
        } else {
            applyScheduledHardware(automatic: false)
        }
    }

    /// Re-split an active scheduled brightness target after a dimming-route/floor change. The
    /// target itself doesn't move, so the planner would otherwise suppress the write and keep
    /// using the old routing until the next phase transition.
    private func reapplyScheduledBrightnessAfterRoutingChange(for display: DisplayInfo) {
        guard isBrightnessScheduled(display) else {
            return
        }
        reapplySchedule(for: display, control: .brightness)
    }

    // MARK: - Scheduled brightness/contrast: the popup re-levels the active phase (like warmth)

    /// Whether the day/night brightness schedule currently governs this display — so the popup
    /// slider should re-level the active phase rather than write a manual value the schedule
    /// would overwrite at the next phase change. Mirrors the built-in-backlight exclusion in
    /// `applyScheduledBrightness` (macOS owns that backlight, so it's never scheduled).
    func isBrightnessScheduled(_ display: DisplayInfo) -> Bool {
        displayPreferences(for: display).scheduleBrightness
            && !(display.isBuiltIn && canUseNativeBrightness(display))
    }

    /// Whether the day/night contrast schedule currently governs this display. Contrast is
    /// DDC-only, so it also needs a working DDC path.
    func isContrastScheduled(_ display: DisplayInfo) -> Bool {
        displayPreferences(for: display).scheduleContrast
            && !display.isBuiltIn
            && canUseDDC(for: display)
    }

    /// The active phase's scheduled brightness as a unified 0…1 position — what the popup thumb
    /// binds to while scheduled. Reading the phase anchor (not the applied value) is what lets a
    /// drag track 1:1: the applied value would feed back on itself as each drag tick re-applies
    /// the schedule, the same reason warmth binds to `editableTemperature`, not the live color.
    func scheduledBrightnessPosition(for display: DisplayInfo) -> Double {
        let phase = ColorSchedule.currentPhase(preferences: preferences)
        return Double(displayPreferences(for: display).scheduledBrightness(for: phase)) / 100.0
    }

    /// Re-level the active phase's scheduled brightness to a unified position and re-apply now —
    /// a real, persisted schedule edit (like dragging the popup warmth slider re-warms the live
    /// phase), not a manual override the next phase transition would revert.
    func setScheduledPhaseBrightness(_ position01: Double, for display: DisplayInfo) {
        let target = Int((position01.clamped(to: 0...1) * 100).rounded())
        let phase = ColorSchedule.currentPhase(preferences: preferences)
        if updateDisplayPreferences(for: display, { $0.setScheduledBrightness(target, for: phase) }) {
            applyScheduledHardware(automatic: false)
        }
    }

    /// The active phase's scheduled contrast (a DDC percent) — the popup thumb value while
    /// contrast is scheduled.
    func scheduledContrastValue(for display: DisplayInfo) -> Int {
        let phase = ColorSchedule.currentPhase(preferences: preferences)
        return displayPreferences(for: display).scheduledContrast(for: phase)
    }

    /// Re-level the active phase's scheduled contrast and re-apply now — the contrast analogue of
    /// `setScheduledPhaseBrightness`.
    func setScheduledPhaseContrast(_ value: Int, for display: DisplayInfo) {
        let phase = ColorSchedule.currentPhase(preferences: preferences)
        if updateDisplayPreferences(for: display, { $0.setScheduledContrast(value, for: phase) }) {
            applyScheduledHardware(automatic: false)
        }
    }

    private func seedMissingDisplayPreferences() {
        var next = preferences
        var changed = false
        var externalIndex = 1

        for display in displays {
            if next.displayPreferences[display.key] == nil {
                // Carry settings forward from the old display-ID key (pre stable-identity
                // builds) when this monitor is still on the same ID this session, so the
                // switch to a stable key doesn't reset the user's brightness/contrast/color.
                let legacyKey = String(display.id)
                if legacyKey != display.key, let legacy = next.displayPreferences[legacyKey] {
                    next.displayPreferences[display.key] = legacy
                    next.displayPreferences[legacyKey] = nil
                } else {
                    var displayPreferences = DisplayPreferences()
                    displayPreferences.ddcDisplayIndex = display.isBuiltIn ? 1 : externalIndex
                    // `dimmingMode` stays unset: `dimmingMode(for:)` resolves the per-kind
                    // default (externals hybrid, built-in hardware-only).
                    next.displayPreferences[display.key] = displayPreferences
                }
                changed = true
            }

            // Only real (DDC-capable) externals advance the ddcctl fallback index. The built-in and
            // AirPlay/virtual displays never take the ddcctl path, so counting them would push the
            // number ddcctl assigns to the wired monitors that sort after them — e.g. an AirPlay
            // display between two wired ones would shift the second wired monitor's index by one.
            if !display.isBuiltIn, !display.isVirtual {
                externalIndex += 1
            }
        }

        if changed {
            preferences = next.normalized()
        }
    }

    /// Fold legacy built-in dimming state into the built-in's real default: the backlight.
    ///
    /// The normalization rules live in the pure `BuiltInDimming.normalized` (see there for the
    /// history); this applies them to every built-in whose slider currently drives the real
    /// backlight (`.hardwareOnly`). Built-ins with no backlight API (still `.softwareOnly`) or
    /// an explicit software choice are left untouched. Runs inside the topology deferral, so the
    /// caller's single final reconcile applies the result.
    private func reconcileBuiltInDimming() {
        var next = preferences
        var changed = false

        for display in displays where display.isBuiltIn {
            guard let displayPreferences = next.displayPreferences[display.key],
                  brightnessControlKind(for: display) == .hardwareOnly,
                  let normalization = BuiltInDimming.normalized(displayPreferences)
            else {
                continue
            }
            next.displayPreferences[display.key] = normalization.preferences
            changed = true
        }

        if changed {
            preferences = next.normalized()
        }
    }

    private func runDDCCommand(
        kind: DDCControlKind,
        label: String,
        display: DisplayInfo,
        value: Int,
        displayIndex: Int,
        previewRestoreValue: Int? = nil
    ) {
        guard canUseDDC(for: display) else {
            reportDDCStatus(ddcUnavailableMessage(for: display))
            return
        }
        guard !safeMode || fakeDDCWrite != nil else {
            reportDDCStatus("Safe mode — DDC not sent")
            return
        }
        guard let connection = currentDDCConnection(for: display) else {
            return
        }

        let displayName = display.name
        let control = switch kind {
        case .brightness: "brightness"
        case .contrast: "contrast"
        }
        let key = DDCWriteKey(connection: connection, control: control)
        let request = DDCRequest(kind: kind, value: value, display: display, displayIndex: displayIndex)
        var entry: DDCPreviewEntry?
        if let previewRestoreValue {
            var restore = request
            restore.value = previewRestoreValue
            let tracking = previewDDCRestores[key]?.entry ?? DDCPreviewEntry()
            previewDDCRestores[key] = DDCPreviewRestore(request: restore, entry: tracking)
            entry = tracking
        } else {
            // A newer live command supersedes the preview's captured value. It discharges
            // the obligation only when the scheduler reports a settled successful write.
            previewDDCRestores[key]?.request = request
        }
        let operation = ddcOperation(request, connection: connection)
        ddcWriteScheduler.schedule(
            key: key,
            operation: { [entry] in
                entry?.markEntered()
                try operation()
            }
        ) { [weak self] outcome in
            if case .succeeded = outcome, previewRestoreValue == nil {
                self?.previewDDCRestores.removeValue(forKey: key)
            }
            self?.recordDDCCompletion(
                key: key,
                value: value,
                outcome: outcome
            )
            switch outcome {
            case .failed(let failureMessage):
                AppLog.ddc.error("\(label, privacy: .public) write failed on \(displayName, privacy: .public): \(failureMessage, privacy: .public)")
                if let self {
                    let control: ScheduledHardware.Control = switch kind {
                    case .brightness: .brightness
                    case .contrast: .contrast
                    }
                    self.scheduledHardwareState.clear(displayID: display.id, control: control)
                    self.reportDDCStatus("\(label.capitalized) failed on \(displayName): \(failureMessage)", immediate: true)
                }
            case .succeeded:
                // Per-write success is drag-frequency, so .debug (streamable, not persisted).
                AppLog.ddc.debug("Wrote \(label, privacy: .public) \(value)% to \(displayName, privacy: .public)")
                self?.reportDDCStatus("Applied \(label) \(value)% to \(displayName)")
            }
        }
    }

    private func ddcOperation(_ request: DDCRequest, connection: DDCConnectionToken) -> DDCWriteScheduler.Operation {
        let backend = ddcBackend
        let fakeDDCWrite = fakeDDCWrite
        let isConnectionValid = ddcWriteScheduler.validityCheck(for: connection)
        return {
            if let fakeDDCWrite {
                try fakeDDCWrite(request.kind, request.value, request.display)
                return
            }
            switch request.kind {
            case .brightness:
                try backend.setBrightness(request.value, display: request.display, fallbackIndex: request.displayIndex,
                                          isConnectionValid: isConnectionValid)
            case .contrast:
                try backend.setContrast(request.value, display: request.display, fallbackIndex: request.displayIndex,
                                        isConnectionValid: isConnectionValid)
            }
        }
    }

    private func ddcConnectionToken(_ display: DisplayInfo) -> DDCConnectionToken {
        DDCConnectionToken(
            generation: topologyGeneration,
            routingID: display.id,
            effectiveID: display.effectiveID,
            persistentKey: display.key
        )
    }

    private func currentDDCConnection(for display: DisplayInfo) -> DDCConnectionToken? {
        guard !topologyIsSettling,
              displays.contains(where: {
                  $0.id == display.id
                      && $0.effectiveID == display.effectiveID
                      && $0.key == display.key
              })
        else {
            return nil
        }
        return ddcConnectionToken(display)
    }

    func ddcFailure(for display: DisplayInfo, control: String) -> DDCWriteFailure? {
        guard let connection = currentDDCConnection(for: display) else { return nil }
        return ddcWriteFailures[DDCWriteKey(connection: connection, control: control)]
    }

    func retryDDC(for display: DisplayInfo, control: String) {
        switch control {
        case "brightness", "b":
            applyBrightness(for: display)
        case "contrast", "c":
            applyContrast(for: display)
        case "volume":
            applyVolume(for: display)
        default:
            break
        }
    }

    private func recordDDCCompletion(
        key: DDCWriteKey,
        value: Int,
        outcome: DDCWriteScheduler.Outcome
    ) {
        let completion: DDCWriteJournal.Completion = switch outcome {
        case .succeeded: .accepted
        case .failed(let message): .failed(message)
        }
        let change = ddcWriteJournal.complete(key: key, desiredValue: value, completion: completion)
        if change.failuresChanged {
            ddcWriteFailures = ddcWriteJournal.failures
        }
        if change.beganFailureEpisode {
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: "Couldn't apply \(key.control). Retry is available.",
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    }

    /// Why a DDC write to this display was skipped. The old text here was the backend's *name*
    /// ("Native DDC"), which read as a non-sequitur in the status line — say what's actually
    /// wrong with this display instead.
    private func ddcUnavailableMessage(for display: DisplayInfo) -> String {
        display.isBuiltIn
            ? "Built-in displays do not use DDC"
            : "\(display.name) doesn't expose DDC on this connection"
    }

    /// Publish a DDC status line without re-rendering the world on every write. `ddcMessage`
    /// is `@Published`, and `objectWillChange` is object-level — so the old per-write
    /// "Applying… / Applied…" pair invalidated every observing view ~40×/s during a drag,
    /// a hidden contributor to slider lag. Successes coalesce on a short trailing window
    /// (the settled value still lands); failures publish immediately.
    private func reportDDCStatus(_ message: String, immediate: Bool = false) {
        pendingDDCMessage?.cancel()
        pendingDDCMessage = nil
        if immediate {
            if ddcMessage != message {
                ddcMessage = message
            }
            return
        }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingDDCMessage = nil
                if self.ddcMessage != message {
                    self.ddcMessage = message
                }
            }
        }
        pendingDDCMessage = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }
}

/// What a display's everyday Brightness slider drives (see
/// `AppStore.brightnessControlKind(for:)`), so the popup and the detail pane render the
/// same track for the same display.
enum BrightnessControlKind: Equatable {
    /// Unified two-zone track: hardware above the handoff notch, software (gamma) below.
    case hybrid
    /// Hardware only — DDC 0–100, or the built-in backlight.
    case hardwareOnly
    /// Software only — the whole track maps to gamma floor…100.
    case softwareOnly
    /// AirPlay/virtual: the shade overlay, 0–100.
    case shade
    /// No working path (non-DDC external in Monitor-hardware mode): disabled slider + hint.
    case unavailable
}

/// CoreGraphics display-reconfiguration callback (C calling convention, so it can't
/// capture context). The `AppStore` arrives via the registered context pointer; we
/// forward to it on the main actor.
private func displayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else {
        return
    }
    let store = Unmanaged<AppStore>.fromOpaque(userInfo).takeUnretainedValue()
    RunLoop.main.perform(inModes: [.common, .modalPanel]) {
        MainActor.assumeIsolated { store.scheduleDisplayRefresh() }
    }
}
