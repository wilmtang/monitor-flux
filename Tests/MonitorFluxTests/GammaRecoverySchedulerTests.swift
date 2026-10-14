// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import XCTest
@testable import MonitorFlux

@MainActor
final class GammaRecoverySchedulerTests: XCTestCase {
    func testChecksContinueThroughTheWholeWindowAndThenStop() {
        var now = ContinuousClock.now
        var delays: [Duration] = []
        var checks = 0
        let finished = expectation(description: "full recovery window")
        let scheduler = GammaRecoveryScheduler(sleep: { delay in
            delays.append(delay)
            now = now.advanced(by: delay)
        }, now: { now })

        scheduler.start {
            checks += 1
            if checks == 20 { finished.fulfill() }
        }
        wait(for: [finished], timeout: 2)

        XCTAssertEqual(checks, 20, "a clean first check must not stop protection against a later reset")
        XCTAssertEqual(delays, Array(repeating: .milliseconds(500), count: 20))
    }

    func testDelayedWakePastDeadlineDoesNotReapplyColor() {
        var now = ContinuousClock.now
        var sleeps = 0
        let finished = expectation(description: "delayed sleeper resumed")
        let scheduler = GammaRecoveryScheduler(sleep: { _ in
            sleeps += 1
            now = now.advanced(by: .seconds(60))
            finished.fulfill()
        }, now: { now })

        scheduler.start { XCTFail("an expired recovery must not produce a minute-late write") }
        wait(for: [finished], timeout: 2)
        XCTAssertEqual(sleeps, 1)
    }

    func testCancellationFencesEvenANonCooperativeSleeper() {
        let sleeping = expectation(description: "recovery sleeping")
        let resumed = expectation(description: "canceled sleeper resumed")
        var continuation: CheckedContinuation<Void, Never>?
        let scheduler = GammaRecoveryScheduler(sleep: { _ in
            await withCheckedContinuation {
                continuation = $0
                sleeping.fulfill()
            }
            resumed.fulfill()
        })

        scheduler.start { XCTFail("sleep, disconnect, explicit restore, or quit must cancel recovery") }
        wait(for: [sleeping], timeout: 2)
        scheduler.cancel()
        continuation?.resume()
        wait(for: [resumed], timeout: 2)
    }

    func testRestartDropsOldCheckAndUsesTheNewWindow() {
        var now = ContinuousClock.now
        var continuations: [CheckedContinuation<Void, Never>] = []
        let oldSleeping = expectation(description: "old window sleeping")
        let newSleeping = expectation(description: "new window sleeping")
        let oldResumed = expectation(description: "old sleeper resumed")
        let checked = expectation(description: "new window checked")
        var sleepCount = 0
        let scheduler = GammaRecoveryScheduler(sleep: { _ in
            sleepCount += 1
            let index = sleepCount
            await withCheckedContinuation {
                continuations.append($0)
                (index == 1 ? oldSleeping : newSleeping).fulfill()
            }
            if index == 1 { oldResumed.fulfill() }
        }, now: { now })

        scheduler.start { XCTFail("a replaced window must never check the new topology") }
        wait(for: [oldSleeping], timeout: 2)
        now = now.advanced(by: .seconds(9))
        scheduler.start {
            scheduler.cancel()
            checked.fulfill()
        }
        wait(for: [newSleeping], timeout: 2)
        continuations[0].resume()
        wait(for: [oldResumed], timeout: 2)
        now = now.advanced(by: .seconds(2))
        continuations[1].resume()
        wait(for: [checked], timeout: 2)
        XCTAssertEqual(sleepCount, 2)
    }
}
