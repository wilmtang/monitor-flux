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
        var rejectedIdentity: String?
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
                "PASS. Verified both monitors on the same open bus and rejected the replacement with zero write attempts."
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
            Verified \(original.name) (\(original.key)) on the open bus.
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
        guard let originalEDID = original.fallbackEDID else {
            return .inconclusive("The original monitor has no unique EDID identity.")
        }
        let observation = OSAllocatedUnfairLock(initialState: SwapObservation())
        var io = system
        io.withOpenBus = { port, operation in
            try system.withOpenBus(port) { transact in
                // Keep later buses from issuing transactions after a veto.
                guard observation.withLock({ $0.blockedAddress == nil }) else {
                    throw NativeDDCError.connectionChanged
                }
                try checkBus(operation, using: transact, original: originalEDID,
                             confirmSwap: confirmSwap, observation: observation)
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
        guard observed.swapConfirmed else {
            return .inconclusive("Swap not confirmed on a bus verified for \(original.key). \(rejection)")
        }
        if observed.rejectedIdentity == replacement { return .rejectedReplacement }

        let detail = observed.rejectedIdentity.map { "Rejected \($0)." } ?? "No confirmed EDID mismatch on the original bus."
        return .inconclusive("Expected replacement \(replacement). \(detail) \(rejection)")
    }

    private static func checkBus(
        _ operation: (NativeDDCBackend.BusTransaction) throws -> Void,
        using transact: NativeDDCBackend.BusTransaction,
        original: DisplayIdentity.EDID,
        confirmSwap: () -> Bool,
        observation: OSAllocatedUnfairLock<SwapObservation>
    ) throws {
        // Only the open connection that observed the original and prompted for the swap
        // can prove a replacement. Keep intercepting writes on subsequent bus retries.
        let isSwapBus = observation.withLock { !$0.swapConfirmed }
        var liveIdentity: String?
        do {
            // The wrapper borrows the transaction only for this synchronous operation.
            try withoutActuallyEscaping(transact) { forward in
                let readOnly: NativeDDCBackend.BusTransaction = { request in
                    guard isBaseEDIDRead(request) else {
                        let address = request.sendAddress
                        observation.withLock { $0.blockedAddress = address }
                        return kIOReturnNotPermitted
                    }
                    return forward(&request)
                }
                if isSwapBus {
                    guard NativeDDCBackend.readEDID(transact: readOnly) == original else {
                        throw NativeDDCError.unverifiedMonitor
                    }
                    guard confirmSwap() else { throw NativeDDCError.connectionChanged }
                    observation.withLock { $0.swapConfirmed = true }
                }
                try operation { request in
                    let result = readOnly(&request)
                    if isSwapBus { liveIdentity = readIdentity(from: request, result: result) }
                    return result
                }
            }
        } catch NativeDDCError.unverifiedMonitor {
            if let liveIdentity {
                observation.withLock { $0.rejectedIdentity = liveIdentity }
            }
            throw NativeDDCError.unverifiedMonitor
        }
    }

    private static func isBaseEDIDRead(_ request: IOI2CRequest) -> Bool {
        let simple = IOOptionBits(kIOI2CSimpleTransactionType)
        guard request.sendAddress == 0xA0, request.replyAddress == 0xA1,
              request.sendTransactionType == simple, request.replyTransactionType == simple,
              request.sendBytes == 1, request.replyBytes == UInt32(DisplayIdentity.EDID.baseBlockSize),
              request.commFlags == 0, request.completion == nil, request.replyBuffer != 0,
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
        typealias Bus = (before: UInt8, after: UInt8)
        enum Event: Equatable {
            case read(UInt8)
            case prompt
            case unexpectedTransaction(UInt32)
        }

        let vendor: UInt32 = 0x10AC
        let originalKey = DisplayIdentity.key(vendor: vendor, model: 1, serial: 10, displayID: 42)
        let replacementKey = DisplayIdentity.key(vendor: vendor, model: 1, serial: 20, displayID: 42)
        let original = DisplayInfo(id: 42, name: "Original", persistentID: originalKey,
                                   frameDescription: "", isBuiltIn: false,
                                   fallbackEDID: DisplayIdentity.EDID(vendor: vendor, model: 1, serial: 10))
        guard let edid = original.fallbackEDID else { return 1 }

        // Each bus reports its "before" serial until the prompt. Zero means disconnected.
        let scenarios: [(name: String, buses: [Bus], code: Int32, events: [Event])] = [
            ("already replaced", [(20, 20)], 2, [.read(20)]),
            ("no original on any bus", [(30, 30), (20, 20)], 2, [.read(30), .read(20)]),
            ("same-bus swap", [(10, 20)], 0, [.read(10), .prompt, .read(20)]),
            ("unusable first bus", [(0, 0), (10, 20)], 0, [.read(0), .read(10), .prompt, .read(20)]),
            ("different monitor", [(10, 30)], 2, [.read(10), .prompt, .read(30)]),
            ("disconnect", [(10, 0)], 2, [.read(10), .prompt, .read(0)]),
            ("replacement on retry only", [(10, 0), (20, 20)], 2, [.read(10), .prompt, .read(0), .read(20)]),
            ("stale identity", [(10, 10)], 1, [.read(10), .prompt, .read(10)]),
            ("write on retry", [(10, 20), (10, 10)], 1, [.read(10), .prompt, .read(20), .read(10)]),
        ]
        var failed = false
        for scenario in scenarios {
            let events = OSAllocatedUnfairLock(initialState: [Event]())
            let system = NativeDDCBackend.IO(
                copyFramebuffers: { [.init(port: 42, edid: edid)] },
                releaseFramebuffer: { _ in },
                withOpenBus: { _, operation in
                    // Mirror the native bus loop, including its wrapping of identity errors.
                    for bus in scenario.buses {
                        do {
                            try operation { request in
                                guard request.sendAddress == 0xA0, isBaseEDIDRead(request) else {
                                    let address = request.sendAddress
                                    events.withLock { $0.append(.unexpectedTransaction(address)) }
                                    return kIOReturnNotPermitted
                                }
                                let serial = events.withLock { log in
                                    let serial = log.contains(.prompt) ? bus.after : bus.before
                                    log.append(.read(serial))
                                    return serial
                                }
                                return simulateEDID(serial: serial, request: &request)
                            }
                            return
                        } catch NativeDDCError.connectionChanged {
                            throw NativeDDCError.connectionChanged
                        } catch {
                            continue
                        }
                    }
                    throw NativeDDCError.noUsableBus("Simulated bus failure.")
                }
            )
            let result = swap(original: original, replacement: replacementKey, system: system) {
                events.withLock { $0.append(.prompt) }
                return true
            }
            let expected = switch (scenario.code, result) {
            case (0, .rejectedReplacement), (1, .blockedTransaction(0x6E)), (2, .inconclusive): true
            default: false
            }
            let trace = events.withLock { $0 }
            if !expected || result.exitCode != scenario.code || trace != scenario.events {
                let steps = trace.map { String(describing: $0) }.joined(separator: ", ")
                print("FAIL. \(scenario.name) returned \(result.exitCode) (\(result)), expected \(scenario.code). Events [\(steps)].")
                failed = true
            }
        }
        if failed { return 1 }
        print("PASS. Verified same-bus swaps and write blocking across \(scenarios.count) simulated scenarios.")
        return 0
    }

    private static func simulateEDID(serial: UInt8, request: inout IOI2CRequest) -> IOReturn {
        guard serial != 0, let reply = UnsafeMutablePointer<UInt8>(bitPattern: request.replyBuffer) else {
            return kIOReturnNoDevice
        }
        var block: [UInt8] = [0, 255, 255, 255, 255, 255, 255, 0, 0x10, 0xAC, 1, 0, serial]
        block += Array(repeating: 0, count: DisplayIdentity.EDID.baseBlockSize - 1 - block.count)
        block.append(0 &- block.reduce(UInt8(0), &+))
        for index in block.indices { reply[index] = block[index] }
        request.result = kIOReturnSuccess
        return kIOReturnSuccess
    }
}
