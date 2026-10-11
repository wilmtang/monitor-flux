// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

final class HardwarePreviewJournalTests: XCTestCase {
    func testPreviewUpdatesNeverReplaceCapturedLiveTarget() {
        let key = makeKey(.brightness)
        var journal = HardwarePreviewJournal()
        journal.begin(liveTargets: [key: 62])
        journal.updatePreviewTargets([key: 10])
        journal.updatePreviewTargets([key: 90])

        XCTAssertEqual(journal.entries[key], .init(liveTarget: 62, previewTarget: 90))
        XCTAssertEqual(journal.end()[key]?.liveTarget, 62)
        XCTAssertFalse(journal.isActive)
    }

    func testCurrentOutputEditRebasesButInactiveSiblingDoesNotJoinSession() {
        let brightness = makeKey(.brightness)
        let contrast = makeKey(.contrast)
        var journal = HardwarePreviewJournal()
        journal.begin(liveTargets: [brightness: 60])

        journal.rebaseLiveTargets([brightness: 65, contrast: 40])

        XCTAssertEqual(journal.liveTarget(for: brightness), 65)
        XCTAssertNil(journal.liveTarget(for: contrast))
    }

    func testConnectionIdentityKeepsIdenticalDisplaysIndependent() {
        let first = makeKey(.brightness, id: 7, persistentKey: "same-edid")
        let second = makeKey(.brightness, id: 8, persistentKey: "same-edid#2")
        var journal = HardwarePreviewJournal()
        journal.begin(liveTargets: [first: 40, second: 80])
        journal.updatePreviewTargets([first: 10, second: 20])

        XCTAssertEqual(journal.entries[first]?.liveTarget, 40)
        XCTAssertEqual(journal.entries[second]?.liveTarget, 80)
    }

    func testUnchangedScheduledOutputPreservesManualComponentsWhenAnInactivePhaseIsEdited() {
        let key = makeKey(.brightness)
        let components = HardwarePreviewJournal.Brightness(hardware: 23, gamma: 33)
        var journal = HardwarePreviewJournal()
        journal.begin(liveTargets: [key: 5], scheduledTargets: [key: 80], brightness: [key: components])
        journal.updatePreviewTargets([key: 40])

        journal.rebaseLiveTargets([key: 80], brightness: [key: .init(hardware: 73, gamma: 100)])

        XCTAssertEqual(journal.entries[key]?.liveTarget, 5)
        XCTAssertEqual(journal.entries[key]?.brightness, components)
        journal.rebaseLiveTargets([key: 70], brightness: [key: .init(hardware: 60, gamma: 100)])
        XCTAssertEqual(journal.entries[key]?.liveTarget, 70)
        XCTAssertEqual(journal.end()[key]?.brightness, .init(hardware: 60, gamma: 100))
        journal.begin(liveTargets: [key: 30])
        journal.rebaseLiveTargets([key: 80])
        XCTAssertEqual(journal.end()[key]?.liveTarget, 80, "a new transaction has no old scheduled target")
    }

    private func makeKey(
        _ control: ScheduledHardware.Control,
        id: CGDirectDisplayID = 7,
        persistentKey: String = "panel"
    ) -> HardwarePreviewKey {
        HardwarePreviewKey(generation: 3, routingID: id, persistentKey: persistentKey, control: control)
    }
}
