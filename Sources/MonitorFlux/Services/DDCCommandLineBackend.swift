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
    case commandFailed(String)
    case commandTimedOut(String)

    var errorDescription: String? {
        switch self {
        case .missingTool:
            "No DDC command backend is installed."
        case .invalidDisplayIndex:
            "The DDC display index must be greater than zero."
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
        var processIdentifier: Int32
    }

    var timeout: TimeInterval = 2
    var terminationGrace: TimeInterval = 0.2
    var diagnosticByteLimit = 8 * 1_024

    func run(executableURL: URL, arguments: [String]) throws -> Result {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        let tail = DiagnosticTail(limit: diagnosticByteLimit)
        let readHandle = outputPipe.fileHandleForReading
        readHandle.readabilityHandler = { handle in
            tail.append(handle.availableData)
        }

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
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
        if timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + terminationGrace) == .timedOut {
                #if canImport(Darwin)
                _ = Darwin.kill(pid, SIGKILL)
                #endif
                _ = finished.wait(timeout: .now() + terminationGrace)
            }
        }

        // The child is gone (or has received the escalation). Detach the callback and close the
        // read end instead of waiting for EOF: an unexpected descendant could inherit the write
        // descriptor, and waiting on it would defeat the parent's deadline.
        readHandle.readabilityHandler = nil
        try? readHandle.close()
        process.waitUntilExit()

        return Result(
            terminationStatus: process.terminationStatus,
            timedOut: timedOut,
            diagnosticTail: tail.data,
            processIdentifier: pid
        )
    }
}

private final class DiagnosticTail: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    func append(_ data: Data) {
        guard !data.isEmpty, limit > 0 else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        if data.count >= limit {
            storage = Data(data.suffix(limit))
            return
        }
        storage.append(data)
        if storage.count > limit {
            storage.removeFirst(storage.count - limit)
        }
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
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

    func setBrightness(_ value: Int, displayIndex: Int) throws {
        try run(kind: .brightness, value: value, displayIndex: displayIndex)
    }

    func setContrast(_ value: Int, displayIndex: Int) throws {
        try run(kind: .contrast, value: value, displayIndex: displayIndex)
    }

    private func run(kind: DDCControlKind, value: Int, displayIndex: Int) throws {
        guard let tool else {
            throw DDCBackendError.missingTool
        }
        guard displayIndex > 0 else {
            throw DDCBackendError.invalidDisplayIndex
        }

        let result = try Self.runner.run(
            executableURL: URL(fileURLWithPath: tool.path),
            arguments: tool.arguments(
            kind: kind,
            value: value.clamped(to: ControlRanges.hardwarePercent),
            displayIndex: displayIndex
            )
        )

        let output = String(data: result.diagnosticTail, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if result.timedOut {
            throw DDCBackendError.commandTimedOut(output)
        }
        guard result.terminationStatus == 0 else {
            throw DDCBackendError.commandFailed(output)
        }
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
