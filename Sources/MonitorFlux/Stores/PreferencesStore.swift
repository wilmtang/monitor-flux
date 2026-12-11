// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

enum PreferencesStore {
    static let preferencesKey = "MonitorFlux.preferences.v1"
    /// Newest unresolved incident, kept in sync with `pendingCorruptIDsKey` so an older build
    /// (which only knows this pointer) still sees the latest one.
    private static let currentCorruptIDKey = "MonitorFlux.preferences.v1.corrupt.current"
    /// Every unresolved incident identifier, oldest first.
    private static let pendingCorruptIDsKey = "MonitorFlux.preferences.v1.corrupt.pending"
    private static let corruptKeyPrefix = "MonitorFlux.preferences.v1.corrupt."

    struct CorruptRecovery: Equatable, Sendable {
        let identifier: String
        let data: Data
    }

    enum LoadResult: Equatable {
        case loaded(AppPreferences)
        case missing
        case recoveredFromCorrupt(AppPreferences, [CorruptRecovery])

        var preferences: AppPreferences {
            switch self {
            case .loaded(let preferences), .recoveredFromCorrupt(let preferences, _):
                preferences
            case .missing:
                .defaults
            }
        }

        var corruptRecoveries: [CorruptRecovery] {
            guard case .recoveredFromCorrupt(_, let recoveries) = self else {
                return []
            }
            return recoveries
        }

        var corruptRecovery: CorruptRecovery? { corruptRecoveries.last }
    }

    static func load(defaults: UserDefaults = .standard, persistRecovery: Bool = true) -> LoadResult {
        var pending = pendingCorruptRecoveries(defaults: defaults, repairMetadata: persistRecovery)
        guard let data = defaults.data(forKey: preferencesKey) else {
            return pending.isEmpty ? .missing : .recoveredFromCorrupt(.defaults, pending)
        }

        do {
            let preferences = try JSONDecoder().decode(AppPreferences.self, from: data).normalized()
            return pending.isEmpty ? .loaded(preferences) : .recoveredFromCorrupt(preferences, pending)
        } catch {
            // Preserve each distinct incident under its own immutable identifier. A normal save
            // may replace the primary key with defaults, but the pending list keeps every
            // unresolved incident's exact bytes reachable across relaunches until the user
            // explicitly resolves that incident. A new incident never removes an older one.
            let recovery: CorruptRecovery
            if let index = pending.firstIndex(where: { $0.data == data }) {
                recovery = pending.remove(at: index) // same bytes again: same incident, now newest
            } else {
                let identifier = UUID().uuidString.lowercased()
                if persistRecovery {
                    defaults.set(data, forKey: corruptKeyPrefix + identifier)
                }
                recovery = CorruptRecovery(identifier: identifier, data: data)
            }
            pending.append(recovery)
            if persistRecovery {
                storePendingCorruptIDs(pending.map(\.identifier), defaults: defaults)
                AppLog.prefs.error(
                    "Preferences failed to decode; preserved recovery \(recovery.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
            return .recoveredFromCorrupt(.defaults, pending)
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

    /// Explicitly resolve one incident (Keep Current Settings, or a successful recovery import): drop
    /// its identifier and its preserved bytes. Every other incident stays pending; an unknown
    /// identifier is a no-op.
    static func resolveCorruptRecovery(
        identifier: String,
        defaults: UserDefaults = .standard
    ) {
        let pending = pendingCorruptRecoveries(defaults: defaults).map(\.identifier)
        guard pending.contains(identifier) else {
            return
        }
        storePendingCorruptIDs(pending.filter { $0 != identifier }, defaults: defaults)
        defaults.removeObject(forKey: corruptKeyPrefix + identifier)
    }

    /// Every unresolved incident, oldest first; the last is the one to show. Also adopts
    /// incidents an older build left reachable only by key — the single `.current` pointer, and
    /// blobs it orphaned when a newer incident replaced that pointer — so no preserved bytes
    /// become unreachable. Identifiers whose bytes are gone are dropped.
    static func pendingCorruptRecoveries(
        defaults: UserDefaults = .standard, repairMetadata: Bool = true
    ) -> [CorruptRecovery] {
        let listed = defaults.stringArray(forKey: pendingCorruptIDsKey) ?? []
        let current = defaults.string(forKey: currentCorruptIDKey)
        let reserved: Set<String> = [currentCorruptIDKey, pendingCorruptIDsKey]
        let orphans = defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(corruptKeyPrefix) && !reserved.contains($0) }
            .map { String($0.dropFirst(corruptKeyPrefix.count)) }
            .filter { !listed.contains($0) && $0 != current }
            .sorted() // no recorded order for orphans; keep them older than anything listed
        var ids: [String] = []
        for id in orphans + listed + [current].compactMap({ $0 }) where !ids.contains(id) {
            ids.append(id)
        }
        let recoveries = ids.compactMap { id in
            defaults.data(forKey: corruptKeyPrefix + id).map { CorruptRecovery(identifier: id, data: $0) }
        }
        let resolvedIDs = recoveries.map(\.identifier)
        if repairMetadata, resolvedIDs != listed || current != resolvedIDs.last {
            storePendingCorruptIDs(resolvedIDs, defaults: defaults)
        }
        return recoveries
    }

    private static func storePendingCorruptIDs(_ ids: [String], defaults: UserDefaults) {
        if ids.isEmpty {
            defaults.removeObject(forKey: pendingCorruptIDsKey)
            defaults.removeObject(forKey: currentCorruptIDKey)
        } else {
            defaults.set(ids, forKey: pendingCorruptIDsKey)
            defaults.set(ids.last, forKey: currentCorruptIDKey)
        }
    }
}
