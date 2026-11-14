// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import XCTest
@testable import MonitorFlux

/// Explicit release-build probes for the two measurement-gated audit findings. They are skipped
/// during ordinary CI because CoreAudio/IORegistry distributions describe the host, not a stable
/// unit-test fixture. Run with `MONITORFLUX_RUN_PERFORMANCE_PROBES=1 swift test -c release --filter
/// AuditPerformanceProbeTests` on a representative machine/dock.
final class AuditPerformanceProbeTests: XCTestCase {
    /// Half of a 60 Hz frame for a keystroke query; enough headroom for SwiftUI reconciliation.
    private let queryP95BudgetMilliseconds = 8.0
    /// System-provider discovery is infrequent but main-actor-bound; keep each provider below 25 ms.
    private let providerP95BudgetMilliseconds = 25.0

    func testPlaceQueryDistributions() throws {
        try requireExplicitProbeRun()
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let placesURL = repositoryRoot
            .appendingPathComponent("Sources/MonitorFlux/Resources/places.tsv")
        let index = PlaceIndex.load(from: try String(contentsOf: placesURL, encoding: .utf8))

        let probes: [(String, Int, () -> Int)] = [
            ("place.search.common", 300, { index.search("sea").count }),
            ("place.search.no_match", 300, { index.search("zzzzzzzz").count }),
            ("place.search.partial_zip", 300, { index.search("9410").count }),
            ("place.search.exact_zip", 120, { index.search("94107").count }),
            ("place.search.coordinate", 120, { index.search("47.61, -122.33").count }),
            ("place.nearest", 120, { index.nearest(latitude: -33.87, longitude: 151.21) == nil ? 0 : 1 }),
            // The offline place-zone resolution: nearest city's zone for a fix or legacy location.
            ("place.zone_resolution_nearest", 120, { index.nearest(latitude: 35.68, longitude: 139.69)?.timeZoneID == nil ? 0 : 1 }),
        ]

        for (name, count, operation) in probes {
            let distribution = measure(iterations: count, operation: operation)
            report(name, distribution)
            XCTAssertLessThanOrEqual(distribution.p95Milliseconds, queryP95BudgetMilliseconds, name)
        }
    }

    func testCapabilityProviderDistributions() throws {
        try requireExplicitProbeRun()
        let detectedDisplays = DisplayService().listDisplays()
        let displays = detectedDisplays.contains(where: \.isDDCTransportEligible)
            ? detectedDisplays
            : detectedDisplays + [DisplayInfo(
                id: 1,
                name: "Probe external",
                persistentID: "probe-external",
                frameDescription: "probe",
                isBuiltIn: false
            )]
        let audio = AudioCapabilityService()
        let ddc = HardwareDDCBackend()

        let audioDistribution = measure(iterations: 40) {
            audio.displayAudioDeviceNames().count
        }
        report("capability.core_audio", audioDistribution)
        XCTAssertLessThanOrEqual(
            audioDistribution.p95Milliseconds,
            providerP95BudgetMilliseconds,
            "CoreAudio discovery"
        )

        let ddcDistribution = measure(iterations: 40) {
            ddc.ddcCapableDisplays(displays).count
        }
        report("capability.io_registry_ddc", ddcDistribution)
        print("AUDIT_CONTEXT detected_displays=\(detectedDisplays.count) probed_displays=\(displays.count)")
        XCTAssertLessThanOrEqual(
            ddcDistribution.p95Milliseconds,
            providerP95BudgetMilliseconds,
            "IORegistry DDC discovery"
        )
    }

    private func requireExplicitProbeRun() throws {
        guard ProcessInfo.processInfo.environment["MONITORFLUX_RUN_PERFORMANCE_PROBES"] == "1" else {
            throw XCTSkip("Set MONITORFLUX_RUN_PERFORMANCE_PROBES=1 for host-specific release probes")
        }
    }

    private struct Distribution {
        var p50Milliseconds: Double
        var p95Milliseconds: Double
        var maxMilliseconds: Double
        var checksum: Int
    }

    private func measure(iterations: Int, operation: () -> Int) -> Distribution {
        var durations: [Double] = []
        var checksum = 0
        // Warm caches and dynamic framework bindings before sampling.
        for _ in 0..<5 { checksum &+= operation() }
        for _ in 0..<iterations {
            let start = DispatchTime.now().uptimeNanoseconds
            checksum &+= operation()
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            durations.append(Double(elapsed) / 1_000_000)
        }
        durations.sort()
        return Distribution(
            p50Milliseconds: percentile(0.50, in: durations),
            p95Milliseconds: percentile(0.95, in: durations),
            maxMilliseconds: durations.last ?? 0,
            checksum: checksum
        )
    }

    private func percentile(_ percentile: Double, in sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = Int((Double(sorted.count - 1) * percentile).rounded(.up))
        return sorted[min(index, sorted.count - 1)]
    }

    private func report(_ name: String, _ distribution: Distribution) {
        print(String(
            format: "AUDIT_METRIC %@ p50=%.3fms p95=%.3fms max=%.3fms checksum=%d",
            name,
            distribution.p50Milliseconds,
            distribution.p95Milliseconds,
            distribution.maxMilliseconds,
            distribution.checksum
        ))
    }
}
