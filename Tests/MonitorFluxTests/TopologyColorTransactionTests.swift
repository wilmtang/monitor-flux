// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation
import XCTest
@testable import MonitorFlux

/// F-08 (audit 2026-10-23): a settled topology refresh writes only the final per-display
/// composite, not the intermediate states produced while seeding, normalizing the built-in, and
/// applying scheduled software brightness. Safe store + injected fake-I/O gamma service; LUT
/// write attempts are counted directly.
@MainActor
final class TopologyColorTransactionTests: XCTestCase {
    private final class RecordingLUT {
        struct Write { var id: CGDirectDisplayID; var tables: GammaTables }
        var writes: [Write] = []
        lazy var io = GammaTableIO(
            resetColorSync: {},
            read: { _ in GammaTables(red: [0, 0.4, 1], green: [0, 0.3, 1], blue: [0, 0.2, 1]) },
            write: { [unowned self] tables, id in writes.append(Write(id: id, tables: tables)) },
            profileIdentifier: { _ in "stable" }
        )
    }

    /// Makes the built-in backlight-driven, so legacy software dimming is normalized. Not a
    /// write probe: safe mode returns before any backlight backend call.
    private struct BuiltInBacklight: NativeBrightnessControlling {
        func canControl(_ display: CGDirectDisplayID) -> Bool { CGDisplayIsBuiltin(display) != 0 }
        func brightness(of display: CGDirectDisplayID) -> Float? { 0.5 }
        func setBrightness(_ value: Float, for display: CGDirectDisplayID) -> Bool { false }
    }

    private func scheduled(_ mode: DimmingMode, target: Int, gamma: Int) -> DisplayPreferences {
        var p = DisplayPreferences()
        p.dimmingMode = mode
        p.scheduleBrightness = true
        p.dayBrightness = target; p.sunsetBrightness = target; p.nightBrightness = target
        p.gammaBrightness = gamma
        return p
    }

    func testSettledRefreshWritesOnlyFinalCompositePerDisplay() throws {
        let lut = RecordingLUT()
        let service = GammaTemperatureService(io: lut.io)
        try withSafeAppStore(backend: BuiltInBacklight(), gammaService: service) { store in
            let hybrid = try XCTUnwrap(store.displays.first { $0.key == "mock-display-0" })
            let migrated = try XCTUnwrap(store.displays.first { $0.key == "mock-display-1" })
            let builtIn = store.displays.first(where: \.isBuiltIn)
            store.updateGlobalPreferences { p in
                // Hybrid (DDC-capable) display scheduled below the handoff notch: DDC + gamma.
                p.displayPreferences[hybrid.key] = self.scheduled(.automatic, target: 20, gamma: 100)
                // Legacy display-ID key carrying a stale dim: seeding migrates it (a color change),
                // then its schedule re-levels it. Both used to write a table.
                p.displayPreferences[migrated.key] = nil
                p.displayPreferences[String(migrated.id)] = self.scheduled(.software, target: 40, gamma: 70)
                // Legacy built-in software dim, normalized back to the backlight default.
                if let builtIn {
                    p.displayPreferences[builtIn.key]?.dimmingMode = .automatic
                    p.displayPreferences[builtIn.key]?.gammaBrightness = 37
                }
            }
            lut.writes.removeAll()

            store.refreshDisplays()
            XCTAssertFalse(store.topologyIsSettling)

            let counts = Dictionary(grouping: lut.writes, by: \.id).mapValues(\.count)
            for (id, count) in counts {
                XCTAssertEqual(count, 1, "display \(id) received an intermediate table")
            }
            XCTAssertNotNil(counts[migrated.id], "the migrated display is re-leveled")
            XCTAssertNotNil(counts[hybrid.id], "the hybrid display's scheduled software component is written")
            XCTAssertNotEqual(store.displayPreferences(for: migrated).gammaBrightness, 70, "schedule wins over the stale dim")
            XCTAssertNil(store.preferences.displayPreferences[String(migrated.id)])
            if let builtIn {
                XCTAssertEqual(store.displayPreferences(for: builtIn).gammaBrightness, 100)
            }

            // Each written table is the final composite: a fresh service applying the settled
            // preferences produces the same tables, and the store's service has nothing left.
            let reference = RecordingLUT()
            _ = GammaTemperatureService(io: reference.io).apply(displays: store.displays, preferences: store.preferences)
            let expected = Dictionary(reference.writes.map { ($0.id, $0.tables) }, uniquingKeysWith: { $1 })
            let baseline = GammaTables(red: [0, 0.4, 1], green: [0, 0.3, 1], blue: [0, 0.2, 1])
            for write in lut.writes {
                // A display left neutral is restored to its baseline; adjusted ones get the composite.
                XCTAssertEqual(write.tables, expected[write.id] ?? baseline,
                               "display \(write.id) is not the final composite")
            }
            lut.writes.removeAll()
            _ = service.apply(displays: store.displays, preferences: store.preferences)
            XCTAssertTrue(lut.writes.isEmpty, "settled output already matches stored preferences")
            store.prepareForTermination()
        }
    }
}
