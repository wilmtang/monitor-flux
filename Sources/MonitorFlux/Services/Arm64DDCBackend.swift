// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation
import IOKit

// DDC/CI over I2C on Apple Silicon goes through the private `IOAVService` API rather
// than the Intel IOFramebuffer path. The technique and byte layout follow MonitorControl
// (MIT), `Support/Arm64DDC.swift`; see ACKNOWLEDGEMENTS.md. These symbols are exported by
// IOKit (already linked); `@_silgen_name` binds to them the same way `NativeDDCBackend`
// binds to `CGDisplayIOServicePort`.
@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(
    _ allocator: CFAllocator?,
    _ service: io_service_t
) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceWriteI2C")
private func IOAVServiceWriteI2C(
    _ service: CFTypeRef,
    _ chipAddress: UInt32,
    _ offset: UInt32,
    _ inputBuffer: UnsafeMutableRawPointer,
    _ inputBufferSize: UInt32
) -> IOReturn

private let arm64DDC7BitAddress: UInt8 = 0x37 // DisplayPort DDC chip address
private let arm64DDCDataAddress: UInt8 = 0x51 // DDC/CI data offset

enum Arm64DDCError: LocalizedError, Sendable {
    case builtInDisplay
    case noMatchingService
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .builtInDisplay:
            "Built-in displays do not use DDC."
        case .noMatchingService:
            "No Apple Silicon DDC service (IOAVService) was found for this display. Built-in HDMI ports and some docks/KVMs don't expose one — a direct USB-C/DisplayPort connection usually does."
        case .writeFailed:
            "The display did not accept the DDC command (IOAVServiceWriteI2C failed)."
        }
    }
}

/// Caches the resolved `IOAVService` per display so a brightness/contrast/volume drag
/// doesn't walk the whole IORegistry on every write — the per-write walk was a real source
/// of DDC lag. Thread-safe because writes run on a background serial queue. Invalidated on
/// display reconfiguration, where a hot-plug can hand the same `CGDirectDisplayID` a new
/// service.
final class Arm64DDCServiceCache: @unchecked Sendable {
    static let shared = Arm64DDCServiceCache()
    private let lock = NSLock()

    private struct Assignment {
        let persistentKey: String
        let service: CFTypeRef
    }
    private var services: [CGDirectDisplayID: Assignment] = [:]

    /// Capability discovery installs one complete assignment. A drag or retry cannot steal a
    /// service from a display that has not written yet, or resolve against a different inventory.
    func replace(with assignments: [(display: DisplayInfo, service: CFTypeRef)]) {
        lock.lock()
        defer { lock.unlock() }
        services = Dictionary(assignments.map {
            ($0.display.id, Assignment(persistentKey: $0.display.key, service: $0.service))
        }, uniquingKeysWith: { first, _ in first })
    }

    func service(for display: DisplayInfo) -> CFTypeRef? {
        lock.lock()
        defer { lock.unlock() }
        guard let assignment = services[display.id], assignment.persistentKey == display.key else {
            return nil
        }
        return assignment.service
    }

    func invalidate() {
        lock.lock()
        services.removeAll()
        lock.unlock()
    }
}

/// Apple Silicon DDC writer. Resolves each display's `IOAVService` once and caches it
/// (see `Arm64DDCServiceCache`); stays a `Sendable` value type so it can be used from the
/// background DDC queue.
struct Arm64DDCBackend: Sendable {
    func setBrightness(_ value: Int, display: DisplayInfo) throws {
        try setVCPFeature(0x10, value: value, display: display)
    }

    func setContrast(_ value: Int, display: DisplayInfo) throws {
        try setVCPFeature(0x12, value: value, display: display)
    }

    func setVolume(_ value: Int, display: DisplayInfo) throws {
        try setVCPFeature(0x62, value: value, display: display)
    }

    /// Drop any cached `IOAVService`s; call when the display layout changes.
    static func invalidateServiceCache() {
        Arm64DDCServiceCache.shared.invalidate()
    }

    /// Discover and reserve all physical routes together, before any display can write.
    /// Capability and writes share this exact map; a weak match cannot claim a strong match's
    /// service merely because its slider or saved settings happened to run first.
    static func capableDisplays(among displays: [DisplayInfo]) -> Set<CGDirectDisplayID> {
        let externals = displays.filter(\.isDDCTransportEligible)
        let candidates = discoverCandidates()
        let scores = externals.map { display in
            (id: display.id, scores: candidates.map {
                matchScore(
                    displayModel: Int64(CGDisplayModelNumber(display.id)),
                    displaySerial: Int64(CGDisplaySerialNumber(display.id)),
                    candidateProductID: $0.productID,
                    candidateSerial: $0.serialNumber
                )
            })
        }
        let assignments = serviceAssignments(scores: scores, serviceCount: candidates.count)
        Arm64DDCServiceCache.shared.replace(with: externals.compactMap { display in
            guard let index = assignments[display.id] else { return nil }
            return (display: display, service: candidates[index].service)
        })
        return Set(assignments.keys)
    }

    /// Known contradictory EDID evidence is ineligible. Missing metadata may still match via
    /// the other field, or through a sole remaining route after stronger matches are reserved.
    static func matchScore(
        displayModel: Int64,
        displaySerial: Int64,
        candidateProductID: Int64?,
        candidateSerial: Int64?
    ) -> Int {
        let serialMatches = displaySerial != 0 && candidateSerial == displaySerial
        if displaySerial != 0, let candidateSerial, candidateSerial != 0,
           candidateSerial != displaySerial {
            return -1
        }
        if !serialMatches, displayModel != 0, let candidateProductID, candidateProductID != 0,
           candidateProductID != displayModel {
            return -1
        }
        return (serialMatches ? 5 : 0)
            + (displayModel != 0 && candidateProductID == displayModel ? 3 : 0)
    }

    /// Reserve serial/model matches globally, strongest first. Identical serial-less monitors
    /// retain a deterministic one-to-one assignment. A metadata-free fallback is allowed only
    /// when exactly one display and one compatible service remain; never borrow a taken route.
    static func serviceAssignments(
        scores: [(id: CGDirectDisplayID, scores: [Int])],
        serviceCount: Int
    ) -> [CGDirectDisplayID: Int] {
        var assignments: [CGDirectDisplayID: Int] = [:]
        var taken: Set<Int> = []
        let edges = scores.flatMap { display in
            let alternatives = display.scores.prefix(serviceCount).filter { $0 > 0 }.count
            return display.scores.prefix(serviceCount).enumerated().compactMap { index, score in
                score > 0 ? (id: display.id, index: index, score: score, alternatives: alternatives) : nil
            }
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.alternatives != $1.alternatives { return $0.alternatives < $1.alternatives }
            if $0.id != $1.id { return $0.id < $1.id }
            return $0.index < $1.index
        }
        for edge in edges where assignments[edge.id] == nil && !taken.contains(edge.index) {
            assignments[edge.id] = edge.index
            taken.insert(edge.index)
        }
        let unmatched = scores.filter { assignments[$0.id] == nil }
        if unmatched.count == 1, let display = unmatched.first {
            let compatible = display.scores.prefix(serviceCount).enumerated().filter {
                $0.element >= 0 && !taken.contains($0.offset)
            }
            if compatible.count == 1 {
                assignments[display.id] = compatible[0].offset
            }
        }
        return assignments
    }

    func setVCPFeature(_ feature: UInt8, value: Int, display: DisplayInfo) throws {
        guard display.isDDCTransportEligible else {
            throw Arm64DDCError.builtInDisplay
        }
        guard let service = Arm64DDCServiceCache.shared.service(for: display) else {
            throw Arm64DDCError.noMatchingService
        }
        guard Self.write(service: service, feature: feature, value: value) else {
            // Firmware may simply be busy. Retry the same reserved route; only a display
            // refresh may replace it, never a per-display failure followed by greedy discovery.
            throw Arm64DDCError.writeFailed
        }
    }

    // MARK: - Packet construction (pure, unit-tested)

    /// The DDC/CI "set VCP feature" packet passed to `IOAVServiceWriteI2C`:
    /// `[0x80 | (len+1), len, feature, valueHi, valueLo, checksum]`.
    static func packet(feature: UInt8, value: Int) -> [UInt8] {
        let clamped = UInt16(value.clamped(to: ControlRanges.hardwarePercent))
        let payload: [UInt8] = [feature, UInt8(clamped >> 8), UInt8(clamped & 0xFF)]
        var bytes: [UInt8] = [UInt8(0x80 | (payload.count + 1)), UInt8(payload.count)] + payload + [0]
        // The checksum seed includes the I2C address bytes, which aren't in the buffer.
        let seed = UInt8((arm64DDC7BitAddress << 1) ^ arm64DDCDataAddress)
        bytes[bytes.count - 1] = bytes.dropLast().reduce(seed) { $0 ^ $1 }
        return bytes
    }

    // MARK: - Write

    private static func write(service: CFTypeRef, feature: UInt8, value: Int) -> Bool {
        var bytes = packet(feature: feature, value: value)
        // No settle delay before the first attempt: with the service cached, the common
        // (success-on-first-try) path is now a single fast I2C write. Only back off
        // between retries, where a brief pause genuinely helps a busy bus recover.
        for attempt in 0..<5 {
            let result = bytes.withUnsafeMutableBytes { buffer -> IOReturn in
                guard let base = buffer.baseAddress else {
                    return kIOReturnBadArgument
                }
                return IOAVServiceWriteI2C(
                    service,
                    UInt32(arm64DDC7BitAddress),
                    UInt32(arm64DDCDataAddress),
                    base,
                    UInt32(buffer.count)
                )
            }
            if result == kIOReturnSuccess {
                return true
            }
            if attempt < 4 {
                usleep(20000)
            }
        }
        return false
    }

    // MARK: - Service discovery & matching

    private struct Candidate {
        var productID: Int64?
        var serialNumber: Int64?
        var service: CFTypeRef
    }

    private static func discoverCandidates() -> [Candidate] {
        var candidates: [Candidate] = []
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else {
            return candidates
        }
        defer {
            IOObjectRelease(root)
        }

        var iterator = io_iterator_t()
        guard IORegistryEntryCreateIterator(
            root,
            "IOService",
            IOOptionBits(kIORegistryIterateRecursively),
            &iterator
        ) == KERN_SUCCESS else {
            return candidates
        }
        defer {
            IOObjectRelease(iterator)
        }

        let framebufferNames = ["AppleCLCD2", "IOMobileFramebufferShim"]
        var pending: (productID: Int64?, serialNumber: Int64?)?

        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 {
                break
            }
            defer {
                IOObjectRelease(entry)
            }

            guard let name = entryName(entry) else {
                continue
            }

            if framebufferNames.contains(where: { name.contains($0) }) {
                pending = productAttributes(of: entry)
            } else if name.contains("DCPAVServiceProxy") {
                guard isExternal(entry),
                      let service = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?
                        .takeRetainedValue()
                else {
                    continue
                }
                candidates.append(
                    Candidate(
                        productID: pending?.productID,
                        serialNumber: pending?.serialNumber,
                        service: service
                    )
                )
            }
        }
        return candidates
    }

    private static func entryName(_ entry: io_registry_entry_t) -> String? {
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: MemoryLayout<io_name_t>.size)
        defer {
            buffer.deallocate()
        }
        guard IORegistryEntryGetName(entry, buffer) == KERN_SUCCESS else {
            return nil
        }
        return String(cString: buffer)
    }

    private static func isExternal(_ entry: io_registry_entry_t) -> Bool {
        guard let raw = IORegistryEntryCreateCFProperty(
            entry,
            "Location" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively)
        )?.takeRetainedValue() as? String else {
            return false
        }
        return raw == "External"
    }

    private static func productAttributes(of entry: io_registry_entry_t) -> (productID: Int64?, serialNumber: Int64?) {
        guard let attributes = IORegistryEntryCreateCFProperty(
            entry,
            "DisplayAttributes" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively)
        )?.takeRetainedValue() as? NSDictionary,
            let product = attributes["ProductAttributes"] as? NSDictionary
        else {
            return (nil, nil)
        }
        let productID = product["ProductID"] as? Int64 ?? (product["ProductID"] as? Int).map(Int64.init)
        let serial = product["SerialNumber"] as? Int64 ?? (product["SerialNumber"] as? Int).map(Int64.init)
        return (productID, serial)
    }
}
