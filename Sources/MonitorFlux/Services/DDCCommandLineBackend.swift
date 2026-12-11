// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

struct DDCBackendStatus: Equatable, Sendable {
    let isAvailable: Bool
    let toolName: String
    let toolPath: String?

    static let unavailable = DDCBackendStatus(
        isAvailable: false,
        toolName: "None",
        toolPath: nil
    )
}

enum DDCControlKind: Sendable {
    case brightness
    case contrast
}

enum DDCBackendError: LocalizedError, Sendable {
    case missingTool
    case invalidDisplayIndex
    case displayIndexMismatch
    case displayConnectionChanged
    case commandFailed(String)
    case commandTimedOut(String)

    var errorDescription: String? {
        switch self {
        case .missingTool:
            "No DDC command backend is installed."
        case .invalidDisplayIndex:
            "The DDC display index must be greater than zero."
        case .displayIndexMismatch:
            "The configured ddcctl index could not be verified for this display."
        case .displayConnectionChanged:
            "The display connection changed before ddcctl could write."
        case .commandFailed(let output):
            output.isEmpty ? "The DDC command failed." : output
        case .commandTimedOut(let output):
            output.isEmpty ? "The DDC command timed out." : "The DDC command timed out: \(output)"
        }
    }
}

/// Runs one optional command-line fallback with a hard deadline and a bounded diagnostic tail.
/// This is deliberately synchronous: the caller already owns the serialized DDC executor, while
/// the pipe reader must remain concurrent so a noisy child cannot fill its kernel buffer.
struct BoundedProcessRunner {
    struct Result {
        var terminationStatus: Int32
        var timedOut: Bool
        var diagnosticTail: Data
        var outputWasComplete: Bool
        var processIdentifier: Int32
    }

    var timeout: TimeInterval = 2
    var terminationGrace: TimeInterval = 0.2
    var diagnosticByteLimit = 8 * 1_024

    func run(executableURL: URL, arguments: [String], beforeLaunch: () throws -> Void = {}) throws -> Result {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        let tail = DiagnosticTail(limit: diagnosticByteLimit)
        let readHandle = outputPipe.fileHandleForReading
        let drained = DispatchSemaphore(value: 0)
        readHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                drained.signal()
            } else {
                tail.append(data)
            }
        }

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try beforeLaunch()
            try process.run()
        } catch {
            readHandle.readabilityHandler = nil
            try? readHandle.close()
            try? outputPipe.fileHandleForWriting.close()
            throw error
        }
        try? outputPipe.fileHandleForWriting.close()
        let pid = process.processIdentifier

        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        var didDrain = false
        if timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + terminationGrace) == .timedOut {
                #if canImport(Darwin)
                _ = Darwin.kill(pid, SIGKILL)
                #endif
                _ = finished.wait(timeout: .now() + terminationGrace)
            }
        } else {
            // A fast child may exit before its last output has reached the reader. Give it a
            // bounded chance to drain in case an unexpected descendant holds the pipe open.
            didDrain = drained.wait(timeout: .now() + terminationGrace) == .success
        }

        // The child is gone (or has received the escalation). Detach the callback and close the
        // read end instead of waiting for EOF: an unexpected descendant could inherit the write
        // descriptor, and waiting on it would defeat the parent's deadline.
        readHandle.readabilityHandler = nil
        try? readHandle.close()
        process.waitUntilExit()
        let output = tail.snapshot

        return Result(
            terminationStatus: process.terminationStatus,
            timedOut: timedOut,
            diagnosticTail: output.data,
            outputWasComplete: didDrain && !output.truncated,
            processIdentifier: pid
        )
    }
}

private final class DiagnosticTail: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()
    private var truncated = false

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        truncated = truncated || storage.count + data.count > limit
        if data.count >= limit {
            storage = Data(data.suffix(limit))
            return
        }
        storage.append(data)
        if storage.count > limit {
            storage.removeFirst(storage.count - limit)
        }
    }

    var snapshot: (data: Data, truncated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (storage, truncated)
    }
}

struct DDCCommandLineBackend: Sendable {
    private static let runner = BoundedProcessRunner()
    private enum Tool: Sendable {
        case ddcctl(URL)

        var name: String {
            switch self {
            case .ddcctl:
                "ddcctl"
            }
        }

        var path: String {
            switch self {
            case .ddcctl(let url):
                url.path
            }
        }

        func arguments(kind: DDCControlKind, value: Int, displayIndex: Int) -> [String] {
            switch self {
            case .ddcctl:
                switch kind {
                case .brightness:
                    ["-d", "\(displayIndex)", "-b", "\(value)"]
                case .contrast:
                    ["-d", "\(displayIndex)", "-c", "\(value)"]
                }
            }
        }
    }

    private let tool: Tool?

    init() {
        tool = Self.detectTool()
    }

    init(ddcctlURL: URL) {
        tool = .ddcctl(ddcctlURL)
    }

    var status: DDCBackendStatus {
        guard let tool else {
            return .unavailable
        }

        return DDCBackendStatus(
            isAvailable: true,
            toolName: tool.name,
            toolPath: tool.path
        )
    }

    func set(
        _ kind: DDCControlKind, value: Int, displayIndex: Int, displayID: UInt32,
        isConnectionValid: () -> Bool
    ) throws {
        guard let tool else {
            throw DDCBackendError.missingTool
        }
        guard displayIndex > 0 else {
            throw DDCBackendError.invalidDisplayIndex
        }
        let url = URL(fileURLWithPath: tool.path)
        // Upstream ddcctl enumerates its displays before handling -h. A saved ordinal can
        // become stale after hotplug or reordering, so match it against that tool's own list.
        // The writer enumerates again. A topology change between invocations can still race it.
        let listing = try run(executable: url, arguments: ["-h"], requireCompleteOutput: true,
                              isConnectionValid: isConnectionValid)
        guard let ids = Self.displayIDs(in: listing), ids.indices.contains(displayIndex - 1),
              ids[displayIndex - 1] == displayID else {
            throw DDCBackendError.displayIndexMismatch
        }
        let arguments = tool.arguments(
            kind: kind, value: value.clamped(to: ControlRanges.hardwarePercent), displayIndex: displayIndex
        )
        let output = try run(executable: url, arguments: arguments, isConnectionValid: isConnectionValid)
        // ddcctl can log a transport failure and still exit with status zero.
        if output.contains("E: Failed to send DDC command!") {
            throw DDCBackendError.commandFailed("ddcctl could not send the display command.")
        }
    }

    private static func displayIDs(in listing: String) -> [UInt32]? {
        let lines = listing.split(whereSeparator: \.isNewline).map { line in
            // Debug builds print through NSLog, which adds a timestamp and process prefix.
            let prefix = line.prefixMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2} [^\]]+\] /#)
            return line[(prefix?.range.upperBound ?? line.startIndex)...]
        }
        let records = lines.filter { $0.hasPrefix("D: CGDisplay ") }
        let ids = records.compactMap { line in
            line.prefixMatch(of: #/D: CGDisplay \S+ dispID\(#([0-9]+)\) /#).flatMap { UInt32($0.1) }
        }
        let counts = lines.filter { $0.hasPrefix("I: found ") }
        guard counts.count == 1,
              let count = counts[0].wholeMatch(of: #/I: found ([0-9]+) external displays?/#),
              Int(count.1) == ids.count, records.count == ids.count,
              !ids.contains(0), Set(ids).count == ids.count else { return nil }
        return ids
    }

    private func run(
        executable: URL, arguments: [String], requireCompleteOutput: Bool = false,
        isConnectionValid: () -> Bool
    ) throws -> String {
        let result = try Self.runner.run(executableURL: executable, arguments: arguments) {
            guard isConnectionValid() else { throw DDCBackendError.displayConnectionChanged }
        }
        let output = String(decoding: result.diagnosticTail, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if result.timedOut {
            throw DDCBackendError.commandTimedOut(output)
        }
        guard result.terminationStatus == 0 else {
            throw DDCBackendError.commandFailed(output)
        }
        if requireCompleteOutput, !result.outputWasComplete {
            throw DDCBackendError.displayIndexMismatch
        }
        return output
    }

    private static func detectTool() -> Tool? {
        let candidates = executableCandidates(named: "ddcctl")
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return .ddcctl(candidate)
        }
        return nil
    }

    private static func executableCandidates(named name: String) -> [URL] {
        var paths = Set<String>()
        let pathValue = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for folder in pathValue.split(separator: ":") {
            paths.insert(String(folder))
        }
        paths.formUnion(["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])

        return paths
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .sorted { $0.path < $1.path }
    }
}
