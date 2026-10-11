// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import XCTest
@testable import MonitorFlux

final class Arm64DDCPacketTests: XCTestCase {
    #if arch(arm64)
    func testHardwareBackendDoesNotAdvertiseIntelFallback() {
        let status = HardwareDDCBackend().status

        XCTAssertEqual(status.toolName, "Native IOAVService")
        XCTAssertNil(status.toolPath)
    }
    #endif

    func testBrightnessPacketLayoutAndChecksum() {
        // Layout: [0x80 | (len+1), len, feature, valueHi, valueLo, checksum] with len = 3.
        let packet = Arm64DDCBackend.packet(feature: 0x10, value: 50)

        XCTAssertEqual(packet, [0x84, 0x03, 0x10, 0x00, 0x32, 0x9A])
    }

    func testValueIsClampedToHardwareRange() {
        let packet = Arm64DDCBackend.packet(feature: 0x12, value: 500)

        XCTAssertEqual(packet[3], 0x00) // high byte
        XCTAssertEqual(packet[4], 100)  // low byte clamped to 100
    }

    func testVolumePacketUsesVCP0x62() {
        let packet = Arm64DDCBackend.packet(feature: 0x62, value: 30)

        XCTAssertEqual(packet[2], 0x62) // VCP feature: audio speaker volume
        XCTAssertEqual(packet[4], 30)   // low byte
        let seed = UInt8((0x37 << 1) ^ 0x51)
        XCTAssertEqual(packet.last, packet.dropLast().reduce(seed) { $0 ^ $1 })
    }

    func testChecksumUsesAddressSeed() {
        // The trailing checksum is an XOR over the leading bytes seeded with the I2C
        // address bytes (0x37 << 1) ^ 0x51, which aren't part of the buffer.
        let packet = Arm64DDCBackend.packet(feature: 0x10, value: 72)
        let seed = UInt8((0x37 << 1) ^ 0x51)
        let expected = packet.dropLast().reduce(seed) { $0 ^ $1 }

        XCTAssertEqual(packet.last, expected)
    }

    func testStrongMatchIsReservedBeforeWeakDisplayRegardlessOfInputOrder() {
        let weak: (id: CGDirectDisplayID, scores: [Int]) = (1, [0, 0])
        let strong: (id: CGDirectDisplayID, scores: [Int]) = (2, [8, -1])
        for displays in [[weak, strong], [strong, weak]] {
            XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: displays, serviceCount: 2),
                           [1: 1, 2: 0])
        }
    }

    func testDistinctSerialMatchesNeverBorrowAnotherDisplaysService() {
        let scores: [(id: CGDirectDisplayID, scores: [Int])] = [(1, [-1, 8]), (2, [8, -1])]
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: scores, serviceCount: 2), [1: 1, 2: 0])
    }

    func testConstrainedModelMatchIsReservedBeforeABroaderModelMatch() {
        // B rejects service 1's known serial; A has no serial and matches both models.
        // A must not claim B's only eligible route just because A has the lower display ID.
        let scores: [(id: CGDirectDisplayID, scores: [Int])] = [(1, [3, 3]), (2, [3, -1])]
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: scores, serviceCount: 2), [1: 1, 2: 0])
    }

    func testIdenticalSeriallessDisplaysGetDistinctReservedServices() {
        let scores: [(id: CGDirectDisplayID, scores: [Int])] = [(2, [3, 3]), (1, [3, 3])]
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: scores, serviceCount: 2), [1: 0, 2: 1])
    }

    func testScarceServicesAreNeverSharedOrLentToAnUnmatchedDisplay() {
        let scores: [(id: CGDirectDisplayID, scores: [Int])] = [(1, [8]), (2, [0])]
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: scores, serviceCount: 1), [1: 0])
    }

    func testUnknownRoutesFailClosedUnlessTheRemainingOwnerIsUnique() {
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: [(1, [0])], serviceCount: 1), [1: 0])
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: [(1, [0]), (2, [0])], serviceCount: 1), [:])
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: [(1, [0, 0]), (2, [0, 0])], serviceCount: 2), [:])
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: [(1, [-1])], serviceCount: 1), [:])
        XCTAssertEqual(Arm64DDCBackend.serviceAssignments(scores: [(1, [])], serviceCount: 0), [:])
    }

    func testMatchScoreRejectsKnownContradictionsAndAcceptsMissingMetadata() {
        XCTAssertEqual(Arm64DDCBackend.matchScore(displayModel: 5, displaySerial: 9, candidateProductID: 5, candidateSerial: 9), 8)
        XCTAssertEqual(Arm64DDCBackend.matchScore(displayModel: 5, displaySerial: 9, candidateProductID: 5, candidateSerial: nil), 3)
        XCTAssertEqual(Arm64DDCBackend.matchScore(displayModel: 5, displaySerial: 9, candidateProductID: nil, candidateSerial: 9), 5)
        XCTAssertEqual(Arm64DDCBackend.matchScore(displayModel: 5, displaySerial: 9, candidateProductID: 5, candidateSerial: 10), -1)
        XCTAssertEqual(Arm64DDCBackend.matchScore(displayModel: 5, displaySerial: 0, candidateProductID: 6, candidateSerial: nil), -1)
        XCTAssertEqual(Arm64DDCBackend.matchScore(displayModel: 0, displaySerial: 0, candidateProductID: nil, candidateSerial: nil), 0)
    }

    func testCacheRequiresTheReservedPhysicalOwnerAndDoesNotResolveAfterInvalidation() {
        let cache = Arm64DDCServiceCache()
        let first = makeDisplay(id: 7)
        let service = "test-service" as CFString
        cache.replace(with: [(first, service)])
        XCTAssertNotNil(cache.service(for: first))
        let replacement = DisplayInfo(id: 7, name: "Replacement", persistentID: "replacement",
                                      frameDescription: "test", isBuiltIn: false)
        XCTAssertNil(cache.service(for: replacement))
        cache.invalidate()
        XCTAssertNil(cache.service(for: first))
    }

    func testDDCTransportEligibilityExcludesBuiltInAndVirtualDisplays() {
        XCTAssertTrue(makeDisplay(id: 1).isDDCTransportEligible)
        XCTAssertFalse(makeDisplay(id: 2, isBuiltIn: true).isDDCTransportEligible)
        XCTAssertFalse(makeDisplay(id: 3, isVirtual: true).isDDCTransportEligible)
    }

    private func makeDisplay(
        id: CGDirectDisplayID,
        isBuiltIn: Bool = false,
        isVirtual: Bool = false
    ) -> DisplayInfo {
        DisplayInfo(
            id: id,
            name: "Display \(id)",
            frameDescription: "",
            isBuiltIn: isBuiltIn,
            isVirtual: isVirtual
        )
    }
}
