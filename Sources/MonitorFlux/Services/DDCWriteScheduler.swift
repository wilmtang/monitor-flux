// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import CoreGraphics
import Foundation

/// A DDC route is valid only for one settled topology generation and one concrete physical
/// display. Numeric display IDs are recyclable, and serial-less identical monitors receive
/// distinct live `persistentKey` suffixes, so all four fields participate in identity.
struct DDCConnectionToken: Hashable, Sendable {
    var generation: Int
    var routingID: CGDirectDisplayID
    var effectiveID: CGDirectDisplayID
    var persistentKey: String
}

struct DDCWriteKey: Hashable, Sendable {
    var connection: DDCConnectionToken
    var control: String
}

/// Completion-aware, globally serialized DDC executor. Each key owns at most one latest pending
/// command while a backend call is active. This bounds drag backlog, preserves the leading write
/// and final trailing value, and lets unrelated controls take fair turns without inheriting one
/// another's 45 ms throttle window.
@MainActor
final class DDCWriteScheduler {
    enum Outcome: Sendable {
        case succeeded
        case failed(String)
    }

    typealias Operation = @Sendable () throws -> Void
    typealias Completion = @MainActor (Outcome) -> Void

    private struct Command {
        var key: DDCWriteKey
        var operation: Operation
        var completion: Completion
    }

    /// Shared with the worker queue. Invalidating connections is synchronous, so a command held
    /// in the queue but not yet at backend entry is dropped before it can touch hardware.
    private final class Validity: @unchecked Sendable {
        private let lock = NSLock()
        private var connections: Set<DDCConnectionToken> = []

        func replace(with next: Set<DDCConnectionToken>) {
            lock.lock()
            connections = next
            lock.unlock()
        }

        func contains(_ token: DDCConnectionToken) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return connections.contains(token)
        }
    }

    private final class WorkBox: @unchecked Sendable {
        let command: Command
        init(_ command: Command) { self.command = command }
    }

    private let interval: TimeInterval
    private let worker: DispatchQueue
    private let validity = Validity()
    private var pending: [DDCWriteKey: Command] = [:]
    private var fairKeys: [DDCWriteKey] = []
    private var active: Command?
    private var lastStart: [DDCWriteKey: DispatchTime] = [:]
    private var wakeItem: DispatchWorkItem?
    private var idleCallbacks: [@MainActor () -> Void] = []
    private var isDrainingIdleCallbacks = false

    init(
        interval: TimeInterval = 0.045,
        worker: DispatchQueue = DispatchQueue(label: "app.monitorflux.ddc", qos: .userInitiated)
    ) {
        self.interval = interval
        self.worker = worker
    }

    var pendingCount: Int { pending.count }
    var hasActiveCommand: Bool { active != nil }

    /// Discovery and EDID reads can outlive the route that was valid at backend entry.
    func validityCheck(for connection: DDCConnectionToken) -> @Sendable () -> Bool {
        { [validity] in validity.contains(connection) }
    }

    /// Run `callback` once no command is active or pending. Callbacks run exactly once, in
    /// registration order. Reentrancy: a callback that queues new work leaves the remaining
    /// callbacks registered until the scheduler is idle again; one registered from inside a
    /// callback runs after every callback already waiting, never ahead of them.
    func whenIdle(_ callback: @escaping @MainActor () -> Void) {
        if active == nil, pending.isEmpty, idleCallbacks.isEmpty, !isDrainingIdleCallbacks {
            callback()
        } else {
            idleCallbacks.append(callback)
            drainIdleCallbacksIfIdle()
        }
    }

    /// The single idle-notification path, invoked after every transition that can empty the
    /// queue: a finished command and an invalidation that drops pending-only work.
    private func drainIdleCallbacksIfIdle() {
        guard !isDrainingIdleCallbacks else { return }
        isDrainingIdleCallbacks = true
        defer { isDrainingIdleCallbacks = false }
        while active == nil, pending.isEmpty, !idleCallbacks.isEmpty {
            // Remove before invoking so a callback can never run twice.
            let callback = idleCallbacks.removeFirst()
            callback()
        }
    }

    /// Atomically replace the routes allowed to enter the backend. Pending commands for older
    /// routes are removed. An already-entered backend call cannot be canceled, but its completion
    /// is ignored and the serial worker prevents a newer generation from overlapping it.
    func replaceValidConnections(_ connections: Set<DDCConnectionToken>) {
        validity.replace(with: connections)
        pending = pending.filter { connections.contains($0.key.connection) }
        fairKeys.removeAll { pending[$0] == nil }
        lastStart = lastStart.filter { connections.contains($0.key.connection) }
        reschedulePump()
        // Dropping throttled pending-only work can empty the queue without any `finish`.
        drainIdleCallbacksIfIdle()
    }

    /// Submit the latest desired command for a connection/control. The first value starts on the
    /// leading edge; while it is active or throttled, newer values replace one pending slot.
    func schedule(
        key: DDCWriteKey,
        operation: @escaping Operation,
        completion: @escaping Completion
    ) {
        guard validity.contains(key.connection) else {
            return
        }
        if pending[key] == nil {
            fairKeys.append(key)
        }
        pending[key] = Command(key: key, operation: operation, completion: completion)
        pump()
    }

    private func reschedulePump() {
        wakeItem?.cancel()
        wakeItem = nil
        pump()
    }

    private func pump() {
        guard active == nil, !fairKeys.isEmpty else {
            return
        }
        wakeItem?.cancel()
        wakeItem = nil

        let now = DispatchTime.now()
        var selectedIndex: Int?
        var shortestDelay = TimeInterval.infinity
        for (index, key) in fairKeys.enumerated() {
            guard pending[key] != nil else { continue }
            let elapsed = lastStart[key].map {
                Double(now.uptimeNanoseconds &- $0.uptimeNanoseconds) / 1_000_000_000
            } ?? .infinity
            if elapsed >= interval {
                selectedIndex = index
                break
            }
            shortestDelay = min(shortestDelay, interval - elapsed)
        }

        guard let selectedIndex else {
            guard shortestDelay.isFinite else { return }
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.pump() }
            }
            wakeItem = item
            DispatchQueue.main.asyncAfter(deadline: now + shortestDelay, execute: item)
            return
        }

        let key = fairKeys.remove(at: selectedIndex)
        guard let command = pending.removeValue(forKey: key) else {
            pump()
            return
        }
        active = command
        lastStart[key] = now
        let validity = validity
        let box = WorkBox(command)
        worker.async { [weak self, validity, box] in
            // This is the final fence immediately before backend entry. A command invalidated
            // while waiting behind another slow monitor never calls its operation.
            let outcome: Outcome?
            if validity.contains(box.command.key.connection) {
                do {
                    try box.command.operation()
                    outcome = .succeeded
                } catch {
                    outcome = .failed(error.localizedDescription)
                }
            } else {
                outcome = nil
            }
            // AppKit waits for a deferred quit in its modal-panel mode. In-flight writes
            // and the quit restoration both need their completions in that mode.
            RunLoop.main.perform(inModes: [.common, .modalPanel]) { [weak self] in
                MainActor.assumeIsolated { self?.finish(box.command, outcome: outcome) }
            }
        }
    }

    private func finish(_ command: Command, outcome: Outcome?) {
        guard active?.key == command.key else {
            return
        }
        active = nil
        // If reconfiguration began during an already-entered call, neither success nor failure is
        // authoritative for the new connection. The desired preference is replayed after settle.
        if let outcome, validity.contains(command.key.connection) {
            // Failures are actionable immediately. Successful leading/intermediate writes stay
            // internal while a newer value is pending; only the settled success updates UI state.
            if case .failed = outcome {
                command.completion(outcome)
            } else if pending[command.key] == nil {
                command.completion(outcome)
            }
        }
        // A key that accumulated another value while active goes behind unrelated waiting keys.
        // Otherwise one noisy slider can repeatedly win the head slot and starve a second panel.
        if fairKeys.count > 1,
           let repeatedIndex = fairKeys.firstIndex(of: command.key) {
            let repeated = fairKeys.remove(at: repeatedIndex)
            fairKeys.append(repeated)
        }
        pump()
        drainIdleCallbacksIfIdle()
    }
}
