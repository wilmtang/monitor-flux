// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

final class DDCWriteJournalTests: XCTestCase {
    func testFailureEpisodeAnnouncesOnceAndSuccessClearsOnlyItsKey() {
        let first = key(id: 7, persistentKey: "same-edid", control: "brightness")
        let second = key(id: 8, persistentKey: "same-edid#2", control: "brightness")
        var journal = DDCWriteJournal()

        XCTAssertTrue(journal.complete(key: first, desiredValue: 60, completion: .failed("cable")).beganFailureEpisode)
        XCTAssertFalse(journal.complete(key: first, desiredValue: 61, completion: .failed("cable")).beganFailureEpisode)
        XCTAssertTrue(journal.complete(key: second, desiredValue: 70, completion: .failed("dock")).beganFailureEpisode)
        _ = journal.complete(key: second, desiredValue: 70, completion: .accepted)

        XCTAssertEqual(journal.failures[first]?.desiredValue, 61)
        XCTAssertNil(journal.failures[second])
        XCTAssertNil(journal.acceptedValues[first])
        XCTAssertEqual(journal.acceptedValues[second], 70)
    }

    func testAcceptedDragValuesDoNotChangePublishedFailureState() {
        let key = key(id: 7, persistentKey: "panel", control: "contrast")
        var journal = DDCWriteJournal()

        for value in 1...100 {
            let change = journal.complete(key: key, desiredValue: value, completion: .accepted)
            XCTAssertFalse(change.failuresChanged)
        }
        XCTAssertEqual(journal.acceptedValues[key], 100)
        XCTAssertTrue(journal.failures.isEmpty)
    }

    func testTopologyChangeClearsConnectionScopedState() {
        let key = key(id: 7, persistentKey: "panel", control: "brightness")
        var journal = DDCWriteJournal()
        _ = journal.complete(key: key, desiredValue: 50, completion: .failed("gone"))

        XCTAssertTrue(journal.clearForTopologyChange())
        XCTAssertTrue(journal.failures.isEmpty)
        XCTAssertTrue(journal.acceptedValues.isEmpty)
        XCTAssertFalse(journal.clearForTopologyChange())
    }

    private func key(id: CGDirectDisplayID, persistentKey: String, control: String) -> DDCWriteKey {
        DDCWriteKey(
            connection: DDCConnectionToken(
                generation: 4,
                routingID: id,
                effectiveID: id,
                persistentKey: persistentKey
            ),
            control: control
        )
    }
}
