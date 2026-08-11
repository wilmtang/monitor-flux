// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

@testable import MonitorFlux
import XCTest

@MainActor
final class ShortcutRecordingSessionTests: XCTestCase {
    func testTakeoverCancelsPreviousOwner() {
        let session = ShortcutRecordingSession()
        var cancelled: [String] = []
        let first = session.begin { cancelled.append("first") }
        let second = session.begin { cancelled.append("second") }

        XCTAssertEqual(cancelled, ["first"])
        XCTAssertFalse(session.owns(first))
        XCTAssertTrue(session.owns(second))
    }

    func testStaleTokenCannotEndNewOwner() {
        let session = ShortcutRecordingSession()
        let first = session.begin {}
        let second = session.begin {}

        XCTAssertFalse(session.end(first))
        XCTAssertTrue(session.owns(second))
        XCTAssertTrue(session.end(second))
        XCTAssertFalse(session.hasActiveOwner)
    }

    func testFocusCancellationRunsCurrentCallbackOnce() {
        let session = ShortcutRecordingSession()
        var cancellationCount = 0
        _ = session.begin { cancellationCount += 1 }

        XCTAssertTrue(session.cancel())
        XCTAssertFalse(session.cancel())
        XCTAssertEqual(cancellationCount, 1)
    }
}
