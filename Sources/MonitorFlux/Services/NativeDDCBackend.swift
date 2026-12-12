// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation
import IOKit
import IOKit.graphics
import IOKit.i2c

@_silgen_name("CGDisplayIOServicePort")
private func CGDisplayIOServicePortShim(_ display: CGDirectDisplayID) -> io_service_t

enum NativeDDCError: LocalizedError, Sendable {
    case builtInDisplay
    case missingFramebuffer
    case ambiguousFramebuffer
    case unverifiedMonitor
    case connectionChanged
    case noI2CBuses
    case noUsableBus(String)
    case badPacket

    var errorDescription: String? {
        switch self {
        case .builtInDisplay:
            "Built-in displays do not use DDC."
        case .missingFramebuffer:
            "macOS did not expose an IOKit framebuffer for this display."
        case .ambiguousFramebuffer:
            "More than one display route reported this monitor’s identity."
        case .unverifiedMonitor:
            "Could not verify the monitor’s identity on the display connection."
        case .connectionChanged:
            "The display connection changed before the command could be sent."
        case .noI2CBuses:
            "No I2C/DDC buses were exposed for this display."
        case .noUsableBus(let detail):
            "No DDC bus accepted the command. \(detail)"
        case .badPacket:
            "Could not build a DDC/CI packet."
        }
    }
}

struct NativeDDCBackend: Sendable {
    typealias BusTransaction = (inout IOI2CRequest) -> IOReturn

    struct Framebuffer: Sendable {
        let port: io_service_t
        let edid: DisplayIdentity.EDID
    }

    struct IO: Sendable {
        var copyFramebuffers: @Sendable () -> [Framebuffer]
        var releaseFramebuffer: @Sendable (io_service_t) -> Void
        var withOpenBus: @Sendable (io_service_t, (BusTransaction) throws -> Void) throws -> Void

        static let system = IO(
            copyFramebuffers: NativeDDCBackend.copyRegistryFramebuffers,
            releaseFramebuffer: { _ = IOObjectRelease($0) },
            withOpenBus: NativeDDCBackend.withOpenBus
        )
    }

    private let resolveFramebuffer: @Sendable (CGDirectDisplayID) -> io_service_t
    private let io: IO

    init(
        resolveFramebuffer: @escaping @Sendable (CGDirectDisplayID) -> io_service_t = { CGDisplayIOServicePortShim($0) },
        io: IO = .system
    ) {
        self.resolveFramebuffer = resolveFramebuffer
        self.io = io
    }

    func setBrightness(_ value: Int, display: DisplayInfo, isConnectionValid: () -> Bool) throws {
        try setVCPFeature(0x10, value: value, display: display, allowsFallback: true,
                          isConnectionValid: isConnectionValid)
    }

    func setContrast(_ value: Int, display: DisplayInfo, isConnectionValid: () -> Bool) throws {
        try setVCPFeature(0x12, value: value, display: display, allowsFallback: true,
                          isConnectionValid: isConnectionValid)
    }

    func setVolume(_ value: Int, display: DisplayInfo) throws {
        try setVCPFeature(0x62, value: value, display: display)
    }

    private func setVCPFeature(
        _ feature: UInt8, value: Int, display: DisplayInfo, allowsFallback: Bool = false,
        isConnectionValid: () -> Bool = { true }
    ) throws {
        guard !display.isBuiltIn else {
            throw NativeDDCError.builtInDisplay
        }

        guard isConnectionValid() else { throw NativeDDCError.connectionChanged }
        let direct = resolveFramebuffer(display.id)
        if direct != 0 {
            try io.withOpenBus(direct) {
                try Self.send(feature: feature, value: value, transact: $0, isConnectionValid: isConnectionValid)
            }
            return
        }
        guard allowsFallback, display.isDDCTransportEligible, let expected = display.fallbackEDID else {
            throw NativeDDCError.missingFramebuffer
        }

        // Registry metadata locates a candidate. It can still describe the previous monitor
        // after hotplug, so the open bus must independently identify the intended monitor.
        let candidates = io.copyFramebuffers()
        defer { candidates.forEach { io.releaseFramebuffer($0.port) } }
        let matches = candidates.filter { $0.edid == expected }
        guard matches.count <= 1 else { throw NativeDDCError.ambiguousFramebuffer }
        guard let match = matches.first else { throw NativeDDCError.missingFramebuffer }

        try io.withOpenBus(match.port) { transact in
            guard isConnectionValid() else { throw NativeDDCError.connectionChanged }
            guard Self.readEDID(transact: transact) == expected else { throw NativeDDCError.unverifiedMonitor }
            // Read and write on this same open bus. The token can be revoked during the read.
            try Self.send(feature: feature, value: value, transact: transact, isConnectionValid: isConnectionValid)
        }
    }

    private static func copyRegistryFramebuffers() -> [Framebuffer] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(IOFRAMEBUFFER_CONFORMSTO),
                                           &iterator) == kIOReturnSuccess, iterator != 0 else { return [] }
        defer { IOObjectRelease(iterator) }

        var candidates: [Framebuffer] = []
        while case let port = IOIteratorNext(iterator), port != 0 {
            let info = IODisplayCreateInfoDictionary(port, IOOptionBits(kIODisplayMatchingInfo))?.takeRetainedValue()
                as? [String: Any]
            if let vendor = (info?[kDisplayVendorID] as? NSNumber)?.uint32Value,
               let model = (info?[kDisplayProductID] as? NSNumber)?.uint32Value,
               let serial = (info?[kDisplaySerialNumber] as? NSNumber)?.uint32Value,
               let edid = DisplayIdentity.EDID(vendor: vendor, model: model, serial: serial) {
                candidates.append(Framebuffer(port: port, edid: edid))
            } else {
                IOObjectRelease(port)
            }
        }
        guard IOIteratorIsValid(iterator) != 0 else {
            candidates.forEach { _ = IOObjectRelease($0.port) }
            return []
        }
        return candidates
    }

    private static func withOpenBus(
        _ framebuffer: io_service_t, _ operation: (BusTransaction) throws -> Void
    ) throws {
        var busCount = IOItemCount(0)
        let countResult = IOFBGetI2CInterfaceCount(framebuffer, &busCount)
        guard countResult == kIOReturnSuccess else {
            throw NativeDDCError.noUsableBus("I2C count failed: \(countResult)")
        }
        guard busCount > 0 else {
            throw NativeDDCError.noI2CBuses
        }

        var lastFailure = ""
        for bus in 0..<busCount {
            var interface = io_service_t(0)
            let copyResult = IOFBCopyI2CInterfaceForBus(framebuffer, IOOptionBits(bus), &interface)
            guard copyResult == kIOReturnSuccess, interface != 0 else {
                lastFailure = "Bus \(bus) copy failed: \(copyResult)"
                continue
            }
            defer {
                IOObjectRelease(interface)
            }

            var connect: IOI2CConnectRef?
            let openResult = IOI2CInterfaceOpen(interface, IOOptionBits(0), &connect)
            guard openResult == kIOReturnSuccess, let connect else {
                lastFailure = "Bus \(bus) open failed: \(openResult)"
                continue
            }
            defer { IOI2CInterfaceClose(connect, IOOptionBits(0)) }

            do {
                try operation { IOI2CSendRequest(connect, IOOptionBits(0), &$0) }
                return
            } catch NativeDDCError.connectionChanged {
                throw NativeDDCError.connectionChanged
            } catch {
                lastFailure = "Bus \(bus): \(error.localizedDescription)"
            }
        }

        throw NativeDDCError.noUsableBus(lastFailure)
    }

    static func packet(feature: UInt8, value: Int) -> [UInt8] {
        let clamped = UInt16(value.clamped(to: ControlRanges.hardwarePercent))
        let high = UInt8((clamped >> 8) & 0xFF)
        let low = UInt8(clamped & 0xFF)
        var bytes: [UInt8] = [
            0x51,
            0x84,
            0x03,
            feature,
            high,
            low
        ]
        bytes.append(checksum(for: bytes))
        return bytes
    }

    static func checksum(for bytes: [UInt8]) -> UInt8 {
        bytes.reduce(UInt8(0x6E)) { partialResult, byte in
            partialResult ^ byte
        }
    }

    // The hotplug probe uses this same read to verify the original monitor before the swap.
    static func readEDID(transact: BusTransaction) -> DisplayIdentity.EDID? {
        let size = DisplayIdentity.EDID.baseBlockSize
        var block = [UInt8](repeating: 0, count: size)
        var offset: UInt8 = 0
        var request = IOI2CRequest()
        let result = withUnsafePointer(to: &offset) { offsetPointer in
            block.withUnsafeMutableBytes { reply -> IOReturn in
                guard let baseAddress = reply.baseAddress else { return kIOReturnBadArgument }
                request.sendAddress = 0xA0
                request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                request.sendBuffer = vm_address_t(UInt(bitPattern: offsetPointer))
                request.sendBytes = 1
                request.replyAddress = 0xA1
                request.replyTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
                request.replyBuffer = vm_address_t(UInt(bitPattern: baseAddress))
                request.replyBytes = UInt32(size)
                return transact(&request)
            }
        }
        guard result == kIOReturnSuccess, request.result == kIOReturnSuccess,
              request.sendBytes == 1, request.replyBytes == UInt32(size) else { return nil }
        return DisplayIdentity.EDID(baseBlock: block)
    }

    private static func send(
        feature: UInt8, value: Int, transact: BusTransaction, isConnectionValid: () -> Bool
    ) throws {
        var request = IOI2CRequest()
        var packet = Self.packet(feature: feature, value: value)
        guard !packet.isEmpty else {
            throw NativeDDCError.badPacket
        }

        let result = try packet.withUnsafeMutableBytes { rawBuffer -> IOReturn in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kIOReturnBadArgument
            }

            request.sendAddress = 0x6E
            request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
            request.sendBuffer = vm_address_t(UInt(bitPattern: baseAddress))
            request.sendBytes = UInt32(rawBuffer.count)
            request.replyAddress = 0
            request.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
            request.replyBuffer = 0
            request.replyBytes = 0
            request.minReplyDelay = 0
            request.commFlags = 0
            guard isConnectionValid() else { throw NativeDDCError.connectionChanged }
            return transact(&request)
        }

        guard result == kIOReturnSuccess else {
            throw NativeDDCError.noUsableBus("Send failed: \(result)")
        }
        guard request.result == kIOReturnSuccess else {
            throw NativeDDCError.noUsableBus("Transaction failed: \(request.result)")
        }
    }
}
