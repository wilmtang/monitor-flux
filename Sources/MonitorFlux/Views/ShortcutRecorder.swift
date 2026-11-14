// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Carbon.HIToolbox
import AppKit
import SwiftUI

/// Records a global keyboard shortcut: click to arm, then press a combo (with at least one
/// modifier, so a bare key can't be globally swallowed). Escape cancels; ✕ clears.
///
/// Capture uses an app-level local `NSEvent` monitor rather than an NSView in the responder
/// chain: SwiftUI doesn't reliably route key events to an embedded NSView, but a local
/// monitor sees every key the app receives — including ⌘ combos, which arrive as keyDown
/// events here before they're turned into menu key-equivalents.
///
/// Media keys need a second capture path. The media-key `CGEventTap` is a session tap at the
/// head of the queue, so a combo that already has a binding is consumed there and never reaches
/// any `NSEvent` monitor — which made an assigned media key impossible to reassign. While armed,
/// the recorder therefore also claims the tap (`AppStore.beginRecordingShortcut`), which routes
/// the resolved key here and swallows it. The monitor still covers the tap-is-off case.
struct ShortcutRecorder: View {
    @EnvironmentObject private var store: AppStore
    let label: String
    /// The action's name for its controls' accessibility labels; defaults to `label`.
    var accessibilityName: String?
    var icon: String?
    var suggestedShortcut: GlobalShortcut?
    var mediaShortcut: MediaKeyShortcut?
    /// This action's conflict, shown as a `WarningCard` under the row (not only on hover).
    var conflict: HotkeyConflictPresentation.Notice?
    @Binding var shortcut: ShortcutBinding?

    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var recordingToken: ShortcutRecordingSession.Token?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row
            // Scoped to this action and visible without hover. Hidden while recording, when
            // the shortcut is about to change anyway.
            if let conflict, !isRecording {
                WarningCard(title: conflict.title, message: conflict.message) {
                    EmptyView()
                }
            }
        }
        .onDisappear(perform: stop)
    }

    private var row: some View {
        HStack(spacing: 8) {
            if let icon {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            Text(label)
            Spacer()
            Button {
                toggle()
            } label: {
                shortcutLabel
                    .frame(minWidth: 104, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isRecording ? "Press a shortcut, or Escape to cancel" : "Click to record a shortcut")
            .accessibilityLabel(ShortcutRowAccessibility.recorderLabel(action: accessibilityName ?? label))
            .accessibilityValue(ShortcutRowAccessibility.recorderValue(
                isRecording: isRecording,
                shortcut: shortcut,
                defaultMedia: mediaShortcut,
                conflictTitle: conflict?.title
            ))

            Menu {
                if let mediaShortcut {
                    Button("Reset to default (\(mediaShortcut.displayString))") {
                        stop()
                        shortcut = nil
                    }
                    .disabled(shortcut == nil)
                }
                if let suggestedShortcut {
                    Button("Use suggested keyboard shortcut (\(suggestedShortcut.displayString))") {
                        stop()
                        shortcut = .keyboard(suggestedShortcut)
                    }
                }
                Button(mediaShortcut == nil ? "Clear" : "Disable", role: .destructive) {
                    stop()
                    shortcut = mediaShortcut == nil ? nil : .disabled
                }
                .disabled((mediaShortcut == nil && shortcut == nil) || shortcut?.isDisabled == true)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(isRecording)
            .accessibilityLabel(ShortcutRowAccessibility.menuLabel(action: accessibilityName ?? label))
        }
    }

    /// The recorder's trailing affordance: a pill while arming, the shortcut as individual
    /// key-caps once set, and a dashed "Record" slot when empty — cleaner and more native than
    /// the old monospace "⌘⌥B" / "Not set — record" run.
    @ViewBuilder
    private var shortcutLabel: some View {
        if isRecording {
            Text("Press keys…")
                .zoomFont(.callout)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.accentColor))
        } else if let tokens = displayedTokens {
            HStack(spacing: 3) {
                ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                    keyCap(token)
                }
            }
        } else {
            HStack(spacing: 4) {
                Image(systemName: "plus.circle")
                Text("Record")
            }
            .zoomFont(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule().strokeBorder(
                    Color.primary.opacity(0.18),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 2])
                )
            )
        }
    }

    private var displayedTokens: [String]? {
        if shortcut?.isDisabled == true {
            return nil
        }
        if let shortcut {
            return shortcut.displayTokens
        }
        if let mediaShortcut {
            return mediaShortcut.displayTokens
        }
        return nil
    }

    /// One keyboard key-cap: a rounded, slightly raised tile like the shortcut chips in
    /// System Settings.
    private func keyCap(_ token: String) -> some View {
        Text(token)
            .zoomFont(size: 12, weight: .semibold, design: .rounded)
            .frame(minWidth: 18)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.14)))
            )
    }

    private func toggle() {
        if isRecording {
            stop()
        } else {
            start()
        }
    }

    /// Commit a resolved media key, from either capture path (the tap while it's active, or the
    /// local monitor when it isn't).
    private func record(_ media: MediaKeyShortcut) {
        if mediaShortcut?.matches(
            keyCode: media.keyCode,
            control: media.control,
            shift: media.shift,
            command: media.command,
            option: media.option
        ) == true {
            // This action already uses that media key path; leave the custom override
            // empty so the built-in binding remains visible and active.
            shortcut = nil
        } else {
            // User is assigning a different media key to this action.
            shortcut = .media(media)
        }
        stop()
    }

    private func start() {
        if !UITestPresentation.isEnabled {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.keyWindow?.makeKey()
        }
        isRecording = true
        // Claim the media-key tap for the duration, so an *already bound* combo can be
        // reassigned instead of being consumed by its current action.
        recordingToken = store.beginRecordingShortcut(
            onCancel: { finishLocally() },
            onRecord: { media in record(media) }
        )
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .systemDefined]) { event in
            if let media = Self.mediaShortcut(from: event) {
                record(media)
                // Swallow managed media keys while recording so testing a binding doesn't
                // also change brightness or volume underneath the recorder.
                return nil
            }

            // A dedicated brightness key arriving as a plain keyDown (modern Apple silicon, codes
            // 144/145) is not an ordinary key — never record it as a Carbon keyboard shortcut.
            // Every managed combo resolves to a media binding above, so this is just a safety net
            // that passes anything unresolved through to the system untouched.
            if event.type == .keyDown,
               MediaKey.code(forVirtualKeyCode: Int(event.keyCode)) != nil {
                return event
            }

            guard event.type == .keyDown else {
                return event
            }
            if event.keyCode == UInt16(kVK_Escape) {
                stop()
                return nil
            }
            guard let recorded = Self.recordedShortcut(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags
            ) else {
                return event
            }
            shortcut = .keyboard(recorded)
            stop()
            return nil
        }
    }

    private func stop() {
        if let recordingToken {
            store.endRecordingShortcut(recordingToken)
        }
        finishLocally()
    }

    /// Tear down only this row's AppKit/SwiftUI state. Store-driven takeover/focus cancellation
    /// uses this without attempting to end the new owner's token.
    private func finishLocally() {
        recordingToken = nil
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }

    nonisolated static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var carbon: UInt32 = 0
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }

    nonisolated static func recordedShortcut(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> GlobalShortcut? {
        let modifiers = carbonModifiers(from: modifierFlags)
        // Require a modifier so a bare key isn't registered (it would be swallowed
        // globally). Let unmodified keys pass through to the app unchanged.
        guard modifiers != 0 else {
            return nil
        }
        return GlobalShortcut(keyCode: UInt32(keyCode), carbonModifiers: modifiers)
    }

    static func mediaShortcut(from event: NSEvent) -> MediaKeyShortcut? {
        switch event.type {
        case .systemDefined:
            // Classic aux-button media keys (volume, and brightness on older Macs / external USB
            // keyboards): the key code and press/release state are packed into `data1`.
            guard event.subtype.rawValue == 8 else {
                return nil
            }
            return mediaShortcut(data1: event.data1, modifierFlags: event.modifierFlags)
        case .keyDown:
            // Modern Apple silicon delivers the dedicated brightness keys as ordinary keyDown
            // events (virtual key codes 144/145), not NSSystemDefined. Map them onto the same
            // media-key codes so recording a brightness key produces a media binding — mirroring
            // the live tap's `resolveMediaKey`, which already handles both delivery paths.
            guard let code = MediaKey.code(forVirtualKeyCode: Int(event.keyCode)) else {
                return nil
            }
            return mediaShortcut(code: code, modifierFlags: event.modifierFlags)
        default:
            return nil
        }
    }

    nonisolated static func mediaShortcut(data1: Int, modifierFlags: NSEvent.ModifierFlags) -> MediaKeyShortcut? {
        let keyCode = Int((data1 & 0xFFFF_0000) >> 16)
        let keyFlags = data1 & 0x0000_FFFF
        let isKeyDown = ((keyFlags & 0xFF00) >> 8) == 0x0A
        guard isKeyDown else {
            return nil
        }
        return mediaShortcut(code: keyCode, modifierFlags: modifierFlags)
    }

    /// Build a media-key shortcut from an already-resolved `MediaKey` code, applying the rule
    /// shared by both delivery paths: only managed keys (brightness / volume) are bindable.
    /// ⌥ records like any other modifier — it's how fine-adjustment combos are assigned; an ⌥
    /// combo that stays unbound still passes through to macOS at runtime.
    nonisolated static func mediaShortcut(code: Int, modifierFlags: NSEvent.ModifierFlags) -> MediaKeyShortcut? {
        guard MediaKey.managed.contains(code) else {
            return nil
        }
        return MediaKeyShortcut(
            keyCode: code,
            control: modifierFlags.contains(.control),
            shift: modifierFlags.contains(.shift),
            command: modifierFlags.contains(.command),
            option: modifierFlags.contains(.option)
        )
    }
}
