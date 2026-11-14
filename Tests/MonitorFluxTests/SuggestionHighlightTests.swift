// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

/// F-18: the location search's highlighted suggestion.
final class SuggestionHighlightTests: XCTestCase {
    func testNewResultsHighlightTheTopRowSoReturnStillTakesTheTopMatch() {
        XCTAssertEqual(SuggestionHighlight.reset(count: 5), 0)
        XCTAssertEqual(SuggestionHighlight.reset(count: 1), 0)
        XCTAssertNil(SuggestionHighlight.reset(count: 0))
    }

    func testArrowsAreClaimedOnlyWithRowsAndNoComposition() {
        XCTAssertTrue(SuggestionHighlight.claimsArrowKeys(rowsExist: true, hasMarkedText: false))
        XCTAssertFalse(SuggestionHighlight.claimsArrowKeys(rowsExist: true, hasMarkedText: true),
                       "an IME's candidate list keeps the arrows")
        XCTAssertFalse(SuggestionHighlight.claimsArrowKeys(rowsExist: false, hasMarkedText: false))
        XCTAssertFalse(SuggestionHighlight.claimsArrowKeys(rowsExist: false, hasMarkedText: true))
    }

    func testArrowsMoveAndStopAtTheEnds() {
        XCTAssertEqual(SuggestionHighlight.moved(0, by: 1, count: 3), 1)
        XCTAssertEqual(SuggestionHighlight.moved(1, by: 1, count: 3), 2)
        XCTAssertEqual(SuggestionHighlight.moved(2, by: 1, count: 3), 2)
        XCTAssertEqual(SuggestionHighlight.moved(2, by: -1, count: 3), 1)
        XCTAssertEqual(SuggestionHighlight.moved(0, by: -1, count: 3), 0)
    }

    func testArrowsWithNothingHighlightedStartFromTheTop() {
        XCTAssertEqual(SuggestionHighlight.moved(nil, by: 1, count: 3), 1)
        XCTAssertEqual(SuggestionHighlight.moved(nil, by: -1, count: 3), 0)
    }

    func testEmptyResultsHighlightNothing() {
        XCTAssertNil(SuggestionHighlight.moved(0, by: 1, count: 0))
        XCTAssertNil(SuggestionHighlight.moved(nil, by: -1, count: 0))
        XCTAssertNil(SuggestionHighlight.clamped(0, count: 0))
    }

    func testAHighlightThatOutlivesAShorterListIsClamped() {
        XCTAssertEqual(SuggestionHighlight.clamped(4, count: 2), 1)
        XCTAssertEqual(SuggestionHighlight.moved(4, by: -1, count: 2), 0)
        XCTAssertEqual(SuggestionHighlight.clamped(-3, count: 2), 0)
        XCTAssertNil(SuggestionHighlight.clamped(nil, count: 2))
    }

    /// Return picks the highlighted row of a real search, including a coordinate entry (a
    /// one-row "Use …" result).
    func testReturnPicksTheHighlightedRowOfARealSearch() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MonitorFluxTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Sources/MonitorFlux/Resources/places.tsv")
        let index = PlaceIndex.load(from: try String(contentsOf: url, encoding: .utf8))
        let results = index.search("san")
        XCTAssertGreaterThanOrEqual(results.count, 3)
        var highlighted = SuggestionHighlight.reset(count: results.count)
        highlighted = SuggestionHighlight.moved(highlighted, by: 1, count: results.count)
        highlighted = SuggestionHighlight.moved(highlighted, by: 1, count: results.count)
        XCTAssertEqual(SuggestionHighlight.clamped(highlighted, count: results.count).map { results[$0] }, results[2])

        let coordinates = index.search("47.61, -122.33")
        XCTAssertEqual(coordinates.count, 1)
        XCTAssertEqual(SuggestionHighlight.reset(count: coordinates.count), 0)
    }
}
