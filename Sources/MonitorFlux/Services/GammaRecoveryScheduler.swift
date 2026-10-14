// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

/// A short read-back window after a settled display change. A successful first write does not
/// end it: WindowServer can reset the LUT later without another configuration callback.
/// The absolute deadline prevents delayed work from becoming a minute-late color change.
@MainActor
final class GammaRecoveryScheduler {
    private let interval: Duration
    private let window: Duration
    private let sleep: @MainActor (Duration) async throws -> Void
    private let now: @MainActor () -> ContinuousClock.Instant
    private var task: Task<Void, Never>?
    private var generation = 0

    init(
        interval: Duration = .milliseconds(500),
        window: Duration = .seconds(10),
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        precondition(interval > .zero && window > .zero)
        self.interval = interval
        self.window = window
        self.sleep = sleep
        self.now = now
    }

    func start(check: @escaping @MainActor () -> Void) {
        cancel()
        let generation = generation
        let deadline = now().advanced(by: window)
        let interval = interval
        let sleep = sleep
        let now = now
        task = Task { [weak self] in
            while !Task.isCancelled, now() < deadline {
                do {
                    try await sleep(min(interval, now().duration(to: deadline)))
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let self, self.generation == generation,
                      now() <= deadline
                else { return }
                check()
            }
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }

    deinit {
        task?.cancel()
    }
}
