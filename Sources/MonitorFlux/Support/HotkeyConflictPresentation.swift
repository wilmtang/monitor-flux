// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

enum HotkeyConflictPresentation {
    static func messages(
        external: Set<HotKeyAction>,
        internalPartners: [HotKeyAction: Set<HotKeyAction>],
        invalid: Set<HotKeyAction>
    ) -> [HotKeyAction: String] {
        var messages: [HotKeyAction: String] = [:]
        for action in external {
            messages[action] = "This shortcut is already used by another app."
        }
        for (action, partners) in internalPartners {
            let labels = partners.map(\.label).sorted().joined(separator: ", ")
            messages[action] = "Also assigned to \(labels). Change one of these shortcuts."
        }
        for action in invalid {
            messages[action] = "This unsafe shortcut was disabled. Choose one with a modifier."
        }
        return messages
    }
}
