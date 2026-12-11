// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import ApplicationServices
import CoreGraphics

/// Intercepts the keyboard's brightness and volume keys with a `CGEventTap` and routes bound
/// shortcuts to the app. Requires Accessibility permission, since taps that swallow HID events
/// are privileged.
///
/// Two delivery paths are normalized onto the same media-key codes — which one fires depends on
/// the keyboard, not just the Mac:
/// - Volume — and brightness from **external USB keyboards** — arrives in an `NSSystemDefined`
///   aux-button event, with the key code in `data1`.
/// - The **built-in keyboard** (modern Apple silicon) sends its dedicated brightness keys as
///   ordinary `keyDown`/`keyUp` events (virtual key codes 144/145, Fn flag set), *not* as
///   `NSSystemDefined` — so the tap has to watch the keyboard event types too, or built-in
///   brightness keys are never seen.
enum MediaKey {
    static let soundUp = 0
    static let soundDown = 1
    static let brightnessUp = 2
    static let brightnessDown = 3

    static let managed: Set<Int> = [soundUp, soundDown, brightnessUp, brightnessDown]

    /// Virtual key codes the **built-in keyboard's** dedicated brightness keys emit as plain
    /// `keyDown`/`keyUp` events (modern Apple silicon, Fn flag set); external USB keyboards send
    /// `NSSystemDefined` instead. Mapped onto the brightness media-key codes so the binding
    /// lookup, OSD, and DDC routing are identical regardless of how macOS delivered the key.
    static let brightnessUpVirtualKeyCode = 144
    static let brightnessDownVirtualKeyCode = 145

    /// The media-key code for a dedicated-brightness-key virtual key code, or nil if it's an
    /// ordinary key the tap should ignore.
    static func code(forVirtualKeyCode keyCode: Int) -> Int? {
        switch keyCode {
        case brightnessUpVirtualKeyCode: return brightnessUp
        case brightnessDownVirtualKeyCode: return brightnessDown
        default: return nil
        }
    }
}

/// The CoreGraphics calls behind the media-key tap. Injectable so lifecycle tests can stand a
/// plain `CFMachPort` in for the tap — ordinary tests must never create a real event tap.
struct MediaKeyTapIO {
    var isTrusted: () -> Bool
    /// Create the tap (CoreGraphics normally creates it enabled; `start()` enables it explicitly
    /// once its source is scheduled), delivering events with `userInfo` as the refcon.
    var createTap: (_ userInfo: UnsafeMutableRawPointer) -> CFMachPort?
    var setEnabled: (CFMachPort, Bool) -> Void
    var isEnabled: (CFMachPort) -> Bool

    static var system: MediaKeyTapIO {
        MediaKeyTapIO(
            isTrusted: { AXIsProcessTrusted() },
            createTap: { userInfo in
                // keyDown/keyUp catch the modern brightness keys (virtual codes 144/145);
                // NSSystemDefined catches volume (and brightness on older Macs). Session tap,
                // since the brightness keys are synthesized above the HID layer and never reach
                // a `.cghidEventTap`.
                let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
                    | CGEventMask(1 << CGEventType.keyUp.rawValue)
                    | CGEventMask(1 << CGEventType.nsSystemDefined)
                return CGEvent.tapCreate(
                    tap: .cgSessionEventTap,
                    place: .headInsertEventTap,
                    options: .defaultTap,
                    eventsOfInterest: mask,
                    callback: mediaKeyTapCallback,
                    userInfo: userInfo
                )
            },
            setEnabled: { CGEvent.tapEnable(tap: $0, enable: $1) },
            isEnabled: { CGEvent.tapIsEnabled(tap: $0) }
        )
    }
}

/// The tap's refcon. The installed tap retains it, so CoreGraphics never holds a pointer to the
/// service itself; an event racing the service's release finds nil and passes through.
private final class MediaKeyTapRelay {
    weak var service: KeyboardControlService?
    init(_ service: KeyboardControlService) { self.service = service }
}

/// The native tap resources one service owns. A plain (nonisolated) class so its `deinit` can
/// tear down a still-installed tap when the service goes away — the main-actor service's
/// nonisolated deinit cannot touch them. Only the service mutates it, on the main actor.
private final class MediaKeyTapHandles {
    private let setEnabled: (CFMachPort, Bool) -> Void
    private(set) var tap: CFMachPort?
    private(set) var source: CFRunLoopSource?
    private var context: Unmanaged<MediaKeyTapRelay>?

    init(setEnabled: @escaping (CFMachPort, Bool) -> Void) {
        self.setEnabled = setEnabled
    }

    deinit {
        tearDown()
    }

    func install(tap: CFMachPort, source: CFRunLoopSource, context: Unmanaged<MediaKeyTapRelay>) {
        self.tap = tap
        self.source = source
        self.context = context
    }

    /// Disable, unschedule, and invalidate before releasing the refcon, so no callback can run
    /// with it afterwards. Idempotent.
    func tearDown() {
        if let tap {
            setEnabled(tap, false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
        tap = nil
        source = nil
        context?.release()
        context = nil
    }
}

@MainActor
final class KeyboardControlService {
    private(set) var isActive = false
    private let io: MediaKeyTapIO
    private let handles: MediaKeyTapHandles
    /// Media keys whose key-down we handled, so we swallow only their matching key-up.
    /// Without this, a key we let through (e.g. volume on a speakerless monitor) would have
    /// its key-up swallowed anyway, handing the system an unbalanced down-without-up.
    private var ownedKeys: Set<Int> = []
    /// Recording can finish on the first down. Keep swallowing the rest of that press.
    private var recordedKeys: Set<Int> = []

    /// Active media-key bindings. When a media key matches an entry here, the corresponding
    /// `HotKeyAction` fires via `onAction`; unbound keys pass through to macOS.
    /// Populated by `AppStore.refreshHotKeys()` whenever preferences change.
    var mediaBindings: [MediaKeyShortcut: HotKeyAction] = [:]

    /// Fired when an active media-key binding matches. Returns whether the key was handled.
    var onAction: ((HotKeyAction) -> Bool)?

    /// Set while a shortcut recorder is armed. The tap sits ahead of every app, so a combo that
    /// already has a binding would otherwise be consumed here and never reach the recorder's
    /// `NSEvent` monitor — making an assigned media key impossible to reassign. While this is
    /// non-nil the key is handed to the recorder and swallowed instead of dispatched, so testing
    /// a combination can't also move brightness or volume.
    var onRecordShortcut: ((MediaKeyShortcut) -> Void)?

    init(io: MediaKeyTapIO = .system) {
        self.io = io
        handles = MediaKeyTapHandles(setEnabled: io.setEnabled)
    }

    var hasAccessibilityPermission: Bool {
        io.isTrusted()
    }

    /// The installed tap's run-loop source, for lifecycle tests.
    var installedRunLoopSource: CFRunLoopSource? { handles.source }

    /// Opens the Accessibility prompt so the user can grant permission.
    func requestAccessibilityPermission() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Install and enable the tap. Restartable after `stop()`; a tap the system disabled is
    /// torn down and recreated.
    @discardableResult
    func start() -> Bool {
        if isActive {
            if let tap = handles.tap, io.isEnabled(tap) {
                return true
            }
            stop()
        }
        guard io.isTrusted() else {
            AppLog.keyboard.notice("Media-key tap not started: Accessibility not granted")
            return false
        }

        let context = Unmanaged.passRetained(MediaKeyTapRelay(self))
        guard let tap = io.createTap(context.toOpaque()) else {
            context.release()
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            // Same order as `tearDown`: no callback can use the refcon once it's released.
            io.setEnabled(tap, false)
            CFMachPortInvalidate(tap)
            context.release()
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        io.setEnabled(tap, true)
        handles.install(tap: tap, source: source, context: context)
        isActive = true
        AppLog.keyboard.notice("Media-key tap started")
        return true
    }

    /// The explicit end of the tap: disable, remove, and invalidate it, then release its
    /// callback context. Idempotent; `start()` may install a fresh tap afterwards. If the
    /// service is released without this, `MediaKeyTapHandles` performs the same teardown.
    func stop() {
        let wasActive = isActive
        handles.tearDown()
        ownedKeys.removeAll()
        recordedKeys.removeAll()
        isActive = false
        if wasActive {
            AppLog.keyboard.notice("Media-key tap stopped")
        }
    }

    func reEnableAfterDisable() {
        if let tap = handles.tap {
            io.setEnabled(tap, true)
            // The system disables the tap if our callback is ever too slow — worth a persisted
            // breadcrumb, since it means media keys briefly stopped routing.
            AppLog.keyboard.notice("Media-key tap re-enabled after system disable")
        }
    }

    /// Handle a media-key press, remembering whether we owned it so the matching key-up is
    /// swallowed iff the key-down was. Returns true when handled (the tap swallows the down).
    func handleKeyDown(keyCode: Int, control: Bool, shift: Bool, command: Bool, option: Bool = false) -> Bool {
        if recordedKeys.contains(keyCode) {
            return true
        }
        if let onRecordShortcut {
            recordedKeys.insert(keyCode)
            onRecordShortcut(MediaKeyShortcut(
                keyCode: keyCode, control: control, shift: shift, command: command, option: option
            ))
            return true
        }
        let handled = handle(keyCode: keyCode, control: control, shift: shift, command: command, option: option)
        if handled {
            ownedKeys.insert(keyCode)
        } else {
            ownedKeys.remove(keyCode)
        }
        return handled
    }

    /// Swallow a key-up only if we handled its key-down.
    func consumeKeyUp(keyCode: Int) -> Bool {
        let wasRecorded = recordedKeys.remove(keyCode) != nil
        let wasHandled = ownedKeys.remove(keyCode) != nil
        return wasRecorded || wasHandled
    }

    /// Returns true when MonitorFlux handled the key (so the tap swallows the event).
    func handle(keyCode: Int, control: Bool, shift: Bool, command: Bool = false, option: Bool = false) -> Bool {
        let incoming = MediaKeyShortcut(keyCode: keyCode, control: control, shift: shift, command: command, option: option)
        guard let action = mediaBindings[incoming] else {
            return false
        }
        // Fail closed: with no handler wired we haven't actually acted on the key, so let it fall
        // through to macOS rather than swallowing it into the void.
        return onAction?(action) ?? false
    }
}

private extension CGEventType {
    /// `NSSystemDefined` events (media keys) have CGEventType raw value 14.
    static var nsSystemDefined: UInt32 { 14 }
}

/// A media key resolved from a tapped event: the `MediaKey` code and whether it's the press.
private struct ResolvedMediaKey {
    let code: Int
    let isKeyDown: Bool
}

/// Normalize a tapped event into a `MediaKey` press/release, from either delivery path, or nil if
/// it isn't a key we handle. Pulling both paths through one code keeps the binding lookup identical
/// whether brightness arrived as a `keyDown` (modern Apple silicon) or an `NSSystemDefined` aux key.
private func resolveMediaKey(type: CGEventType, event: CGEvent) -> ResolvedMediaKey? {
    switch type.rawValue {
    case CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue:
        // Modern brightness keys: dedicated keys reported as ordinary key events (codes 144/145).
        let virtualKeyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        guard let code = MediaKey.code(forVirtualKeyCode: virtualKeyCode) else {
            return nil
        }
        return ResolvedMediaKey(code: code, isKeyDown: type.rawValue == CGEventType.keyDown.rawValue)
    case CGEventType.nsSystemDefined:
        // Classic aux-button media keys (volume, and brightness on older Macs): code + state in data1.
        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 else {
            return nil
        }
        let data1 = nsEvent.data1
        let code = Int((data1 & 0xFFFF_0000) >> 16)
        guard MediaKey.managed.contains(code) else {
            return nil
        }
        let isKeyDown = (((data1 & 0x0000_FFFF) & 0xFF00) >> 8) == 0x0A
        return ResolvedMediaKey(code: code, isKeyDown: isKeyDown)
    default:
        return nil
    }
}

private func mediaKeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // The tap's source is scheduled on the main run loop, so callbacks arrive on the main thread.
    guard let refcon else {
        return Unmanaged.passUnretained(event)
    }
    nonisolated(unsafe) let relayPointer = refcon
    guard let service = MainActor.assumeIsolated({
        Unmanaged<MediaKeyTapRelay>.fromOpaque(relayPointer).takeUnretainedValue().service
    }) else {
        return Unmanaged.passUnretained(event)
    }

    // The system disables the tap if our callback is ever too slow; re-enable it.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { service.reEnableAfterDisable() }
        return Unmanaged.passUnretained(event)
    }

    // Most events (ordinary typing) aren't ours — bail before reading modifiers.
    guard let media = resolveMediaKey(type: type, event: event) else {
        return Unmanaged.passUnretained(event)
    }

    let flags = event.flags
    let controlHeld = flags.contains(.maskControl)
    let shiftHeld = flags.contains(.maskShift)
    let optionHeld = flags.contains(.maskAlternate)
    let commandHeld = flags.contains(.maskCommand)

    // ⌥ is part of the binding lookup (fine adjustments bind ⌥ variants). An ⌥ combo that
    // matches nothing still falls through to macOS below, because `handle` only swallows keys
    // with an active binding. With fine adjustments OFF that's every ⌥ combo — ⌥ + brightness
    // keeps opening Displays settings and ⌥⇧ + brightness stays the native built-in fine step.
    // With them ON, those combos are bound and swallowed: ⌥⇧ + brightness becomes the *warmth*
    // fine step, mirroring ⇧ + brightness = warmth.
    // Act on key-down; swallow the matching key-up only if we owned the down, so a key we
    // let through (e.g. volume on a speakerless monitor) reaches the system as a balanced pair.
    let handled = MainActor.assumeIsolated {
        media.isKeyDown
            ? service.handleKeyDown(
                keyCode: media.code,
                control: controlHeld,
                shift: shiftHeld,
                command: commandHeld,
                option: optionHeld
            )
            : service.consumeKeyUp(keyCode: media.code)
    }

    return handled ? nil : Unmanaged.passUnretained(event)
}
