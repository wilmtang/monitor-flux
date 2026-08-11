// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

enum PreferencesStore {
    static let preferencesKey = "MonitorFlux.preferences.v1"
    private static let currentCorruptIDKey = "MonitorFlux.preferences.v1.corrupt.current"
    private static let corruptKeyPrefix = "MonitorFlux.preferences.v1.corrupt."

    struct CorruptRecovery: Equatable, Sendable {
        let identifier: String
        let data: Data
    }

    enum LoadResult: Equatable {
        case loaded(AppPreferences)
        case missing
        case recoveredFromCorrupt(AppPreferences, CorruptRecovery)

        var preferences: AppPreferences {
            switch self {
            case .loaded(let preferences), .recoveredFromCorrupt(let preferences, _):
                preferences
            case .missing:
                .defaults
            }
        }

        var corruptRecovery: CorruptRecovery? {
            guard case .recoveredFromCorrupt(_, let recovery) = self else {
                return nil
            }
            return recovery
        }
    }

    static func load(defaults: UserDefaults = .standard) -> LoadResult {
        let pendingRecovery = pendingCorruptRecovery(defaults: defaults)
        guard let data = defaults.data(forKey: preferencesKey) else {
            if let pendingRecovery {
                return .recoveredFromCorrupt(.defaults, pendingRecovery)
            }
            return .missing
        }

        do {
            let preferences = try JSONDecoder().decode(AppPreferences.self, from: data).normalized()
            if let pendingRecovery {
                return .recoveredFromCorrupt(preferences, pendingRecovery)
            }
            return .loaded(preferences)
        } catch {
            // Preserve each distinct incident under its own immutable identifier. A normal save
            // may replace the primary key with defaults, but the pending pointer keeps this exact
            // evidence visible across relaunches until the user explicitly resolves it.
            let recovery: CorruptRecovery
            if let pendingRecovery, pendingRecovery.data == data {
                recovery = pendingRecovery
            } else {
                let identifier = UUID().uuidString.lowercased()
                defaults.set(data, forKey: corruptKeyPrefix + identifier)
                defaults.set(identifier, forKey: currentCorruptIDKey)
                recovery = CorruptRecovery(identifier: identifier, data: data)
            }
            AppLog.prefs.error(
                "Preferences failed to decode; preserved recovery \(recovery.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return .recoveredFromCorrupt(.defaults, recovery)
        }
    }

    static func save(_ preferences: AppPreferences, defaults: UserDefaults = .standard) {
        do {
            let data = try exportData(preferences)
            defaults.set(data, forKey: preferencesKey)
        } catch {
            assertionFailure("Failed to encode preferences: \(error)")
        }
    }

    static func exportData(_ preferences: AppPreferences) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(preferences.normalized())
    }

    static func importData(_ data: Data) throws -> AppPreferences {
        try JSONDecoder().decode(AppPreferences.self, from: data).normalized()
    }

    static func importData(
        _ data: Data,
        resolvingCorruptRecovery identifier: String?,
        defaults: UserDefaults = .standard
    ) throws -> AppPreferences {
        let preferences = try importData(data)
        if let identifier {
            resolveCorruptRecovery(identifier: identifier, defaults: defaults)
        }
        return preferences
    }

    static func resolveCorruptRecovery(
        identifier: String,
        defaults: UserDefaults = .standard
    ) {
        guard defaults.string(forKey: currentCorruptIDKey) == identifier else {
            return
        }
        defaults.removeObject(forKey: currentCorruptIDKey)
        defaults.removeObject(forKey: corruptKeyPrefix + identifier)
    }

    private static func pendingCorruptRecovery(defaults: UserDefaults) -> CorruptRecovery? {
        guard let identifier = defaults.string(forKey: currentCorruptIDKey),
              let data = defaults.data(forKey: corruptKeyPrefix + identifier)
        else {
            return nil
        }
        return CorruptRecovery(identifier: identifier, data: data)
    }
}
