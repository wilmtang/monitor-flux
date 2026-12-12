// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import IOKit
import IOKit.i2c
import XCTest
@testable import MonitorFlux

final class IntelDDCRoutingTests: XCTestCase {
    private let expected = DisplayIdentity.EDID(vendor: 0x10AC, model: 0x4ABC, serial: 0xC23456ED)!
    private let replacement = DisplayIdentity.EDID(vendor: 0x10AC, model: 0x4ABC, serial: 0xD23456ED)!

    func testFallbackRejectsMonitorReplacedAfterRegistryDiscovery() throws {
        let fixture = BusFixture(framebuffers: [.init(port: 42, edid: expected)],
                                 liveEDID: baseBlock(serial: replacement.serial))

        // The display ID, cached registry EDID, and route token all still describe the
        // original monitor. The connection now reads back the replacement's EDID.
        for write in writes(using: fixture.backend()) {
            XCTAssertThrowsError(try write(40, display(edid: expected), { true })) { error in
                guard case NativeDDCError.unverifiedMonitor = error else {
                    return XCTFail("Expected a mismatched monitor identity, got \(error)")
                }
            }
        }

        let attempt: [BusFixture.Event] = [.discovered, .opened(42), .readEDID(42), .released(42)]
        XCTAssertEqual(fixture.events, attempt + attempt)
    }

    func testFallbackUsesTheMatchingRouteAndWritesOnTheBusThatVerifiedIt() throws {
        let fixture = BusFixture(framebuffers: [.init(port: 17, edid: replacement), .init(port: 42, edid: expected)],
                                 liveEDID: baseBlock(serial: expected.serial))

        for write in writes(using: fixture.backend()) {
            try write(40, display(edid: expected), { true })
        }

        XCTAssertEqual(fixture.events, [
            .discovered, .opened(42), .readEDID(42), .wrote(42, NativeDDCBackend.packet(feature: 0x10, value: 40)),
            .released(17), .released(42),
            .discovered, .opened(42), .readEDID(42), .wrote(42, NativeDDCBackend.packet(feature: 0x12, value: 40)),
            .released(17), .released(42),
        ])
    }

    func testFallbackRejectsAmbiguousRegistryMatchesWithoutOpeningABus() {
        let fixture = BusFixture(framebuffers: [.init(port: 17, edid: expected), .init(port: 42, edid: expected)],
                                 liveEDID: baseBlock(serial: expected.serial))

        XCTAssertThrowsError(try fixture.backend().setBrightness(40, display: display(edid: expected),
                                                                isConnectionValid: { true })) { error in
            guard case NativeDDCError.ambiguousFramebuffer = error else {
                return XCTFail("Expected an ambiguous match, got \(error)")
            }
        }
        XCTAssertEqual(fixture.events, [.discovered, .released(17), .released(42)])
    }

    func testFallbackRechecksTheRouteAfterReadingEDID() {
        let fixture = BusFixture(framebuffers: [.init(port: 42, edid: expected)],
                                 liveEDID: baseBlock(serial: expected.serial), revokeOnRead: true)

        XCTAssertThrowsError(try fixture.backend().setContrast(40, display: display(edid: expected),
                                                              isConnectionValid: { fixture.isValid })) { error in
            guard case NativeDDCError.connectionChanged = error else {
                return XCTFail("Expected a revoked connection, got \(error)")
            }
        }
        XCTAssertEqual(fixture.events, [.discovered, .opened(42), .readEDID(42), .released(42)])
    }

    func testFallbackRejectsAShortEDIDReplyEvenIfTheBufferLooksValid() {
        let fixture = BusFixture(framebuffers: [.init(port: 42, edid: expected)],
                                 liveEDID: baseBlock(serial: expected.serial), reportedLength: 127)

        XCTAssertThrowsError(try fixture.backend().setBrightness(40, display: display(edid: expected),
                                                                isConnectionValid: { true }))
        XCTAssertEqual(fixture.events, [.discovered, .opened(42), .readEDID(42), .released(42)])
    }

    func testEDIDBaseBlockMustHaveValidHeaderAndChecksum() {
        let valid = baseBlock(serial: expected.serial)
        XCTAssertEqual(DisplayIdentity.EDID(baseBlock: valid), expected)

        var badHeader = valid
        badHeader[0] = 1
        badHeader[127] &-= 1
        XCTAssertNil(DisplayIdentity.EDID(baseBlock: badHeader))

        var badChecksum = valid
        badChecksum[127] &+= 1
        XCTAssertNil(DisplayIdentity.EDID(baseBlock: badChecksum))
    }

    func testDirectBrightnessWriteDoesNotUseFallbackDiscoveryOrEDIDRead() throws {
        let fixture = BusFixture(framebuffers: [.init(port: 42, edid: expected)], liveEDID: [])
        try fixture.backend(directPort: 17).setBrightness(40, display: display(edid: expected),
                                                         isConnectionValid: { true })
        XCTAssertEqual(fixture.events, [.opened(17), .wrote(17, NativeDDCBackend.packet(feature: 0x10, value: 40))])
    }

    #if arch(x86_64)
    func testNativeFailureNeverWritesThroughAnOrdinalThatCanChangeAfterDiscovery() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        // Discovery shows the intended display at index 1. In the next invocation the
        // same index points to a replacement display, whether or not macOS has notified us.
        let executable = directory.appendingPathComponent("ddcctl")
        try """
        #!/bin/sh
        case "$1" in
          -h)
            printf '%s\\n' 'D: CGDisplay intended dispID(#54) (1920x1080 0°) 88.00 DPI' 'I: found 1 external display'
            ;;
          -d)
            printf '%s\\n' '77' >> "${0%/*}/writes"
            ;;
        esac
        """.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let previousPath = getenv("PATH").map { String(cString: $0) }
        // The retired backend sorted all candidate paths. The /./ prefix puts this fake
        // ahead of its standard search directories even if a real ddcctl is installed.
        guard setenv("PATH", "/." + directory.path, 1) == 0 else {
            return XCTFail("Could not install the fixture PATH")
        }
        defer {
            if let previousPath {
                setenv("PATH", previousPath, 1)
            } else {
                unsetenv("PATH")
            }
        }

        let display = DisplayInfo(id: 54, name: "Fixture monitor", frameDescription: "", isBuiltIn: false)
        let backend = HardwareDDCBackend(native: NativeDDCBackend(resolveFramebuffer: { id in
            XCTAssertEqual(id, display.id)
            return 0
        }))
        for write in [backend.setBrightness, backend.setContrast] {
            XCTAssertThrowsError(try write(40, display, { true })) { error in
                guard case NativeDDCError.missingFramebuffer = error else {
                    return XCTFail("Expected the native framebuffer error, got \(error)")
                }
            }
        }
        let writes = directory.appendingPathComponent("writes")
        if files.fileExists(atPath: writes.path) {
            let targets = try String(contentsOf: writes, encoding: .utf8).split(whereSeparator: \.isNewline)
            XCTFail("Ordinal-only tool wrote to display IDs \(targets)")
        }
    }
    #endif

    private func display(edid: DisplayIdentity.EDID) -> DisplayInfo {
        DisplayInfo(id: 54, name: "Fixture monitor", frameDescription: "", isBuiltIn: false, fallbackEDID: edid)
    }

    private func writes(using native: NativeDDCBackend) -> [(Int, DisplayInfo, () -> Bool) throws -> Void] {
        #if arch(x86_64)
        let backend = HardwareDDCBackend(native: native)
        #else
        let backend = native
        #endif
        return [backend.setBrightness, backend.setContrast]
    }

    private func baseBlock(serial: UInt32) -> [UInt8] {
        var bytes: [UInt8] = [0, 255, 255, 255, 255, 255, 255, 0, 0x10, 0xAC, 0xBC, 0x4A]
        for shift in [0, 8, 16, 24] {
            bytes.append(UInt8(truncatingIfNeeded: serial >> shift))
        }
        bytes.append(contentsOf: repeatElement(0, count: 127 - bytes.count))
        bytes.append(0 &- bytes.reduce(UInt8(0), &+))
        return bytes
    }

    private final class BusFixture: @unchecked Sendable {
        enum Event: Equatable {
            case discovered
            case opened(io_service_t)
            case readEDID(io_service_t)
            case wrote(io_service_t, [UInt8])
            case released(io_service_t)
        }

        private let framebuffers: [NativeDDCBackend.Framebuffer]
        private let liveEDID: [UInt8]
        private let reportedLength: UInt32
        private let revokeOnRead: Bool
        private let lock = NSLock()
        private var log: [Event] = []
        private var valid = true

        init(framebuffers: [NativeDDCBackend.Framebuffer], liveEDID: [UInt8],
             reportedLength: UInt32 = 128, revokeOnRead: Bool = false) {
            self.framebuffers = framebuffers
            self.liveEDID = liveEDID
            self.reportedLength = reportedLength
            self.revokeOnRead = revokeOnRead
        }

        var events: [Event] { lock.withLock { log } }
        var isValid: Bool { lock.withLock { valid } }

        func backend(directPort: io_service_t = 0) -> NativeDDCBackend {
            NativeDDCBackend(resolveFramebuffer: { _ in directPort }, io: .init(
                copyFramebuffers: {
                    self.lock.withLock { self.log.append(.discovered) }
                    return self.framebuffers
                },
                releaseFramebuffer: { port in self.lock.withLock { self.log.append(.released(port)) } },
                withOpenBus: { port, operation in
                    self.lock.withLock { self.log.append(.opened(port)) }
                    try operation { self.transact(&$0, port: port) }
                }
            ))
        }

        private func transact(_ request: inout IOI2CRequest, port: io_service_t) -> IOReturn {
            switch request.sendAddress {
            case 0xA0:
                lock.withLock {
                    log.append(.readEDID(port))
                    if revokeOnRead { valid = false }
                }
                XCTAssertEqual(request.replyAddress, 0xA1)
                XCTAssertEqual(request.sendBytes, 1)
                XCTAssertEqual(UnsafePointer<UInt8>(bitPattern: request.sendBuffer)?.pointee, 0)
                guard let reply = UnsafeMutableRawPointer(bitPattern: request.replyBuffer),
                      liveEDID.count <= request.replyBytes else { return kIOReturnBadArgument }
                let memory = reply.assumingMemoryBound(to: UInt8.self)
                for (index, value) in liveEDID.enumerated() {
                    memory[index] = value
                }
                request.replyBytes = reportedLength
            case 0x6E:
                guard let bytes = UnsafePointer<UInt8>(bitPattern: request.sendBuffer),
                      request.sendBytes == 7 else { return kIOReturnBadArgument }
                lock.withLock { log.append(.wrote(port, Array(UnsafeBufferPointer(start: bytes, count: 7)))) }
            default:
                XCTFail("Unexpected I²C request")
                return kIOReturnBadArgument
            }
            request.result = kIOReturnSuccess
            return kIOReturnSuccess
        }
    }
}
