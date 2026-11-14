// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// The single place-zone resolution for Follow-sunset. The solar math (which calendar day's
/// sunrise/sunset to compute) and the traveling hint must agree on where the schedule thinks
/// the user is, so both read the stored zone through here — never a separate nearest-city
/// lookup. An empty or unrecognized stored id is "unknown": the solar day falls back to the
/// output calendar's zone and the hint stays quiet, until the store's offline nearest-city
/// resolution commits a real zone (and re-checks the hint).
enum LocationZone {
    /// The stored place zone, or nil when it is empty or not a zone this system knows.
    static func placeZone(for preferences: AppPreferences) -> TimeZone? {
        TimeZone(identifier: preferences.locationTimeZoneID)
    }

    /// `id` when it names a real zone, else "" (which queues the offline resolution).
    static func validatedID(_ id: String) -> String {
        TimeZone(identifier: id) == nil ? "" : id
    }

    /// The traveling hint for these preferences. Nil outside Follow-sunset, with unparseable
    /// coordinates, or while the place zone is unknown (the same fallback the solar day uses:
    /// an unknown place is treated as the Mac's own zone, which never disagrees with itself).
    static func mismatch(
        for preferences: AppPreferences,
        systemZone: TimeZone,
        now: Date
    ) -> LocationStaleness.Mismatch? {
        guard preferences.scheduleSource == .solar,
              Double(preferences.latitude) != nil,
              Double(preferences.longitude) != nil,
              let zone = placeZone(for: preferences)
        else { return nil }
        return LocationStaleness.check(
            placeZoneID: zone.identifier,
            systemZone: systemZone,
            now: now,
            dismissedKey: preferences.dismissedLocationMismatchKey
        )
    }
}
