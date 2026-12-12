// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Darwin
import Foundation
import IOKit
import IOKit.i2c
import os

@main
enum IntelDDCHotplug {
    private static let usage = """
    Usage
      verify_intel_ddc_hotplug.sh list
      verify_intel_ddc_hotplug.sh write <original-identity> <brightness 10-90>
      verify_intel_ddc_hotplug.sh swap <original-identity> <replacement-identity>
      verify_intel_ddc_hotplug.sh self-test

    The write mode sends a real brightness command. Swap mode permits only EDID reads.
    """

    private struct SwapObservation: Sendable {
        var swapConfirmed = false
        var rejectedIdentities: Set<String> = []
        var blockedAddress: UInt32?
    }

    private enum SwapResult {
        case rejectedReplacement
        case blockedTransaction(UInt32)
        case unexpectedSuccess
        case inconclusive(String)

        var exitCode: Int32 {
            switch self {
            case .rejectedReplacement: 0
            case .blockedTransaction, .unexpectedSuccess: 1
            case .inconclusive: 2
            }
        }

        var summary: String {
            switch self {
            case .rejectedReplacement:
                "PASS. Read the replacement’s EDID and rejected the command with zero write attempts."
            case .blockedTransaction(0x6E):
                "FAIL. Blocked an attempted DDC/CI write to 0x6E before IOKit."
            case .blockedTransaction(let address):
                "FAIL. Blocked an unexpected I²C transaction to 0x\(String(address, radix: 16)) before IOKit."
            case .unexpectedSuccess:
                "FAIL. The fallback reported success during the swap."
            case .inconclusive(let reason):
                "INCONCLUSIVE. \(reason)"
            }
        }
    }

    static func main() async {
        exit(await run(Array(CommandLine.arguments.dropFirst())))
    }

    @MainActor
    private static func run(_ arguments: [String]) async -> Int32 {
        switch (arguments.first, arguments.count) {
        case (nil, 0), ("--help", 1), ("-h", 1):
            print(usage)
            return 0
        case ("self-test", 1):
            return selfTest()
        case ("list", 1), ("write", 3), ("swap", 3):
            guard isNativeIntel else {
                print("Hardware modes require a native Intel Mac. Use self-test for a simulated check.")
                return 2
            }
            return await runHardware(arguments)
        default:
            print(usage)
            return 2
        }
    }

    private static var isNativeIntel: Bool {
        #if arch(x86_64)
        var translated: Int32 = 0
        var size = MemoryLayout.size(ofValue: translated)
        if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 {
            return translated == 0
        }
        return errno == ENOENT
        #else
        return false
        #endif
    }

    @MainActor
    private static func runHardware(_ arguments: [String]) async -> Int32 {
        let displays = DisplayService().listDisplays().filter {
            $0.isDDCTransportEligible && $0.mirrorMaster == nil && $0.fallbackEDID != nil
        }
        if arguments[0] == "list" {
            if displays.isEmpty { print("No eligible external monitor with a unique EDID identity is online.") }
            for display in displays { print("\(display.key)\t\(display.name)") }
            return 0
        }

        guard let original = displays.first(where: { $0.key == arguments[1] }) else {
            print("Original monitor \(arguments[1]) is unavailable. Use list to find its EDID identity.")
            return 2
        }
        return await Task.detached {
            runCommand(arguments, original: original)
        }.value
    }

    private static func runCommand(_ arguments: [String], original: DisplayInfo) -> Int32 {
        if arguments[0] == "write" {
            guard !LaunchEnvironment.usesSafeMode(ProcessInfo.processInfo.environment) else {
                print("The real brightness control is disabled in safe mode.")
                return 2
            }
            guard let value = Int(arguments[2]), (10...90).contains(value) else {
                print("Brightness must be a whole number from 10 to 90.")
                return 2
            }
            do {
                try NativeDDCBackend(resolveFramebuffer: { _ in 0 })
                    .setBrightness(value, display: original, isConnectionValid: { true })
                print("Brightness command succeeded for \(original.key).")
                return 0
            } catch {
                print("FAIL. \(error.localizedDescription)")
                return 1
            }
        }

        let replacement = arguments[2]
        guard !replacement.isEmpty, replacement != original.key else {
            print("Choose a replacement monitor with a distinct EDID identity.")
            return 2
        }
        let result = swap(original: original, replacement: replacement, system: .system) {
            FileHandle.standardError.write(Data("""
            Bus open for \(original.name) (\(original.key)).
            Swap in \(replacement) on the same cable and press Enter once its picture is stable.\n
            """.utf8))
            return readLine() != nil
        }
        print(result.summary)
        return result.exitCode
    }

    private static func swap(
        original: DisplayInfo, replacement: String, system: NativeDDCBackend.IO,
        confirmSwap: @escaping @Sendable () -> Bool
    ) -> SwapResult {
        let observation = OSAllocatedUnfairLock(initialState: SwapObservation())
        var io = system
        io.withOpenBus = { port, operation in
            try system.withOpenBus(port) { transact in
                // The registry candidate is retained and the bus is open before the swap.
                if !observation.withLock({ $0.swapConfirmed }) {
                    guard confirmSwap() else { throw NativeDDCError.connectionChanged }
                    observation.withLock { $0.swapConfirmed = true }
                }
                // Keep later buses from issuing transactions after a veto.
                guard observation.withLock({ $0.blockedAddress == nil }) else {
                    throw NativeDDCError.connectionChanged
                }
                try checkBus(operation, using: transact, observation: observation)
            }
        }

        let rejection: String?
        do {
            // Keep the route token valid so the live EDID check must reject the replacement.
            try NativeDDCBackend(resolveFramebuffer: { _ in 0 }, io: io)
                .setBrightness(50, display: original, isConnectionValid: { true })
            rejection = nil
        } catch {
            rejection = error.localizedDescription
        }
        let observed = observation.withLock { $0 }
        if let address = observed.blockedAddress { return .blockedTransaction(address) }
        guard let rejection else { return .unexpectedSuccess }
        if observed.rejectedIdentities.contains(replacement) { return .rejectedReplacement }

        let identities = observed.rejectedIdentities.sorted().joined(separator: ", ")
        let detail = identities.isEmpty ? "No confirmed EDID mismatch." : "Rejected \(identities)."
        return .inconclusive("Expected replacement \(replacement). \(detail) \(rejection)")
    }

    private static func checkBus(
        _ operation: (NativeDDCBackend.BusTransaction) throws -> Void,
        using transact: NativeDDCBackend.BusTransaction,
        observation: OSAllocatedUnfairLock<SwapObservation>
    ) throws {
        var liveIdentity: String?
        do {
            // The wrapper borrows the transaction only for this synchronous operation.
            try withoutActuallyEscaping(transact) { forward in
                try operation { request in
                    guard isBaseEDIDRead(request) else {
                        let address = request.sendAddress
                        observation.withLock { $0.blockedAddress = address }
                        return kIOReturnNotPermitted
                    }
                    let result = forward(&request)
                    liveIdentity = readIdentity(from: request, result: result)
                    return result
                }
            }
        } catch NativeDDCError.unverifiedMonitor {
            // Match the rejection to the EDID on this bus before IOKit retries another bus.
            if let liveIdentity {
                _ = observation.withLock { $0.rejectedIdentities.insert(liveIdentity) }
            }
            throw NativeDDCError.unverifiedMonitor
        }
    }

    private static func isBaseEDIDRead(_ request: IOI2CRequest) -> Bool {
        let simple = IOOptionBits(kIOI2CSimpleTransactionType)
        guard request.sendAddress == 0xA0, request.replyAddress == 0xA1,
              request.sendTransactionType == simple, request.replyTransactionType == simple,
              request.sendBytes == 1, request.replyBytes == UInt32(DisplayIdentity.EDID.baseBlockSize),
              request.commFlags == 0, request.replyBuffer != 0,
              let offset = UnsafePointer<UInt8>(bitPattern: request.sendBuffer) else { return false }
        return offset.pointee == 0
    }

    private static func readIdentity(from request: IOI2CRequest, result: IOReturn) -> String? {
        let size = DisplayIdentity.EDID.baseBlockSize
        guard result == kIOReturnSuccess, request.result == kIOReturnSuccess,
              request.sendBytes == 1, request.replyBytes == UInt32(size),
              let reply = UnsafePointer<UInt8>(bitPattern: request.replyBuffer),
              let edid = DisplayIdentity.EDID(baseBlock: Array(UnsafeBufferPointer(start: reply, count: size)))
        else { return nil }
        return DisplayIdentity.key(vendor: edid.vendor, model: edid.model, serial: edid.serial, displayID: 0)
    }

    private static func selfTest() -> Int32 {
        let vendor: UInt32 = 0x10AC
        let originalKey = DisplayIdentity.key(vendor: vendor, model: 1, serial: 10, displayID: 42)
        let replacementKey = DisplayIdentity.key(vendor: vendor, model: 1, serial: 20, displayID: 42)
        let original = DisplayInfo(id: 42, name: "Original", persistentID: originalKey,
                                   frameDescription: "", isBuiltIn: false,
                                   fallbackEDID: DisplayIdentity.EDID(vendor: vendor, model: 1, serial: 10))
        guard let edid = original.fallbackEDID else { return 1 }

        // A stale original EDID drives the real backend to attempt Set VCP. The test
        // transport must see only the EDID read, and the attempt must fail the whole run.
        for serial: UInt8 in [20, 10, 30, 0] {
            var block: [UInt8] = [0, 255, 255, 255, 255, 255, 255, 0, 0x10, 0xAC, 1, 0, serial]
            block += Array(repeating: 0, count: DisplayIdentity.EDID.baseBlockSize - 1 - block.count)
            block.append(0 &- block.reduce(UInt8(0), &+))
            let replyBlock = block
            let forwarded = OSAllocatedUnfairLock(initialState: [UInt32]())
            let system = NativeDDCBackend.IO(copyFramebuffers: { [.init(port: 42, edid: edid)] },
                                             releaseFramebuffer: { _ in },
                                             withOpenBus: { _, operation in
                try operation { request in
                    let address = request.sendAddress
                    forwarded.withLock { $0.append(address) }
                    if serial == 0 { return kIOReturnNoDevice }
                    if address == 0xA0, let reply = UnsafeMutablePointer<UInt8>(bitPattern: request.replyBuffer) {
                        for index in replyBlock.indices { reply[index] = replyBlock[index] }
                    }
                    request.result = kIOReturnSuccess
                    return kIOReturnSuccess
                }
            })
            let result = swap(original: original, replacement: replacementKey, system: system, confirmSwap: { true })
            let expected = switch (serial, result, result.exitCode) {
            case (20, .rejectedReplacement, 0), (10, .blockedTransaction(0x6E), 1),
                 (30, .inconclusive, 2), (0, .inconclusive, 2): true
            default: false
            }
            let forwardedAddresses = forwarded.withLock { $0 }
            guard expected, forwardedAddresses == [0xA0] else {
                print("FAIL. Simulated EDID serial \(serial). \(result.summary) Forwarded addresses \(forwardedAddresses).")
                return 1
            }
        }
        print("PASS. Rejected the simulated replacement and blocked the stale-identity write.")
        print("A different monitor and a disconnected bus both returned inconclusive results.")
        return 0
    }
}
