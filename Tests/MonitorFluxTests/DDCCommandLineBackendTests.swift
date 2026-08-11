// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import XCTest
@testable import MonitorFlux
#if canImport(Darwin)
import Darwin
#endif

final class DDCCommandLineBackendTests: XCTestCase {
    func testSleepingChildTimesOutAndIsTerminated() throws {
        let runner = BoundedProcessRunner(timeout: 0.1, terminationGrace: 0.1, diagnosticByteLimit: 64)
        let started = Date()
        let result = try runner.run(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["60"]
        )

        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertFalse(ProcessInfo.processInfo.processIdentifier == result.processIdentifier)
        #if canImport(Darwin)
        XCTAssertEqual(Darwin.kill(result.processIdentifier, 0), -1, "timed-out child must be reaped")
        #endif
    }

    func testDiagnosticTailIsCappedForNoisyChild() throws {
        let limit = 257
        let runner = BoundedProcessRunner(timeout: 0.1, terminationGrace: 0.1, diagnosticByteLimit: limit)
        let result = try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/yes"),
            arguments: ["diagnostic"]
        )

        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.diagnosticTail.count, limit)
        XCTAssertTrue(String(decoding: result.diagnosticTail, as: UTF8.self).contains("diagnostic"))
    }

    func testNextCommandRunsAfterTimeout() throws {
        let runner = BoundedProcessRunner(timeout: 0.05, terminationGrace: 0.05, diagnosticByteLimit: 64)
        _ = try runner.run(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["60"]
        )
        let recovered = try runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: []
        )

        XCTAssertFalse(recovered.timedOut)
        XCTAssertEqual(recovered.terminationStatus, 0)
    }
}
