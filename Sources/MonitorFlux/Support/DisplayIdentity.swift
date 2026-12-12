// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// A stable, persistable identity for a physical display.
///
/// Preferences must not be keyed by `CGDirectDisplayID`: macOS reassigns that number across
/// reconnects, reboots, and even sleep/wake, so a monitor's saved brightness/contrast/color
/// would be lost — and two identical monitors could swap settings. Instead we key off the
/// EDID (vendor / model / serial), which the same physical panel reports every time, and only
/// fall back to the display ID when the EDID reports nothing usable (some virtual displays).
enum DisplayIdentity {
    /// A per-unit E-EDID identity. A missing or placeholder serial cannot distinguish two
    /// monitors of the same model and cannot authorize a fallback hardware write.
    struct EDID: Hashable, Sendable {
        static let baseBlockSize = 128
        private static let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]

        let vendor: UInt32
        let model: UInt32
        let serial: UInt32

        init?(vendor: UInt32, model: UInt32, serial: UInt32) {
            guard vendor > 0, vendor <= 0x7FFF, model <= UInt16.max,
                  serial != 0, serial != UInt32.max, serial != 0x0101_0101 else { return nil }
            self.vendor = vendor
            self.model = model
            self.serial = serial
        }

        init?(baseBlock: [UInt8]) {
            guard baseBlock.count == Self.baseBlockSize,
                  baseBlock.starts(with: Self.header),
                  baseBlock.reduce(UInt8(0), &+) == 0 else { return nil }
            // E-EDID packs the vendor in big-endian order. Product and serial are little-endian.
            let vendor = UInt32(baseBlock[8]) << 8 | UInt32(baseBlock[9])
            let model = UInt32(baseBlock[10]) | UInt32(baseBlock[11]) << 8
            let serial = UInt32(baseBlock[12]) | UInt32(baseBlock[13]) << 8
                | UInt32(baseBlock[14]) << 16 | UInt32(baseBlock[15]) << 24
            self.init(vendor: vendor, model: model, serial: serial)
        }
    }

    struct Source: Equatable {
        var vendor: UInt32
        var model: UInt32
        var serial: UInt32
        var displayID: UInt32
    }

    /// Refuse both displays when they advertise the same EDID identity. The preference
    /// suffix assigned by `keys(for:)` cannot disambiguate a physical write.
    static func uniqueEDIDs(for sources: [Source]) -> [UInt32: EDID] {
        guard Set(sources.map(\.displayID)).count == sources.count else { return [:] }
        let identities = sources.compactMap { source in
            EDID(vendor: source.vendor, model: source.model, serial: source.serial).map {
                (id: source.displayID, edid: $0)
            }
        }
        let groups = Dictionary(grouping: identities, by: \.edid)
        return Dictionary(uniqueKeysWithValues: groups.values.compactMap { group in
            guard group.count == 1, let match = group.first else { return nil }
            return (match.id, match.edid)
        })
    }

    /// The base key for a single display. Identical panels (same vendor/model/serial) map to
    /// the same base key on purpose; `keys(for:)` disambiguates them when more than one is
    /// connected at once.
    static func key(vendor: UInt32, model: UInt32, serial: UInt32, displayID: UInt32) -> String {
        guard vendor != 0 || model != 0 || serial != 0 else {
            // No EDID identity at all — fall back to the (unstable) display ID so we at
            // least don't collide with other displays within a session.
            return "display-\(displayID)"
        }
        var parts = ["v\(vendor)", "m\(model)"]
        if serial != 0 {
            parts.append("s\(serial)")
        }
        return parts.joined(separator: "-")
    }

    /// Stable keys for a connected set of displays, in input order. Two displays that share
    /// an EDID identity (a matched pair of monitors that don't report distinct serials) get
    /// an occurrence suffix so each still has its own preferences while both are connected.
    ///
    /// Known limitation: for such a serial-less identical pair the suffix is assigned by
    /// input order (the system's online-display ordering), which isn't a stable physical
    /// property — so the two panels can swap their saved settings across a reconnect or
    /// reboot. There's no stable per-unit identifier to key off in that case; monitors that
    /// report a distinct serial (the common case) are unaffected.
    static func keys(for sources: [Source]) -> [String] {
        var seenCount: [String: Int] = [:]
        return sources.map { source in
            let base = key(
                vendor: source.vendor,
                model: source.model,
                serial: source.serial,
                displayID: source.displayID
            )
            let occurrence = seenCount[base, default: 0]
            seenCount[base] = occurrence + 1
            return occurrence == 0 ? base : "\(base)#\(occurrence + 1)"
        }
    }
}
