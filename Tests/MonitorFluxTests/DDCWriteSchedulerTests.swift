// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import XCTest
@testable import MonitorFlux

@MainActor
final class DDCWriteSchedulerTests: XCTestCase {
    private let interval = 0.045

    func testHundredSlowValuesHaveBoundedPendingAndSettleOnLatest() {
        let scheduler = DDCWriteScheduler(interval: 0)
        let token = connection(generation: 1, id: 7, key: "panel")
        let key = DDCWriteKey(connection: token, control: "brightness")
        scheduler.replaceValidConnections([token])
        let gate = DispatchSemaphore(value: 0)
        let state = LockedState()
        let finished = expectation(description: "latest finished")

        for value in 1...100 {
            scheduler.schedule(key: key, operation: {
                state.enter(value)
                if value == 1 { gate.wait() }
                state.leave()
            }, completion: { _ in
                if value == 100 { finished.fulfill() }
            })
        }

        XCTAssertEqual(scheduler.pendingCount, 1)
        gate.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(state.values, [1, 100])
        XCTAssertEqual(state.maximumConcurrent, 1)
    }

    func testGloballySerialAndFairAcrossKeys() {
        let scheduler = DDCWriteScheduler(interval: 0)
        let first = connection(generation: 1, id: 7, key: "panel-a")
        let second = connection(generation: 1, id: 8, key: "panel-b")
        scheduler.replaceValidConnections([first, second])
        let state = LockedState()
        let gate = DispatchSemaphore(value: 0)
        let finished = expectation(description: "all finished")
        finished.expectedFulfillmentCount = 2

        schedule(1, key: .init(connection: first, control: "brightness"), scheduler: scheduler, state: state, gate: gate, finished: finished)
        schedule(2, key: .init(connection: first, control: "brightness"), scheduler: scheduler, state: state, finished: finished)
        schedule(8, key: .init(connection: second, control: "contrast"), scheduler: scheduler, state: state, finished: finished)
        gate.signal()
        wait(for: [finished], timeout: 3)

        XCTAssertEqual(state.values, [1, 8, 2], "a noisy active key goes behind an unrelated waiting key")
        XCTAssertEqual(state.maximumConcurrent, 1)
    }

    func testInvalidationDropsHeldCommandBeforeBackendEntry() {
        let worker = DispatchQueue(label: "test.ddc.held")
        let workerGate = DispatchSemaphore(value: 0)
        worker.async { workerGate.wait() }
        let scheduler = DDCWriteScheduler(interval: 0, worker: worker)
        let token = connection(generation: 1, id: 7, key: "panel")
        scheduler.replaceValidConnections([token])
        let state = LockedState()
        scheduler.schedule(
            key: .init(connection: token, control: "brightness"),
            operation: { state.enter(1); state.leave() },
            completion: { _ in XCTFail("stale completion must be ignored") }
        )

        scheduler.replaceValidConnections([])
        workerGate.signal()
        let drained = expectation(description: "worker drained")
        worker.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        XCTAssertTrue(state.values.isEmpty)
    }

    func testAlreadyEnteredOldGenerationFinishesSilentlyBeforeNewGenerationRuns() {
        let scheduler = DDCWriteScheduler(interval: 0)
        let old = connection(generation: 1, id: 7, key: "panel")
        let new = connection(generation: 2, id: 7, key: "panel")
        scheduler.replaceValidConnections([old])
        let gate = DispatchSemaphore(value: 0)
        let entered = expectation(description: "old entered")
        let newFinished = expectation(description: "new finished")
        let state = LockedState()
        var oldCompletionCount = 0

        scheduler.schedule(key: .init(connection: old, control: "brightness"), operation: {
            state.enter(1)
            entered.fulfill()
            gate.wait()
            state.leave()
        }, completion: { _ in oldCompletionCount += 1 })
        wait(for: [entered], timeout: 2)
        scheduler.replaceValidConnections([new])
        scheduler.schedule(key: .init(connection: new, control: "brightness"), operation: {
            state.enter(2); state.leave()
        }, completion: { _ in newFinished.fulfill() })
        gate.signal()
        wait(for: [newFinished], timeout: 2)

        XCTAssertEqual(oldCompletionCount, 0)
        XCTAssertEqual(state.values, [1, 2])
        XCTAssertEqual(state.maximumConcurrent, 1)
    }

    func testFastBackendPreservesPerKeyStartIntervalWithoutDelayingOtherKey() {
        let scheduler = DDCWriteScheduler(interval: interval)
        let first = connection(generation: 1, id: 7, key: "panel-a")
        let second = connection(generation: 1, id: 8, key: "panel-b")
        scheduler.replaceValidConnections([first, second])
        let state = LockedState()
        let finished = expectation(description: "writes finished")
        finished.expectedFulfillmentCount = 2

        schedule(1, key: .init(connection: first, control: "brightness"), scheduler: scheduler, state: state, finished: finished)
        schedule(2, key: .init(connection: first, control: "brightness"), scheduler: scheduler, state: state, finished: finished)
        schedule(8, key: .init(connection: second, control: "brightness"), scheduler: scheduler, state: state, finished: finished)
        wait(for: [finished], timeout: 3)

        let starts = state.starts
        XCTAssertLessThan(starts[8]!.timeIntervalSince(starts[1]!), interval / 2)
        XCTAssertGreaterThanOrEqual(starts[2]!.timeIntervalSince(starts[1]!), interval * 0.8)
    }

    func testIdenticalBaseIdentityConnectionsDoNotCoalesce() {
        let scheduler = DDCWriteScheduler(interval: 0)
        let first = connection(generation: 1, id: 7, key: "same-edid")
        let second = connection(generation: 1, id: 8, key: "same-edid#2")
        scheduler.replaceValidConnections([first, second])
        let state = LockedState()
        let finished = expectation(description: "both displays")
        finished.expectedFulfillmentCount = 2

        schedule(70, key: .init(connection: first, control: "brightness"), scheduler: scheduler, state: state, finished: finished)
        schedule(80, key: .init(connection: second, control: "brightness"), scheduler: scheduler, state: state, finished: finished)
        wait(for: [finished], timeout: 2)
        XCTAssertEqual(Set(state.values), [70, 80])
    }

    private func connection(generation: Int, id: CGDirectDisplayID, key: String) -> DDCConnectionToken {
        DDCConnectionToken(generation: generation, routingID: id, effectiveID: id, persistentKey: key)
    }

    private func schedule(
        _ value: Int,
        key: DDCWriteKey,
        scheduler: DDCWriteScheduler,
        state: LockedState,
        gate: DispatchSemaphore? = nil,
        finished: XCTestExpectation
    ) {
        scheduler.schedule(key: key, operation: {
            state.enter(value)
            gate?.wait()
            state.leave()
        }, completion: { _ in finished.fulfill() })
    }
}

private final class LockedState: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [Int] = []
    private(set) var starts: [Int: Date] = [:]
    private(set) var maximumConcurrent = 0
    private var concurrent = 0

    func enter(_ value: Int) {
        lock.lock()
        values.append(value)
        starts[value] = Date()
        concurrent += 1
        maximumConcurrent = max(maximumConcurrent, concurrent)
        lock.unlock()
    }

    func leave() {
        lock.lock()
        concurrent -= 1
        lock.unlock()
    }
}
