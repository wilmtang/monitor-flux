// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import Foundation
import XCTest
@testable import MonitorFlux

final class GammaTemperatureServiceTests: XCTestCase {
    private let display = DisplayInfo(
        id: 7,
        name: "Test Display",
        persistentID: "test-display",
        frameDescription: "1920 × 1080",
        isBuiltIn: false
    )

    func testLiveFadeWritesSmallChangesFromOneBaselineAndSkipsRepeatedTargets() throws {
        let fake = FakeGammaIO()
        let baseline = nonlinearTables()
        fake.tablesByID[display.id] = baseline
        let service = GammaTemperatureService(io: fake.io)
        var preferences = warmedPreferences()
        preferences.colorMode = .clock
        preferences.scheduleSource = .manualTimes
        preferences.sunsetTemperature = 4500
        preferences.nightTemperature = 3100
        preferences.warmStartMinutes = 60
        preferences.transitionMinutes = 45
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = calendar.date(from: DateComponents(year: 2026, month: 6, day: 22, hour: 1))!

        for seconds in [0.0, 0.1, 2, 2.1, 4, 4.1] {
            _ = service.apply(displays: [display], preferences: preferences,
                              date: start.addingTimeInterval(seconds), calendar: calendar)
        }
        XCTAssertEqual(fake.writeAttempts.count, 3, "only changed single-Kelvin targets should write")
        XCTAssertEqual(fake.resetCount, 1, "a fade must never reset ColorSync between small updates")
        XCTAssertEqual(fake.readCount, 1, "each update must use the original calibration")
        let first = try XCTUnwrap(fake.writeAttempts.first?.tables.blue.last)
        let last = try XCTUnwrap(fake.writeAttempts.last?.tables.blue.last)
        XCTAssertGreaterThan(first, last)
        XCTAssertLessThan(first - last, 0.001, "the resulting LUT change should be small")

        // Once the fade has settled, polling the minute maintenance path writes nothing.
        _ = service.apply(displays: [display], preferences: preferences,
                          date: start.addingTimeInterval(45 * 60), calendar: calendar)
        let settledWrites = fake.writeAttempts.count
        _ = service.apply(displays: [display], preferences: preferences,
                          date: start.addingTimeInterval(46 * 60), calendar: calendar)
        XCTAssertEqual(fake.writeAttempts.count, settledWrites)
        service.restoreIfWritten()
        XCTAssertEqual(fake.tablesByID[display.id], baseline)
    }

    func testReadFailureNeverWritesSyntheticBaselineOrResetsAgainOnQuit() {
        let fake = FakeGammaIO()
        fake.readResults = [.failure(FakeError.read)]
        let service = GammaTemperatureService(io: fake.io)

        let message = service.apply(displays: [display], preferences: warmedPreferences())
        XCTAssertEqual(fake.resetCount, 1)
        XCTAssertTrue(fake.writeAttempts.isEmpty)
        XCTAssertEqual(service.debugState.baselineCount, 0)
        XCTAssertEqual(service.debugState.appliedCount, 0)
        XCTAssertTrue(message.contains("failed 1"))

        service.restoreIfWritten()
        XCTAssertEqual(fake.resetCount, 1, "reset-only session must not reset ColorSync again on quit")
        XCTAssertTrue(fake.writeAttempts.isEmpty)
    }

    func testLaterReadSuccessUsesActualNonlinearBaselineWithoutSecondReset() throws {
        let fake = FakeGammaIO()
        let baseline = nonlinearTables()
        fake.readResults = [.failure(FakeError.read), .success(baseline)]
        let service = GammaTemperatureService(io: fake.io)
        let preferences = warmedPreferences()

        _ = service.apply(displays: [display], preferences: preferences)
        _ = service.apply(displays: [display], preferences: preferences)

        XCTAssertEqual(fake.resetCount, 1)
        let adjusted = try XCTUnwrap(fake.writeAttempts.last?.tables)
        XCTAssertNotEqual(adjusted, baseline)
        XCTAssertEqual(adjusted.red[1], baseline.red[1], accuracy: 0.0001)
        XCTAssertLessThan(adjusted.blue[1], baseline.blue[1], "warmth must derive from the captured nonlinear table")
    }

    func testFailedAdjustmentWriteRetainsBaselineAndRetries() {
        let fake = FakeGammaIO()
        fake.readResults = [.success(nonlinearTables())]
        fake.failNextWrites = 1
        let service = GammaTemperatureService(io: fake.io)
        let preferences = warmedPreferences()

        _ = service.apply(displays: [display], preferences: preferences)
        XCTAssertEqual(service.debugState.baselineCount, 1)
        XCTAssertEqual(service.debugState.appliedCount, 0)
        XCTAssertFalse(service.debugState.didWriteAdjustment)

        _ = service.apply(displays: [display], preferences: preferences)
        XCTAssertEqual(fake.readCount, 1, "retry must keep the original captured baseline")
        XCTAssertEqual(service.debugState.appliedCount, 1)
        XCTAssertTrue(service.debugState.didWriteAdjustment)
    }

    func testFailedRestoreRemainsPendingUntilSuccessfulRetry() throws {
        let fake = FakeGammaIO()
        let baseline = nonlinearTables()
        fake.readResults = [.success(baseline)]
        let service = GammaTemperatureService(io: fake.io)
        _ = service.apply(displays: [display], preferences: warmedPreferences())

        fake.failNextWrites = 1
        let failed = service.apply(displays: [display], preferences: .defaultsWithWarmthOff)
        XCTAssertTrue(failed.contains("restore failed"))
        XCTAssertEqual(service.debugState.baselineCount, 1)
        XCTAssertEqual(service.debugState.appliedCount, 1)

        let restored = service.apply(displays: [display], preferences: .defaultsWithWarmthOff)
        XCTAssertEqual(restored, "Off")
        XCTAssertEqual(service.debugState.baselineCount, 0)
        XCTAssertEqual(service.debugState.appliedCount, 0)
        XCTAssertEqual(try XCTUnwrap(fake.writeAttempts.last?.tables), baseline)
    }

    func testQuitRestoresCapturedBaselineAfterAmbiguousFailedWrite() throws {
        let fake = FakeGammaIO()
        let baseline = nonlinearTables()
        fake.readResults = [.success(baseline)]
        fake.failNextWrites = 1
        let service = GammaTemperatureService(io: fake.io)
        _ = service.apply(displays: [display], preferences: warmedPreferences())

        service.restoreIfWritten()

        XCTAssertEqual(try XCTUnwrap(fake.writeAttempts.last?.tables), baseline)
        XCTAssertEqual(service.debugState.baselineCount, 0)
        XCTAssertEqual(fake.resetCount, 1, "quit restoration is per-display, not another global reset")
    }

    func testReusedRoutingIDDiscardsDepartedOwnerAndReadsReplacementBeforeWriting() throws {
        let replacement = DisplayInfo(
            id: display.id,
            name: "Replacement",
            persistentID: "replacement-display",
            frameDescription: display.frameDescription,
            isBuiltIn: false
        )
        let originalBaseline = nonlinearTables()
        let replacementBaseline = alternateTables()
        let fake = FakeGammaIO()
        fake.readResults = [.success(originalBaseline), .success(replacementBaseline)]
        let service = GammaTemperatureService(io: fake.io)

        _ = service.apply(displays: [display], preferences: warmedPreferences())
        fake.writeAttempts.removeAll()
        service.reconcileDisplayOwnership(displays: [replacement])

        XCTAssertTrue(fake.writeAttempts.isEmpty, "an absent owner's baseline must not be written to its recycled route")
        _ = service.apply(
            displays: [replacement],
            preferences: warmedPreferences(for: [replacement])
        )

        XCTAssertEqual(fake.readAttempts, [display.id, replacement.id])
        let replacementWrite = try XCTUnwrap(fake.writeAttempts.last)
        XCTAssertEqual(replacementWrite.displayID, replacement.id)
        XCTAssertNotEqual(replacementWrite.tables, originalBaseline)
        XCTAssertNotEqual(replacementWrite.tables, replacementBaseline)
    }

    func testOrdinaryRefreshRetainsOriginalBaselineForSameOwnerAndProfile() {
        let fake = FakeGammaIO()
        fake.readResults = [.success(nonlinearTables())]
        let service = GammaTemperatureService(io: fake.io)
        let preferences = warmedPreferences()

        _ = service.apply(displays: [display], preferences: preferences)
        service.reconcileDisplayOwnership(displays: [display])
        _ = service.apply(displays: [display], preferences: preferences)

        XCTAssertEqual(fake.readCount, 1, "a generation-only refresh must not recapture the adjusted LUT")
        XCTAssertEqual(fake.writeAttempts.count, 1, "the migrated applied adjustment remains authoritative")
    }

    func testLateResetRepairsOnlyChangedMonitorFromOriginalBaseline() throws {
        let other = DisplayInfo(id: 8, name: "Other", persistentID: "other",
                                frameDescription: "test", isBuiltIn: false)
        let baseline = nonlinearTables()
        let fake = FakeGammaIO()
        fake.tablesByID = [display.id: baseline, other.id: alternateTables()]
        let service = GammaTemperatureService(io: fake.io)
        let displays = [display, other]
        let preferences = warmedPreferences(for: displays)
        _ = service.apply(displays: displays, preferences: preferences)
        let originalWrite = try XCTUnwrap(fake.writeAttempts.first)
        fake.writeAttempts.removeAll()

        XCTAssertFalse(service.invalidateChangedTables(displays: displays))
        _ = service.apply(displays: displays, preferences: preferences)
        XCTAssertTrue(fake.writeAttempts.isEmpty, "clean read-back must not flicker either monitor")

        // WindowServer resets one monitor after the first successful, verified adjustment.
        fake.tablesByID[display.id] = baseline
        XCTAssertTrue(service.invalidateChangedTables(displays: displays))
        _ = service.apply(displays: displays, preferences: preferences)

        XCTAssertEqual(fake.writeAttempts.map(\.displayID), [display.id])
        XCTAssertEqual(fake.writeAttempts.first?.tables, originalWrite.tables,
                       "recovery must neither compound warmth nor recapture the reset table")
        XCTAssertEqual(fake.resetCount, 1, "recovery must not globally reset the other screens")
        fake.writeAttempts.removeAll()
        XCTAssertFalse(service.invalidateChangedTables(displays: displays))
        _ = service.apply(displays: displays, preferences: preferences)
        XCTAssertTrue(fake.writeAttempts.isEmpty)

        service.restoreIfWritten()
        XCTAssertEqual(fake.tablesByID[display.id], baseline, "the original calibration survives recovery")
    }

    func testOneRecoveryPassRepairsEveryDirtyDisplay() {
        let other = DisplayInfo(id: 8, name: "Other", persistentID: "other",
                                frameDescription: "test", isBuiltIn: false)
        let fake = FakeGammaIO()
        fake.tablesByID = [display.id: nonlinearTables(), other.id: alternateTables()]
        let service = GammaTemperatureService(io: fake.io)
        let displays = [display, other]
        let preferences = warmedPreferences(for: displays)
        _ = service.apply(displays: displays, preferences: preferences)
        fake.writeAttempts.removeAll()
        fake.tablesByID = [display.id: nonlinearTables(), other.id: alternateTables()]

        XCTAssertTrue(service.invalidateChangedTables(displays: displays))
        _ = service.apply(displays: displays, preferences: preferences)

        XCTAssertEqual(fake.writeAttempts.map(\.displayID), [display.id, other.id])
    }

    func testReadBackFailureDoesNotBlindlyRewriteAnAppliedDisplay() {
        let fake = FakeGammaIO()
        fake.tablesByID[display.id] = nonlinearTables()
        let service = GammaTemperatureService(io: fake.io)
        let preferences = warmedPreferences()
        _ = service.apply(displays: [display], preferences: preferences)
        fake.writeAttempts.removeAll()
        fake.readResults = [.failure(FakeError.read)]

        XCTAssertFalse(service.invalidateChangedTables(displays: [display]))
        _ = service.apply(displays: [display], preferences: preferences)
        XCTAssertTrue(fake.writeAttempts.isEmpty)

        fake.tablesByID[display.id] = nonlinearTables()
        XCTAssertTrue(service.invalidateChangedTables(displays: [display]))
        _ = service.apply(displays: [display], preferences: preferences)
        XCTAssertEqual(fake.writeAttempts.count, 1, "a subsequent successful read still detects the reset")
    }

    func testProfileChangeDiscardsOldBaselineAndReadsNewProfileBeforeAdjustment() throws {
        let oldBaseline = nonlinearTables()
        let newBaseline = alternateTables()
        let fake = FakeGammaIO()
        fake.profileIdentifiers[display.id] = "profile-P"
        fake.readResults = [.success(oldBaseline), .success(newBaseline)]
        let service = GammaTemperatureService(io: fake.io)
        let preferences = warmedPreferences()

        _ = service.apply(displays: [display], preferences: preferences)
        fake.writeAttempts.removeAll()
        fake.profileIdentifiers[display.id] = "profile-Q"
        service.reconcileDisplayOwnership(displays: [display])

        XCTAssertTrue(fake.writeAttempts.isEmpty, "a baseline captured under profile P is invalid under Q")
        _ = service.apply(displays: [display], preferences: preferences)
        let write = try XCTUnwrap(fake.writeAttempts.last)
        XCTAssertNotEqual(write.tables, oldBaseline)
        XCTAssertNotEqual(write.tables, newBaseline)
        XCTAssertEqual(fake.readCount, 2)
    }

    func testMirroredToUnmirroredRetainsMasterAndCapturesNewTarget() {
        let master = display
        let child = DisplayInfo(
            id: 8,
            name: "Mirror Child",
            persistentID: "mirror-child",
            frameDescription: display.frameDescription,
            isBuiltIn: false,
            mirrorMaster: master.id
        )
        let unmirroredChild = DisplayInfo(
            id: child.id,
            name: child.name,
            persistentID: child.persistentID,
            frameDescription: child.frameDescription,
            isBuiltIn: false
        )
        let fake = FakeGammaIO()
        fake.readResults = [.success(nonlinearTables()), .success(alternateTables())]
        let service = GammaTemperatureService(io: fake.io)
        let preferences = warmedPreferences(for: [master, child])

        _ = service.apply(displays: [master, child], preferences: preferences)
        service.reconcileDisplayOwnership(displays: [master, unmirroredChild])
        _ = service.apply(displays: [master, unmirroredChild], preferences: preferences)

        XCTAssertEqual(fake.readAttempts, [master.id, child.id])
        XCTAssertEqual(fake.writeAttempts.map(\.displayID), [master.id, child.id])
    }

    func testMirrorMasterChangeNeverWritesTheNewMirrorChild() {
        let masterA = display
        let childB = DisplayInfo(
            id: 8,
            name: "Display B",
            persistentID: "display-b",
            frameDescription: display.frameDescription,
            isBuiltIn: false,
            mirrorMaster: masterA.id
        )
        let childA = DisplayInfo(
            id: masterA.id,
            name: masterA.name,
            persistentID: masterA.persistentID,
            frameDescription: masterA.frameDescription,
            isBuiltIn: false,
            mirrorMaster: childB.id
        )
        let masterB = DisplayInfo(
            id: childB.id,
            name: childB.name,
            persistentID: childB.persistentID,
            frameDescription: childB.frameDescription,
            isBuiltIn: false
        )
        let baselineA = nonlinearTables()
        let baselineB = alternateTables()
        let fake = FakeGammaIO()
        fake.readResults = [.success(baselineA), .success(baselineB)]
        let service = GammaTemperatureService(io: fake.io)
        let preferences = warmedPreferences(for: [masterA, childB])

        _ = service.apply(displays: [masterA, childB], preferences: preferences)
        fake.writeAttempts.removeAll()
        service.reconcileDisplayOwnership(displays: [childA, masterB])

        XCTAssertTrue(fake.writeAttempts.isEmpty, "the departing master is now a mirror child")
        _ = service.apply(displays: [childA, masterB], preferences: preferences)
        XCTAssertEqual(fake.readAttempts, [masterA.id, masterB.id])
        XCTAssertEqual(fake.writeAttempts.last?.displayID, masterB.id)
    }

    func testMovedOwnerBecomingMirrorChildDoesNotRestoreIntoRecycledRoute() {
        let fake = FakeGammaIO()
        fake.readResults = [.success(nonlinearTables())]
        let service = GammaTemperatureService(io: fake.io)
        _ = service.apply(displays: [display], preferences: warmedPreferences())
        fake.writeAttempts.removeAll()
        let replacement = DisplayInfo(id: display.id, name: "Replacement", persistentID: "replacement",
                                      frameDescription: "test", isBuiltIn: false)
        let master = DisplayInfo(id: 8, name: "Master", persistentID: "master",
                                 frameDescription: "test", isBuiltIn: false)
        let movedChild = DisplayInfo(id: 9, name: display.name, persistentID: display.key,
                                     frameDescription: "test", isBuiltIn: false, mirrorMaster: master.id)

        service.reconcileDisplayOwnership(displays: [replacement, master, movedChild])
        service.restoreIfWritten()

        XCTAssertTrue(fake.writeAttempts.isEmpty, "the old baseline belongs to neither effective route")
        XCTAssertEqual(service.debugState.baselineCount, 0)
    }

    func testTerminationRestoreUsesCurrentOwnerRouteWithoutWaitingForSettledRefresh() {
        let fake = FakeGammaIO()
        let baseline = nonlinearTables()
        fake.readResults = [.success(baseline)]
        let service = GammaTemperatureService(io: fake.io)
        _ = service.apply(displays: [display], preferences: warmedPreferences())
        fake.writeAttempts.removeAll()
        let moved = DisplayInfo(id: 9, name: display.name, persistentID: display.key,
                                frameDescription: "test", isBuiltIn: false)
        let replacement = DisplayInfo(id: display.id, name: "Replacement", persistentID: "replacement",
                                      frameDescription: "test", isBuiltIn: false)

        service.restoreIfWritten(displays: [replacement, moved])

        XCTAssertEqual(fake.writeAttempts.map(\.displayID), [moved.id])
        XCTAssertEqual(fake.writeAttempts.first?.tables, baseline)
        XCTAssertEqual(fake.resetCount, 1, "quit must not perform another global reset")
        XCTAssertEqual(service.debugState.baselineCount, 0)
    }

    func testTerminationAfterProfileChangeDoesNotWriteTheOldProfileBaseline() {
        let fake = FakeGammaIO()
        fake.readResults = [.success(nonlinearTables())]
        let service = GammaTemperatureService(io: fake.io)
        _ = service.apply(displays: [display], preferences: warmedPreferences())
        fake.writeAttempts.removeAll()
        fake.profileIdentifiers[display.id] = "new-profile"

        service.restoreIfWritten(displays: [display])

        XCTAssertTrue(fake.writeAttempts.isEmpty)
    }

    func testMissingMirrorMasterDoesNotBorrowChildIdentityForGammaOwnership() {
        let fake = FakeGammaIO()
        let service = GammaTemperatureService(io: fake.io)
        let child = DisplayInfo(id: 8, name: "Child", persistentID: "child",
                                frameDescription: "test", isBuiltIn: false, mirrorMaster: 7)

        _ = service.apply(displays: [child], preferences: warmedPreferences(for: [child]))

        XCTAssertEqual(fake.resetCount, 0, "an unknown effective owner must not reset all displays")
        XCTAssertTrue(fake.readAttempts.isEmpty)
        XCTAssertTrue(fake.writeAttempts.isEmpty)
    }

    func testUnmirroringMovedChildUsesOriginalBaselineWithoutRecapturingAdjustedTable() {
        let fake = FakeGammaIO()
        fake.readResults = [.success(nonlinearTables()), .success(alternateTables())]
        let service = GammaTemperatureService(io: fake.io)
        _ = service.apply(displays: [display], preferences: warmedPreferences())
        let originalAdjusted = fake.writeAttempts.first?.tables
        let replacement = DisplayInfo(id: display.id, name: "Replacement", persistentID: "replacement",
                                      frameDescription: "test", isBuiltIn: false)
        let child = DisplayInfo(id: 9, name: display.name, persistentID: display.key,
                                frameDescription: "test", isBuiltIn: false, mirrorMaster: replacement.id)
        let independent = DisplayInfo(id: child.id, name: child.name, persistentID: child.key,
                                      frameDescription: "test", isBuiltIn: false)
        _ = service.apply(displays: [replacement, child], preferences: warmedPreferences(for: [replacement, child]))

        _ = service.apply(displays: [replacement, independent],
                          preferences: warmedPreferences(for: [replacement, independent]))

        XCTAssertEqual(fake.readAttempts, [display.id, replacement.id])
        XCTAssertEqual(fake.writeAttempts.last?.displayID, independent.id)
        XCTAssertEqual(fake.writeAttempts.last?.tables, originalAdjusted)
    }

    func testPendingRestoreIsDiscardedWhenOwnerLeavesBeforeRouteIsReused() {
        let replacement = DisplayInfo(
            id: display.id,
            name: "Replacement",
            persistentID: "replacement-display",
            frameDescription: display.frameDescription,
            isBuiltIn: false
        )
        let fake = FakeGammaIO()
        fake.readResults = [.success(nonlinearTables())]
        let service = GammaTemperatureService(io: fake.io)
        _ = service.apply(displays: [display], preferences: warmedPreferences())
        fake.failNextWrites = 1
        _ = service.apply(displays: [display], preferences: .defaultsWithWarmthOff)
        fake.writeAttempts.removeAll()

        service.reconcileDisplayOwnership(displays: [replacement])

        XCTAssertTrue(fake.writeAttempts.isEmpty)
        XCTAssertEqual(service.debugState.baselineCount, 0)
    }

    // MARK: F-03 — a new session must not discard a failed or parked mirror restore

    private struct MirrorPair {
        var a: DisplayInfo, b: DisplayInfo, child: DisplayInfo
        init(aID: CGDirectDisplayID, bID: CGDirectDisplayID) {
            a = DisplayInfo(id: aID, name: "A", persistentID: "a", frameDescription: "test", isBuiltIn: false)
            b = DisplayInfo(id: bID, name: "B", persistentID: "b", frameDescription: "test", isBuiltIn: false)
            child = DisplayInfo(id: bID, name: "B", persistentID: "b", frameDescription: "test",
                                isBuiltIn: false, mirrorMaster: aID)
        }
    }

    private func mirroredPairFake(_ pair: MirrorPair) -> FakeGammaIO {
        let fake = FakeGammaIO()
        fake.tablesByID[pair.a.id] = nonlinearTables()
        fake.tablesByID[pair.b.id] = alternateTables()
        return fake
    }

    func testNewSessionKeepsFailedParkedRestoreUntilItSucceeds() throws {
        for (aID, bID) in [(CGDirectDisplayID(8), CGDirectDisplayID(7)), (7, 8)] {
            let pair = MirrorPair(aID: aID, bID: bID)
            let fake = mirroredPairFake(pair)
            let service = GammaTemperatureService(io: fake.io)
            let warm = warmedPreferences(for: [pair.a, pair.b])
            _ = service.apply(displays: [pair.a, pair.b], preferences: warm)
            _ = service.apply(displays: [pair.a, pair.child], preferences: warm)
            _ = service.apply(displays: [pair.a, pair.child], preferences: .defaultsWithWarmthOff)
            XCTAssertTrue(service.debugState.didAttemptSessionReset, "a parked child still owes a restore")

            fake.failingIDs = [pair.b.id]
            let failed = service.apply(displays: [pair.a, pair.b], preferences: .defaultsWithWarmthOff)
            XCTAssertTrue(failed.contains("restore failed"))

            var masterOnly = warm
            masterOnly.displayPreferences[pair.b.key]?.colorEnabled = false
            _ = service.apply(displays: [pair.a, pair.b], preferences: masterOnly)
            XCTAssertEqual(fake.resetCount, 1, "warming A must not start a new session over B's obligation")
            XCTAssertEqual(service.debugState.baselineCount, 2, "B's failed restore is retained")

            fake.failingIDs = []
            fake.writeAttempts.removeAll()
            XCTAssertEqual(service.apply(displays: [pair.a, pair.b], preferences: .defaultsWithWarmthOff), "Off")
            XCTAssertEqual(Set(fake.writeAttempts.map(\.displayID)), [pair.a.id, pair.b.id])
            XCTAssertEqual(fake.tablesByID[pair.b.id], alternateTables(), "B returns to its original baseline")
            XCTAssertEqual(fake.tablesByID[pair.a.id], nonlinearTables())
            XCTAssertEqual(service.debugState.baselineCount, 0)
            XCTAssertFalse(service.debugState.didAttemptSessionReset, "all obligations met: session ends")

            fake.writeAttempts.removeAll()
            _ = service.apply(displays: [pair.a, pair.b], preferences: .defaultsWithWarmthOff)
            XCTAssertTrue(fake.writeAttempts.isEmpty, "no repeated identical restore writes")
            XCTAssertEqual(fake.resetCount, 1)
        }
    }

    func testOffThenOnBeforeUnmirrorKeepsParkedBaselineWithoutSecondReset() throws {
        for (aID, bID) in [(CGDirectDisplayID(8), CGDirectDisplayID(7)), (7, 8)] {
            let pair = MirrorPair(aID: aID, bID: bID)
            let fake = mirroredPairFake(pair)
            let service = GammaTemperatureService(io: fake.io)
            let warm = warmedPreferences(for: [pair.a, pair.b])
            _ = service.apply(displays: [pair.a, pair.b], preferences: warm)
            let originalB = try XCTUnwrap(fake.writeAttempts.last(where: { $0.displayID == pair.b.id })?.tables)
            _ = service.apply(displays: [pair.a, pair.child], preferences: warm)
            _ = service.apply(displays: [pair.a, pair.child], preferences: .defaultsWithWarmthOff)

            _ = service.apply(displays: [pair.a, pair.child], preferences: warm)
            XCTAssertEqual(fake.resetCount, 1, "re-enabling while B is parked must not reset again")

            fake.readAttempts.removeAll()
            fake.writeAttempts.removeAll()
            _ = service.apply(displays: [pair.a, pair.b], preferences: warm)
            XCTAssertFalse(fake.readAttempts.contains(pair.b.id), "B's parked original baseline is reused")
            XCTAssertEqual(fake.writeAttempts.map(\.displayID), [pair.b.id])
            XCTAssertEqual(fake.writeAttempts.last?.tables, originalB, "no compounding from a recaptured table")
        }
    }

    func testPendingParkedRestoreIsFencedByProfileReplacement() {
        let pair = MirrorPair(aID: 8, bID: 7)
        let fake = mirroredPairFake(pair)
        let service = GammaTemperatureService(io: fake.io)
        let warm = warmedPreferences(for: [pair.a, pair.b])
        _ = service.apply(displays: [pair.a, pair.b], preferences: warm)
        _ = service.apply(displays: [pair.a, pair.child], preferences: warm)
        _ = service.apply(displays: [pair.a, pair.child], preferences: .defaultsWithWarmthOff)
        fake.failingIDs = [pair.b.id]
        _ = service.apply(displays: [pair.a, pair.b], preferences: .defaultsWithWarmthOff)

        fake.failingIDs = []
        fake.profileIdentifiers[pair.b.id] = "new-profile"
        fake.writeAttempts.removeAll()
        // A profile change arrives as a display reconfiguration; the settled refresh rebinds.
        service.reconcileDisplayOwnership(displays: [pair.a, pair.b])
        XCTAssertEqual(service.apply(displays: [pair.a, pair.b], preferences: .defaultsWithWarmthOff), "Off")
        XCTAssertTrue(fake.writeAttempts.isEmpty, "the old profile's baseline is never written")
        XCTAssertEqual(service.debugState.baselineCount, 0)
        XCTAssertEqual(fake.resetCount, 1)
    }

    func testSessionEndsWhenParkedObligationIsReleasedByOwnershipLoss() {
        for released in ["disconnect", "profile"] {
            let pair = MirrorPair(aID: 8, bID: 7)
            let fake = mirroredPairFake(pair)
            let service = GammaTemperatureService(io: fake.io)
            let warm = warmedPreferences(for: [pair.a, pair.b])
            _ = service.apply(displays: [pair.a, pair.b], preferences: warm)
            _ = service.apply(displays: [pair.a, pair.child], preferences: warm)
            _ = service.apply(displays: [pair.a, pair.child], preferences: .defaultsWithWarmthOff)
            XCTAssertTrue(service.debugState.didAttemptSessionReset, "B is parked and still owed")

            if released == "disconnect" {
                service.reconcileDisplayOwnership(displays: [pair.a])
            } else {
                fake.profileIdentifiers[pair.b.id] = "new-profile"
                service.reconcileDisplayOwnership(displays: [pair.a, pair.child])
            }
            _ = service.apply(displays: [pair.a], preferences: .defaultsWithWarmthOff)
            XCTAssertFalse(service.debugState.didAttemptSessionReset, "\(released): nothing owed ends the session")

            _ = service.apply(displays: [pair.a], preferences: warmedPreferences(for: [pair.a]))
            XCTAssertEqual(fake.resetCount, 2, "\(released): re-enabling starts a fresh clean-baseline session")
        }
    }

    func testExplicitRestoreReleasesParkedChildWithoutExtraReset() {
        let pair = MirrorPair(aID: 8, bID: 7)
        let fake = mirroredPairFake(pair)
        let service = GammaTemperatureService(io: fake.io)
        let warm = warmedPreferences(for: [pair.a, pair.b])
        _ = service.apply(displays: [pair.a, pair.b], preferences: warm)
        _ = service.apply(displays: [pair.a, pair.child], preferences: warm)
        fake.writeAttempts.removeAll()

        service.restoreIfWritten(displays: [pair.a, pair.child])

        XCTAssertEqual(fake.writeAttempts.map(\.displayID), [pair.a.id], "a mirror child is never written")
        XCTAssertEqual(fake.resetCount, 1, "explicit restore never issues a second global reset")
        XCTAssertFalse(service.debugState.didAttemptSessionReset)
    }

    private func warmedPreferences(for displays: [DisplayInfo]? = nil) -> AppPreferences {
        var preferences = AppPreferences.defaults
        preferences.colorMode = .manual
        preferences.manualTemperature = 3_500
        for target in displays ?? [display] {
            preferences.displayPreferences[target.key] = DisplayPreferences()
        }
        return preferences
    }

    private func nonlinearTables() -> GammaTables {
        GammaTables(
            red: [0, 0.31, 0.72, 1],
            green: [0, 0.27, 0.68, 0.98],
            blue: [0, 0.22, 0.61, 0.95]
        )
    }

    private func alternateTables() -> GammaTables {
        GammaTables(
            red: [0, 0.18, 0.63, 0.99],
            green: [0, 0.16, 0.57, 0.96],
            blue: [0, 0.14, 0.52, 0.91]
        )
    }
}

private enum FakeError: Error {
    case read
    case write
}

private final class FakeGammaIO {
    struct WriteAttempt {
        var displayID: CGDirectDisplayID
        var tables: GammaTables
    }

    var resetCount = 0
    var readCount = 0
    var readAttempts: [CGDirectDisplayID] = []
    var readResults: [Result<GammaTables, Error>] = []
    var tablesByID: [CGDirectDisplayID: GammaTables] = [:]
    var failNextWrites = 0
    var failingIDs: Set<CGDirectDisplayID> = []
    var writeAttempts: [WriteAttempt] = []
    var profileIdentifiers: [CGDirectDisplayID: String] = [:]

    lazy var io = GammaTableIO(
        resetColorSync: { [unowned self] in resetCount += 1 },
        read: { [unowned self] displayID in
            readCount += 1
            readAttempts.append(displayID)
            if !readResults.isEmpty {
                return try readResults.removeFirst().get()
            }
            guard let tables = tablesByID[displayID] else {
                XCTFail("unexpected gamma read for display \(displayID)")
                throw FakeError.read
            }
            return tables
        },
        write: { [unowned self] tables, displayID in
            writeAttempts.append(WriteAttempt(displayID: displayID, tables: tables))
            if failNextWrites > 0 {
                failNextWrites -= 1
                throw FakeError.write
            }
            if failingIDs.contains(displayID) {
                throw FakeError.write
            }
            tablesByID[displayID] = tables
        },
        profileIdentifier: { [unowned self] displayID in
            profileIdentifiers[displayID, default: "profile-default"]
        }
    )
}

private extension AppPreferences {
    static var defaultsWithWarmthOff: AppPreferences {
        var preferences = AppPreferences.defaults
        preferences.colorMode = .off
        return preferences
    }
}
