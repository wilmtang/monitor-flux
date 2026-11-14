// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation

enum GammaTemperatureError: LocalizedError {
    case emptyTable
    case coreGraphicsFailure(Int32)

    var errorDescription: String? {
        switch self {
        case .emptyTable:
            "The gamma table was empty."
        case .coreGraphicsFailure(let code):
            "CoreGraphics gamma operation failed with code \(code)."
        }
    }
}

struct GammaTables: Equatable {
    var red: [CGGammaValue]
    var green: [CGGammaValue]
    var blue: [CGGammaValue]

    var count: Int {
        min(red.count, green.count, blue.count)
    }
}

/// Injectable LUT boundary. Tests can script reset/read/write independently without touching the
/// real screen; production remains the only place that calls CoreGraphics.
struct GammaTableIO: @unchecked Sendable {
    var resetColorSync: () -> Void
    var read: (CGDirectDisplayID) throws -> GammaTables
    var write: (GammaTables, CGDirectDisplayID) throws -> Void
    var profileIdentifier: (CGDirectDisplayID) -> String

    static let system = GammaTableIO(
        resetColorSync: { CGDisplayRestoreColorSyncSettings() },
        read: { try readSystemGammaTables(for: $0) },
        write: { try writeSystemGammaTables($0, for: $1) },
        profileIdentifier: { systemGammaProfileIdentifier(for: $0) }
    )
}

struct GammaOwnership: Hashable, Sendable {
    var physicalIdentity: String
    var profileIdentifier: String
}

final class GammaTemperatureService {
    private struct OwnershipSnapshot {
        var owner: GammaOwnership
        var baseline: GammaTables?
        var adjustment: GammaAdjustment?
        var lastSet: GammaTables?
    }

    private var baselines: [CGDirectDisplayID: GammaTables] = [:]
    private var appliedAdjustments: [CGDirectDisplayID: GammaAdjustment] = [:]
    /// The exact tables we last wrote per display, so we can read the LUT back and notice
    /// when another gamma app (Night Shift, f.lux…) has overwritten it.
    private var lastSetTables: [CGDirectDisplayID: GammaTables] = [:]
    private var ownershipByDisplayID: [CGDirectDisplayID: GammaOwnership] = [:]
    /// A mirror child has no writable route. Keep its original baseline by physical/profile
    /// owner so returning to independent mode cannot recapture and compound our old adjustment.
    private var mirroredSnapshots: [GammaOwnership: OwnershipSnapshot] = [:]
    private var currentOwnershipByDisplayID: [CGDirectDisplayID: GammaOwnership] = [:]
    private var topologySignature: [String] = []
    /// A crash-recovery reset may have happened even when baseline acquisition then failed. Keep
    /// that separate from a successful adjustment write so quit never issues a second global reset
    /// for a reset-only session.
    private var didAttemptSessionReset = false
    private var didWriteAdjustment = false
    /// Owners whose last restore write failed and whose captured baseline is still owed. Cleared
    /// by a successful restore or re-adjustment write, or when the owner is no longer ours. Kept
    /// by physical/profile owner so routing churn cannot retarget it.
    private var failedRestoreOwners: Set<GammaOwnership> = []
    private let io: GammaTableIO

    init(io: GammaTableIO = .system) {
        self.io = io
    }

    struct DebugState: Equatable {
        var baselineCount: Int
        var appliedCount: Int
        var didAttemptSessionReset: Bool
        var didWriteAdjustment: Bool
    }

    /// Failed restores that can be retried right now: the owner still holds a captured baseline
    /// at a writable route. Deliberately not `!baselines.isEmpty` — a healthy active session owns
    /// baselines too. Parked mirror children stay owed but are not retryable until unmirrored.
    var pendingRestoreOwners: Set<GammaOwnership> {
        var result: Set<GammaOwnership> = []
        for (displayID, owner) in ownershipByDisplayID
        where baselines[displayID] != nil && failedRestoreOwners.contains(owner) {
            result.insert(owner)
        }
        return result
    }

    var debugState: DebugState {
        DebugState(
            baselineCount: baselines.count,
            appliedCount: appliedAdjustments.count,
            didAttemptSessionReset: didAttemptSessionReset,
            didWriteAdjustment: didWriteAdjustment
        )
    }

    func apply(
        displays: [DisplayInfo],
        preferences: AppPreferences,
        date: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        // The plan is the single truth for what (if anything) gets written: software dimming
        // applies even when warmth's mode is Off, so don't short-circuit on the mode —
        // an all-neutral plan restores instead.
        let adjustmentsByDisplay = GammaPlan.adjustments(
            displays: displays, preferences: preferences, date: date, calendar: calendar
        )
        ensureOwnershipIsCurrent(for: displays)
        if adjustmentsByDisplay.isEmpty {
            let restoreFailures = restoreIfNeeded()
            if restoreFailures > 0 {
                return "Color restore failed on \(restoreFailures) display\(restoreFailures == 1 ? "" : "s")"
            }
            // User-facing (the plain "Warmth" status row) — no "gamma" jargon here; that
            // word stays in the ⓘ tooltip and the advanced Diagnostics pane.
            return preferences.colorMode != .off ? "No warming now" : "Off"
        }

        var applied = 0
        var skipped = 0
        var failed = 0
        let enabledDisplayIDs = Set(adjustmentsByDisplay.keys)

        // Restore only displays we previously adjusted that are no longer enabled,
        // so disabling color on one display doesn't flicker the others.
        let droppedIDs = Set(baselines.keys).subtracting(enabledDisplayIDs)
        let restoreFailures = restoreDisplays(droppedIDs)

        // Start a fresh session only at this boundary, before any target is processed, and only
        // when some target actually needs a write. Inside the loop a reset would wipe tables of
        // targets already handled (or cached) in this same pass.
        if adjustmentsByDisplay.contains(where: { displayID, adjustment in
            !(appliedAdjustments[displayID] == adjustment
                && ownershipByDisplayID[displayID] == currentOwnershipByDisplayID[displayID])
                && currentOwnershipByDisplayID[displayID] != nil
        }) {
            // An incomplete mirror inventory is not permission to reset every screen.
            ensureSessionStarted()
        }

        for displayID in adjustmentsByDisplay.keys.sorted() {
            guard let adjustment = adjustmentsByDisplay[displayID] else {
                continue
            }
            if appliedAdjustments[displayID] == adjustment,
               ownershipByDisplayID[displayID] == currentOwnershipByDisplayID[displayID] {
                skipped += 1
                continue
            }

            do {
                guard let ownership = currentOwnershipByDisplayID[displayID] else {
                    failed += 1
                    continue
                }
                let baseline = try baselineTables(for: displayID, ownership: ownership)
                let adjusted = scaledTables(from: baseline, adjustment: adjustment)
                try setTables(adjusted, for: displayID)
                failedRestoreOwners.remove(ownership)
                appliedAdjustments[displayID] = adjustment
                didWriteAdjustment = true
                applied += 1
            } catch {
                failed += 1
            }
        }

        failed += restoreFailures
        if failed == 0 {
            if applied == 0, skipped > 0 {
                return "Applied to \(skipped) display\(skipped == 1 ? "" : "s")"
            }
            // Applies happen at drag frequency (each distinct table), so .debug — not persisted.
            if applied > 0 {
                AppLog.gamma.debug("Applied gamma to \(applied) display(s)")
            }
            return "Applied to \(applied) display\(applied == 1 ? "" : "s")"
        }

        AppLog.gamma.error("Gamma apply: \(applied) applied, \(failed) failed")
        return "Applied to \(applied), failed \(failed)"
    }

    func restore() {
        AppLog.gamma.notice("Restored system color tables")
        io.resetColorSync()
        baselines.removeAll()
        appliedAdjustments.removeAll()
        lastSetTables.removeAll()
        ownershipByDisplayID.removeAll()
        mirroredSnapshots.removeAll()
        currentOwnershipByDisplayID.removeAll()
        topologySignature = []
        didAttemptSessionReset = false
        didWriteAdjustment = false
        failedRestoreOwners.removeAll()
    }

    /// Quit-path restore: reset the color tables only when this session actually wrote gamma.
    /// A session that never wrote (Warmth off, no software dimming — MonitorFlux used purely
    /// as a DDC controller) must not flicker the screen on quit or stomp another color app's
    /// tables (f.lux, Night Shift) with a ColorSync reset.
    func restoreIfWritten(displays: [DisplayInfo]) {
        // Termination may interrupt the normal topology quiet period. Restore synchronously,
        // but only after rebinding the journal to the routes that currently own these displays.
        reconcileDisplayOwnership(displays: displays)
        restoreIfWritten()
    }

    /// Terminal/explicit restore policy for parked mirror children: they have no writable route,
    /// and this restore does not issue a global reset, so their obligations are released here.
    /// Neutral `apply` instead keeps them parked until the child becomes writable again.
    func restoreIfWritten() {
        mirroredSnapshots.removeAll()
        pruneFailedRestoreOwners()
        guard didWriteAdjustment || !baselines.isEmpty else {
            return
        }
        let failures = restoreDisplays(Set(baselines.keys))
        if failures == 0 {
            didAttemptSessionReset = false
            didWriteAdjustment = false
            AppLog.gamma.notice("Restored captured color tables")
        }
    }

    /// Read back our LUTs and forget only adjustments whose tables were actually replaced.
    /// The next `apply` repairs those displays without rewriting unaffected monitors. Keep the
    /// captured baselines: recapturing a reset/foreign table could compound warmth. A failed
    /// read is not evidence of a reset and must not cause a blind write. Returns whether any
    /// change was observed; callers decide whether it is transient recovery or a conflict.
    func invalidateChangedTables(displays: [DisplayInfo]) -> Bool {
        ensureOwnershipIsCurrent(for: displays)
        var changed = false
        for displayID in lastSetTables.keys {
            guard let lastSet = lastSetTables[displayID],
                  ownershipByDisplayID[displayID] == currentOwnershipByDisplayID[displayID],
                  let current = try? io.read(displayID)
            else {
                continue
            }
            if Self.channelsDiffer(current.red, lastSet.red)
                || Self.channelsDiffer(current.green, lastSet.green)
                || Self.channelsDiffer(current.blue, lastSet.blue) {
                appliedAdjustments[displayID] = nil
                changed = true
            }
        }
        return changed
    }

    /// Whether two gamma channels differ beyond `tolerance` anywhere (pure, unit-tested).
    /// The tolerance absorbs the LUT's own quantization of a table we wrote, while a real
    /// foreign warm shifts values far more.
    static func channelsDiffer(
        _ a: [CGGammaValue],
        _ b: [CGGammaValue],
        tolerance: CGGammaValue = 0.02
    ) -> Bool {
        let count = min(a.count, b.count)
        guard count > 0 else {
            return false
        }
        for index in 0..<count where abs(a[index] - b[index]) > tolerance {
            return true
        }
        return false
    }

    /// On the first gamma write of a session, clear any color tables left behind by
    /// a previous run (a crash or force-quit skips `applicationWillTerminate`), so
    /// per-display baselines are captured from clean system tables rather than from
    /// an already-warmed table — which would compound warmth on every launch.
    ///
    /// A session ends only once every restoration obligation is met (`hasRestoreObligations`),
    /// so a new session normally starts with none. Any baseline that does exist was captured
    /// after this process's reset and stays valid; the global reset is not verified per display,
    /// so it must never discard a pending (failed or parked) restore. Only the applied cache is
    /// dropped, because the reset may have replaced those tables.
    private func ensureSessionStarted() {
        guard !didAttemptSessionReset else {
            return
        }

        didAttemptSessionReset = true
        io.resetColorSync()
        appliedAdjustments.removeAll()
    }

    /// Captured baselines still owed a restore: active or failed restores, plus mirror children
    /// parked until they become writable again.
    private var hasRestoreObligations: Bool {
        !baselines.isEmpty || !mirroredSnapshots.isEmpty
    }

    /// Reconcile routing IDs against stable physical/profile owners. Call on every settled display
    /// refresh (including explicit profile-change callbacks), not on drag ticks. Exact owners
    /// migrate without recapturing an already-adjusted LUT. Owners that leave the effective set
    /// are released without a write: their old route may be recycled or may now be a mirror
    /// child. A surviving child's baseline is parked by owner until it becomes writable again.
    func reconcileDisplayOwnership(displays: [DisplayInfo]) {
        let nextOwnership = ownershipMap(for: displays)

        let snapshots = Array(mirroredSnapshots.values) + ownershipByDisplayID.map { displayID, owner in
            OwnershipSnapshot(
                owner: owner,
                baseline: baselines[displayID],
                adjustment: appliedAdjustments[displayID],
                lastSet: lastSetTables[displayID]
            )
        }

        baselines.removeAll(keepingCapacity: true)
        appliedAdjustments.removeAll(keepingCapacity: true)
        lastSetTables.removeAll(keepingCapacity: true)
        ownershipByDisplayID.removeAll(keepingCapacity: true)
        mirroredSnapshots.removeAll(keepingCapacity: true)

        for snapshot in snapshots {
            if let migratedID = nextOwnership.first(where: { $0.value == snapshot.owner })?.key {
                retain(snapshot, at: migratedID)
                continue
            }
            if let child = displays.first(where: {
                !$0.isVirtual && $0.mirrorMaster != nil && $0.key == snapshot.owner.physicalIdentity
            }), io.profileIdentifier(child.id) == snapshot.owner.profileIdentifier {
                var parked = snapshot
                parked.adjustment = nil
                parked.lastSet = nil
                mirroredSnapshots[snapshot.owner] = parked
            }
        }

        currentOwnershipByDisplayID = nextOwnership
        topologySignature = signature(for: displays)
        pruneFailedRestoreOwners()
    }

    /// A failed restore stays owed only while its owner still holds a baseline (at a route or
    /// parked). An owner that left, or whose profile changed, is no longer ours to restore.
    private func pruneFailedRestoreOwners() {
        guard !failedRestoreOwners.isEmpty else { return }
        var owed = Set(mirroredSnapshots.keys)
        for (displayID, owner) in ownershipByDisplayID where baselines[displayID] != nil {
            owed.insert(owner)
        }
        failedRestoreOwners.formIntersection(owed)
    }

    private func retain(_ snapshot: OwnershipSnapshot, at displayID: CGDirectDisplayID) {
        ownershipByDisplayID[displayID] = snapshot.owner
        if let baseline = snapshot.baseline {
            baselines[displayID] = baseline
        }
        if let adjustment = snapshot.adjustment {
            appliedAdjustments[displayID] = adjustment
        }
        if let lastSet = snapshot.lastSet {
            lastSetTables[displayID] = lastSet
        }
    }

    private func ensureOwnershipIsCurrent(for displays: [DisplayInfo]) {
        let nextSignature = signature(for: displays)
        if currentOwnershipByDisplayID.isEmpty || topologySignature != nextSignature {
            reconcileDisplayOwnership(displays: displays)
        }
    }

    private func signature(for displays: [DisplayInfo]) -> [String] {
        displays
            .filter { !$0.isVirtual }
            .map { "\($0.persistentID)|\($0.id)|\($0.effectiveID)" }
            .sorted()
    }

    private func ownershipMap(for displays: [DisplayInfo]) -> [CGDirectDisplayID: GammaOwnership] {
        let eligible = displays.filter { !$0.isVirtual }
        let grouped = Dictionary(grouping: eligible, by: \.effectiveID)
        var result: [CGDirectDisplayID: GammaOwnership] = [:]
        for (effectiveID, members) in grouped {
            guard let representative = members.first(where: {
                $0.id == effectiveID && $0.mirrorMaster == nil
            })
            else {
                continue
            }
            result[effectiveID] = GammaOwnership(
                physicalIdentity: representative.persistentID,
                profileIdentifier: io.profileIdentifier(effectiveID)
            )
        }
        return result
    }

    /// Put each of `ids` back on its captured baseline and forget it. Callers pass a subset of
    /// `appliedAdjustments.keys`, and a display only lands there after `baselineTables(for:)`
    /// succeeded — so a baseline is always present. (An earlier `CGDisplayRestoreColorSyncSettings`
    /// fallback for the baseline-less case was unreachable, and would have reset *every* display's
    /// tables to drop one.)
    @discardableResult
    private func restoreDisplays(_ ids: Set<CGDirectDisplayID>) -> Int {
        var failures = 0
        for id in ids {
            guard let baseline = baselines[id] else {
                continue
            }
            let owner = ownershipByDisplayID[id]
            do {
                try io.write(baseline, id)
                if let owner { failedRestoreOwners.remove(owner) }
                baselines[id] = nil
                appliedAdjustments[id] = nil
                lastSetTables[id] = nil
                ownershipByDisplayID[id] = nil
            } catch {
                // A failed restore remains owned and retryable. Forgetting this baseline can leave
                // the display modified forever while the UI claims color is off.
                failures += 1
                if let owner { failedRestoreOwners.insert(owner) }
                AppLog.gamma.error("Gamma restore failed on display \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        if baselines.isEmpty {
            didWriteAdjustment = false
        }
        return failures
    }

    private func restoreIfNeeded() -> Int {
        var failures = 0
        if !baselines.isEmpty || !appliedAdjustments.isEmpty {
            failures = restoreDisplays(Set(baselines.keys))
        }
        // The session ends once nothing is owed — including when the last obligation was released
        // by an ownership rebind (a parked child disconnected or changed profile) rather than by a
        // restore here. A parked child that is still owed keeps the session open, so the next
        // write's session reset does not run as if nothing were owed.
        if failures == 0, !hasRestoreObligations {
            didAttemptSessionReset = false
        }
        return failures
    }

    private func baselineTables(
        for displayID: CGDirectDisplayID,
        ownership: GammaOwnership
    ) throws -> GammaTables {
        if ownershipByDisplayID[displayID] == ownership,
           let existing = baselines[displayID] {
            return existing
        }

        let baseline = try io.read(displayID)
        baselines[displayID] = baseline
        ownershipByDisplayID[displayID] = ownership
        return baseline
    }

    private func setTables(_ tables: GammaTables, for displayID: CGDirectDisplayID) throws {
        let count = tables.count
        guard count > 0 else {
            throw GammaTemperatureError.emptyTable
        }

        try io.write(tables, displayID)
        lastSetTables[displayID] = tables
    }

    private func scaledTables(from baseline: GammaTables, adjustment: GammaAdjustment) -> GammaTables {
        let multipliers = GammaCompositor.multipliers(for: adjustment)
        return GammaTables(
            red: baseline.red.map { value in
                CGGammaValue(GammaCompositor.adjustedValue(
                    Double(value),
                    channelMultiplier: multipliers.red,
                    brightnessPercent: adjustment.brightnessPercent
                ))
            },
            green: baseline.green.map { value in
                CGGammaValue(GammaCompositor.adjustedValue(
                    Double(value),
                    channelMultiplier: multipliers.green,
                    brightnessPercent: adjustment.brightnessPercent
                ))
            },
            blue: baseline.blue.map { value in
                CGGammaValue(GammaCompositor.adjustedValue(
                    Double(value),
                    channelMultiplier: multipliers.blue,
                    brightnessPercent: adjustment.brightnessPercent
                ))
            }
        )
    }

}

private func systemGammaProfileIdentifier(for displayID: CGDirectDisplayID) -> String {
    let colorSpace = CGDisplayCopyColorSpace(displayID)
    if let data = colorSpace.copyICCData() as Data? {
        // Stable, deterministic FNV-1a fingerprint. This is identity only; cryptographic strength
        // is irrelevant, while avoiding the randomized process seed of Swift's `Hasher` matters.
        var fingerprint: UInt64 = 14_695_981_039_346_656_037
        for byte in data {
            fingerprint ^= UInt64(byte)
            fingerprint &*= 1_099_511_628_211
        }
        return String(fingerprint, radix: 16)
    }
    return colorSpace.name.map { String(describing: $0) } ?? "unnamed"
}

private func readSystemGammaTables(for displayID: CGDirectDisplayID) throws -> GammaTables {
    let tableSize = 256
    var red = Array(repeating: CGGammaValue(0), count: tableSize)
    var green = Array(repeating: CGGammaValue(0), count: tableSize)
    var blue = Array(repeating: CGGammaValue(0), count: tableSize)
    var sampleCount: UInt32 = 0

    let error = red.withUnsafeMutableBufferPointer { redPointer in
        green.withUnsafeMutableBufferPointer { greenPointer in
            blue.withUnsafeMutableBufferPointer { bluePointer in
                CGGetDisplayTransferByTable(
                    displayID,
                    UInt32(tableSize),
                    redPointer.baseAddress,
                    greenPointer.baseAddress,
                    bluePointer.baseAddress,
                    &sampleCount
                )
            }
        }
    }
    guard error == .success else {
        throw GammaTemperatureError.coreGraphicsFailure(error.rawValue)
    }
    guard sampleCount > 0 else {
        throw GammaTemperatureError.emptyTable
    }
    let count = min(Int(sampleCount), tableSize)
    return GammaTables(
        red: Array(red.prefix(count)),
        green: Array(green.prefix(count)),
        blue: Array(blue.prefix(count))
    )
}

private func writeSystemGammaTables(_ tables: GammaTables, for displayID: CGDirectDisplayID) throws {
    let count = tables.count
    guard count > 0 else {
        throw GammaTemperatureError.emptyTable
    }
    let error = tables.red.withUnsafeBufferPointer { redPointer in
        tables.green.withUnsafeBufferPointer { greenPointer in
            tables.blue.withUnsafeBufferPointer { bluePointer in
                CGSetDisplayTransferByTable(
                    displayID,
                    UInt32(count),
                    redPointer.baseAddress,
                    greenPointer.baseAddress,
                    bluePointer.baseAddress
                )
            }
        }
    }
    guard error == .success else {
        throw GammaTemperatureError.coreGraphicsFailure(error.rawValue)
    }
}
