// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import XCTest
@testable import MonitorFlux

final class NativeBrightnessWriteTests: XCTestCase {
    func testSuccessfulWriteAcknowledgesRequestedLevelWithoutReadback() {
        let backend = FakeNativeBrightnessBackend(setSucceeds: true, observed: 0.2)
        let result = NativeBrightnessWrite.perform(requested: 0.73, displayID: 7, backend: backend)

        XCTAssertEqual(result, .accepted(0.73))
        XCTAssertEqual(backend.setValues.count, 1)
        XCTAssertEqual(backend.setValues[0], 0.73, accuracy: 0.0001)
        XCTAssertEqual(backend.readCount, 0)
    }

    func testRejectedWriteUsesSuccessfulRereadInsteadOfFailedRequest() {
        let backend = FakeNativeBrightnessBackend(setSucceeds: false, observed: 0.41)
        let result = NativeBrightnessWrite.perform(requested: 0.9, displayID: 7, backend: backend)

        guard case .rejected(let observed) = result else {
            return XCTFail("Expected a rejected write")
        }
        XCTAssertEqual(try XCTUnwrap(observed), 0.41, accuracy: 0.0001)
        XCTAssertEqual(backend.readCount, 1)
        XCTAssertNotEqual(result, .accepted(0.9))
    }

    func testRejectedWriteAndReadNeverInventRequestedState() {
        let backend = FakeNativeBrightnessBackend(setSucceeds: false, observed: nil)
        let result = NativeBrightnessWrite.perform(requested: 0.05, displayID: 7, backend: backend)

        XCTAssertEqual(result, .rejected(observed: nil))
        XCTAssertEqual(backend.readCount, 1)
    }
}

private final class FakeNativeBrightnessBackend: NativeBrightnessControlling, @unchecked Sendable {
    let setSucceeds: Bool
    let observed: Float?
    var setValues: [Double] = []
    var readCount = 0

    init(setSucceeds: Bool, observed: Float?) {
        self.setSucceeds = setSucceeds
        self.observed = observed
    }

    func canControl(_ display: CGDirectDisplayID) -> Bool { true }

    func brightness(of display: CGDirectDisplayID) -> Float? {
        readCount += 1
        return observed
    }

    func setBrightness(_ value: Float, for display: CGDirectDisplayID) -> Bool {
        setValues.append(Double(value))
        return setSucceeds
    }
}
