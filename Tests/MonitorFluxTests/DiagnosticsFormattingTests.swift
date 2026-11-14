// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

/// F-12 (audit 2026-10-23): one conflict wording for the Diagnostics pane and copied report, and
/// displays listed in the user's order.
@MainActor
final class DiagnosticsFormattingTests: XCTestCase {
    func testConflictSummaryWording() {
        XCTAssertEqual(GammaConflictApp.diagnosticsSummary(detected: false, apps: []), "None detected")
        XCTAssertEqual(GammaConflictApp.diagnosticsSummary(detected: false, apps: ["f.lux"]), "None detected")
        XCTAssertEqual(GammaConflictApp.diagnosticsSummary(detected: true, apps: []),
                       "Foreign gamma change detected (source unknown)",
                       "no empty parentheses, and no guess at the writer")
        XCTAssertEqual(GammaConflictApp.diagnosticsSummary(detected: true, apps: ["", "  "]),
                       "Foreign gamma change detected (source unknown)")
        XCTAssertEqual(GammaConflictApp.diagnosticsSummary(detected: true, apps: ["f.lux", "Lunar"]),
                       "Detected — likely f.lux, Lunar")
    }

    func testOrderedDisplaysFollowTheUserOrderNotDetectionOrder() {
        withSafeAppStore { store in
            let detected = store.displays.map(\.key)
            XCTAssertGreaterThanOrEqual(detected.count, 2)
            store.setDisplayOrder(detected.reversed())
            XCTAssertEqual(store.orderedDisplays.map(\.key), Array(detected.reversed()))
            XCTAssertNotEqual(store.orderedDisplays.map(\.key), detected, "fixture must be reordered")
            store.prepareForTermination()
        }
    }

    func testCopiedReportUsesSharedConflictLineAndUserDisplayOrder() {
        withSafeAppStore { store in
            let detected = store.displays
            XCTAssertGreaterThanOrEqual(detected.count, 2)
            XCTAssertEqual(Set(detected.map(\.name)).count, detected.count, "fixture names must be distinct")
            store.setDisplayOrder(detected.map(\.key).reversed())
            let report = DiagnosticsReport(store: store)
            let lines = report.text().components(separatedBy: "\n")

            XCTAssertEqual(lines.filter { $0.hasPrefix("Gamma conflict:") }, ["Gamma conflict: None detected"])
            XCTAssertEqual(report.gammaConflictSummary, "None detected", "pane row and report share the string")
            let reportedDisplays = lines.filter { $0.hasPrefix("Display: ") }.map { String($0.dropFirst(9)) }
            XCTAssertEqual(reportedDisplays, detected.reversed().map(\.name))
            store.prepareForTermination()
        }
    }
}
