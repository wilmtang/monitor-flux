// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// Pure derivation of the active shortcut maps from the saved bindings, extracted from
/// `AppStore.refreshHotKeys` so the resolution rules are unit-testable: which actions keep
/// their built-in media-key defaults, which carry custom Carbon or media combos, what a
/// `.disabled` binding suppresses, and how the fine-adjustments master gates the ⌥ variants.
enum HotkeyBindings {
    struct Maps: Equatable {
        /// Custom keyboard combos to register as Carbon hot keys.
        var carbon: [HotKeyAction: GlobalShortcut] = [:]
        /// Media-key combos the event tap should route, including the un-overridden defaults.
        var media: [MediaKeyShortcut: HotKeyAction] = [:]
        /// Every owner of an internally ambiguous keyboard or media combination. Ambiguous
        /// assignments activate none; partners drive precise UI copy.
        var internalConflictPartners: [HotKeyAction: Set<HotKeyAction>] = [:]
        /// Defense-in-depth boundary result for callers that did not normalize imported data.
        var invalidActions: Set<HotKeyAction> = []
    }

    static func maps(
        bindings: [String: ShortcutBinding],
        fineAdjustmentsEnabled: Bool
    ) -> Maps {
        var maps = Maps()
        // With fine adjustments off, fine actions register nothing at all — neither their
        // ⌥ defaults nor recorded customs — so every ⌥ media combo stays with macOS.
        let isActive: (HotKeyAction) -> Bool = { action in
            !action.isFine || fineAdjustmentsEnabled
        }

        // Collect every media assignment first — the built-in defaults for un-bound actions,
        // then the recorded customs — so a shortcut claimed by two actions can be spotted.
        var mediaAssignments: [(shortcut: MediaKeyShortcut, action: HotKeyAction)] = []
        var carbonAssignments: [(shortcut: GlobalShortcut, action: HotKeyAction)] = []
        for action in HotKeyAction.allCases where isActive(action) {
            guard bindings[action.rawValue] == nil,
                  let shortcut = action.mediaShortcut
            else {
                continue
            }
            mediaAssignments.append((shortcut, action))
        }

        for (key, binding) in bindings {
            guard let action = HotKeyAction(rawValue: key), isActive(action) else { continue }
            switch binding {
            case .disabled:
                continue
            case .keyboard(let shortcut):
                if shortcut.isSafeForGlobalRegistration {
                    carbonAssignments.append((shortcut, action))
                } else {
                    maps.invalidActions.insert(action)
                }
            case .media(let shortcut):
                if shortcut.isSupported {
                    mediaAssignments.append((shortcut, action))
                } else {
                    maps.invalidActions.insert(action)
                }
            }
        }

        func recordConflicts(_ actions: [HotKeyAction]) {
            let owners = Set(actions)
            for action in owners {
                maps.internalConflictPartners[action, default: []]
                    .formUnion(owners.subtracting([action]))
            }
        }

        for (shortcut, assignments) in Dictionary(grouping: carbonAssignments, by: \.shortcut) {
            let actions = assignments.map(\.action)
            if Set(actions).count == 1, let action = actions.first {
                maps.carbon[action] = shortcut
            } else {
                recordConflicts(actions)
            }
        }
        for (shortcut, assignments) in Dictionary(grouping: mediaAssignments, by: \.shortcut) {
            let actions = assignments.map(\.action)
            if Set(actions).count == 1, let action = actions.first {
                maps.media[shortcut] = action
            } else {
                recordConflicts(actions)
            }
        }
        return maps
    }
}
