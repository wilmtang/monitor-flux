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
    func testFallbackWritesOnlyToAnIndexWithTheExpectedDisplayID() throws {
        let listing = """
        D: CGDisplay first dispID(#31) (3840x2160 0°) HiDPI
        D: CGDisplay second dispID(#54) (1920x1080 0°) 88.00 DPI
        I: found 2 external displays
        """
        try withTool(listing: listing) { backend, writes in
            XCTAssertThrowsError(try backend.set(.brightness, value: 30, displayIndex: 1,
                                                  displayID: 54, isConnectionValid: { true }))
            XCTAssertFalse(FileManager.default.fileExists(atPath: writes.path))

            try backend.set(.brightness, value: 30, displayIndex: 2, displayID: 54, isConnectionValid: { true })
            XCTAssertEqual(try String(contentsOf: writes, encoding: .utf8), "-d 2 -b 30\n")
        }
    }

    func testFallbackRefusesIncompleteOrAmbiguousListings() throws {
        let display = "D: CGDisplay token dispID(#54) (1920x1080 0°) 88.00 DPI"
        for listing in [
            "\(display)\nI: found 2 external displays",
            "\(display)\n\(display)\nI: found 2 external displays",
            "\(display)\nD: CGDisplay other dispID(#4294967296) (1x1 0°)\nI: found 1 external display",
            "\(String(repeating: "x", count: 8_500))\n\(display)\nI: found 1 external display",
            display,
        ] {
            try withTool(listing: listing) { backend, writes in
                XCTAssertThrowsError(try backend.set(.contrast, value: 40, displayIndex: 1,
                                                      displayID: 54, isConnectionValid: { true }))
                XCTAssertFalse(FileManager.default.fileExists(atPath: writes.path))
            }
        }
    }

    func testFallbackChecksConnectionAgainAfterDiscovery() throws {
        try withTool(listing: """
        D: CGDisplay token dispID(#54) (1920x1080 0°) 88.00 DPI
        I: found 1 external display
        """) { backend, writes in
            var checks = 0
            XCTAssertThrowsError(try backend.set(.contrast, value: 40, displayIndex: 1, displayID: 54) {
                checks += 1
                return checks == 1
            })
            XCTAssertEqual(checks, 2)
            XCTAssertFalse(FileManager.default.fileExists(atPath: writes.path))
        }
    }

    func testFallbackReportsAWriteFailureWithZeroExitStatus() throws {
        try withTool(listing: """
        2026-12-11 14:27:21.470 ddcctl[1872:21689] D: CGDisplay token dispID(#54) (1920x1080 0°) 88.00 DPI
        2026-12-11 14:27:21.471 ddcctl[1872:21689] I: found 1 external display
        """, writeOutput: "E: Failed to send DDC command!") { backend, writes in
            XCTAssertThrowsError(try backend.set(.contrast, value: 40, displayIndex: 1,
                                                  displayID: 54, isConnectionValid: { true }))
            XCTAssertEqual(try String(contentsOf: writes, encoding: .utf8), "-d 1 -c 40\n")
        }
    }

    private func withTool(
        listing: String, writeOutput: String = "", _ body: (DDCCommandLineBackend, URL) throws -> Void
    ) throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("ddcctl")
        try listing.write(to: directory.appendingPathComponent("listing"), atomically: true, encoding: .utf8)
        try writeOutput.write(to: directory.appendingPathComponent("response"), atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        if [ "$1" = -h ]; then
          /bin/cat "${0%/*}/listing"
        else
          printf '%s\\n' "$*" >> "${0%/*}/writes"
          /bin/cat "${0%/*}/response"
        fi
        """.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try body(DDCCommandLineBackend(ddcctlURL: executable), directory.appendingPathComponent("writes"))
    }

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
