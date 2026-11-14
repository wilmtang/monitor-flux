// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

enum HotkeyConflictPresentation {
    /// What the Keyboard pane shows under an affected recorder row, as a `WarningCard`.
    struct Notice: Equatable {
        let title: String
        let message: String
    }

    /// One notice per affected action. When an action has several problems, an unsafe binding
    /// wins over a duplicate, and a duplicate over a registration clash with another app.
    static func notices(
        external: Set<HotKeyAction>,
        internalPartners: [HotKeyAction: Set<HotKeyAction>],
        invalid: Set<HotKeyAction>
    ) -> [HotKeyAction: Notice] {
        var notices: [HotKeyAction: Notice] = [:]
        for action in external {
            notices[action] = Notice(
                title: "Shortcut unavailable",
                message: "Another app already uses this shortcut. Record a different one."
            )
        }
        for (action, partners) in internalPartners {
            // "Duplicate", not "used twice": three or more actions can share one combination.
            let labels = partners.map(ShortcutRowAccessibility.actionName).sorted().joined(separator: ", ")
            notices[action] = Notice(
                title: "Duplicate shortcut",
                message: "Also assigned to \(labels). Change one of these shortcuts."
            )
        }
        for action in invalid {
            notices[action] = Notice(
                title: "Shortcut disabled",
                message: "This unsafe shortcut was disabled. Choose one with a modifier."
            )
        }
        return notices
    }
}

/// Accessibility names and values for a Keyboard-pane recorder row. Each row's controls name
/// their action, so "Brightness up shortcut" and "Built-in brightness up shortcut" are distinct, and
/// the value speaks the combination in words rather than as glyphs.
enum ShortcutRowAccessibility {
    /// The action's name outside its section: the built-in set repeats the pointer set's
    /// labels ("Brightness up"), so it's qualified to tell the two apart.
    static func actionName(_ action: HotKeyAction) -> String {
        guard action.group == .builtIn else {
            return action.label
        }
        return "Built-in " + action.label.prefix(1).lowercased() + action.label.dropFirst()
    }

    static func recorderLabel(action: String) -> String {
        "\(action) shortcut"
    }

    static func menuLabel(action: String) -> String {
        "\(action) shortcut options"
    }

    /// The recorder's value: what it's doing or which combination is assigned, followed by the
    /// row's conflict title when it has one.
    static func recorderValue(
        isRecording: Bool,
        shortcut: ShortcutBinding?,
        defaultMedia: MediaKeyShortcut?,
        conflictTitle: String?
    ) -> String {
        let state: String
        if isRecording {
            state = "Recording. Press a shortcut, or Escape to cancel"
        } else if let shortcut {
            state = shortcut.isDisabled ? "Disabled" : spoken(shortcut.displayTokens)
        } else if let defaultMedia {
            state = "\(spoken(defaultMedia.displayTokens)), default"
        } else {
            state = "Not set"
        }
        guard !isRecording, let conflictTitle else {
            return state
        }
        return "\(state). \(conflictTitle)"
    }

    /// Key-cap tokens in words: ["⌃", "⌥", "B"] → "Control-Option-B".
    static func spoken(_ tokens: [String]) -> String {
        tokens.map { token in
            var word = names[token] ?? token
            // Media tokens carry an arrow suffix: "Brightness ↑" → "Brightness up".
            for (glyph, name) in arrows {
                word = word.replacingOccurrences(of: " \(glyph)", with: " \(name.lowercased())")
            }
            return word
        }
        .joined(separator: "-")
    }

    private static let arrows: [(String, String)] = [("↑", "Up"), ("↓", "Down"), ("←", "Left"), ("→", "Right")]

    private static let names: [String: String] = [
        "⌃": "Control", "⌥": "Option", "⇧": "Shift", "⌘": "Command",
        "↩": "Return", "⇥": "Tab", "␣": "Space", "⌫": "Delete", "⎋": "Escape",
        "←": "Left Arrow", "→": "Right Arrow", "↑": "Up Arrow", "↓": "Down Arrow",
    ]
}
