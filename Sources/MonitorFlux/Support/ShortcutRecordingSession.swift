// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// Single-owner lifecycle for global shortcut recording. A token prevents an old recorder's
/// `onDisappear` from releasing a newer owner's media capture or re-enabling Carbon registrations.
@MainActor
final class ShortcutRecordingSession {
    struct Token: Equatable, Hashable {
        fileprivate let id: UUID
    }

    private struct Active {
        let token: Token
        let cancel: () -> Void
    }

    private var active: Active?

    var hasActiveOwner: Bool { active != nil }

    func begin(cancel: @escaping () -> Void) -> Token {
        let previous = active
        active = nil
        previous?.cancel()

        let token = Token(id: UUID())
        active = Active(token: token, cancel: cancel)
        return token
    }

    func owns(_ token: Token) -> Bool {
        active?.token == token
    }

    /// Returns true only for the current owner.
    @discardableResult
    func end(_ token: Token) -> Bool {
        guard active?.token == token else { return false }
        active = nil
        return true
    }

    @discardableResult
    func cancel() -> Bool {
        guard let previous = active else { return false }
        active = nil
        previous.cancel()
        return true
    }
}
