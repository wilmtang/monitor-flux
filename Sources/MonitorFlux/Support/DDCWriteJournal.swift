// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation

struct DDCWriteFailure: Equatable, Sendable {
    var message: String
    var desiredValue: Int
}

/// Runtime journal separating a persisted/requested slider value from the last command the DDC
/// backend accepted. DDC has no safe readback here, so accepted deliberately does not claim that
/// the panel physically reached the value.
struct DDCWriteJournal: Equatable, Sendable {
    enum Completion: Equatable, Sendable {
        case accepted
        case failed(String)
    }

    struct Change: Equatable, Sendable {
        var failuresChanged: Bool
        var beganFailureEpisode: Bool
    }

    private(set) var acceptedValues: [DDCWriteKey: Int] = [:]
    private(set) var failures: [DDCWriteKey: DDCWriteFailure] = [:]

    mutating func complete(key: DDCWriteKey, desiredValue: Int, completion: Completion) -> Change {
        let previousFailures = failures
        let beganFailureEpisode: Bool
        switch completion {
        case .accepted:
            acceptedValues[key] = desiredValue
            failures[key] = nil
            beganFailureEpisode = false
        case .failed(let message):
            beganFailureEpisode = failures[key] == nil
            failures[key] = DDCWriteFailure(message: message, desiredValue: desiredValue)
        }
        return Change(
            failuresChanged: failures != previousFailures,
            beganFailureEpisode: beganFailureEpisode
        )
    }

    mutating func clearForTopologyChange() -> Bool {
        let changed = !failures.isEmpty
        failures.removeAll()
        acceptedValues.removeAll()
        return changed
    }
}
