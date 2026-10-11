// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation

struct HardwarePreviewKey: Hashable, Sendable {
    var generation: Int
    var routingID: CGDirectDisplayID
    var persistentKey: String
    var control: ScheduledHardware.Control
}

struct HardwarePreviewJournal: Equatable, Sendable {
    struct Brightness: Equatable, Sendable {
        var hardware: Int?
        var gamma: Int?
    }

    struct Entry: Equatable, Sendable {
        var liveTarget: Int
        var previewTarget: Int
        var brightness: Brightness? = nil
    }

    private(set) var entries: [HardwarePreviewKey: Entry] = [:]
    private var scheduledLiveTargets: [HardwarePreviewKey: Int] = [:]
    var isActive: Bool { !entries.isEmpty }

    mutating func begin(
        liveTargets: [HardwarePreviewKey: Int],
        scheduledTargets: [HardwarePreviewKey: Int] = [:],
        brightness: [HardwarePreviewKey: Brightness] = [:]
    ) {
        guard entries.isEmpty else { return }
        entries = liveTargets.mapValues { Entry(liveTarget: $0, previewTarget: $0) }
        for (key, components) in brightness where entries[key] != nil {
            entries[key]?.brightness = components
        }
        scheduledLiveTargets = scheduledTargets.isEmpty ? liveTargets : scheduledTargets
    }

    mutating func updatePreviewTargets(_ targets: [HardwarePreviewKey: Int]) {
        for (key, target) in targets where entries[key] != nil {
            entries[key]?.previewTarget = target
        }
    }

    /// Rebase only controls already owned by this session. Enabling a sibling schedule ends the
    /// session first, so a preview can never acquire a control without a captured live target.
    mutating func rebaseLiveTargets(
        _ targets: [HardwarePreviewKey: Int],
        brightness: [HardwarePreviewKey: Brightness] = [:]
    ) {
        for (key, target) in targets where entries[key] != nil {
            // Editing an inactive phase does not cancel a held manual override. Only a real
            // change to the calculated live output replaces the captured command/components.
            guard scheduledLiveTargets[key] != target else { continue }
            scheduledLiveTargets[key] = target
            entries[key]?.liveTarget = target
            entries[key]?.brightness = brightness[key]
        }
    }

    func liveTarget(for key: HardwarePreviewKey) -> Int? {
        entries[key]?.liveTarget
    }

    mutating func end() -> [HardwarePreviewKey: Entry] {
        defer {
            entries.removeAll()
            scheduledLiveTargets.removeAll()
        }
        return entries
    }
}
