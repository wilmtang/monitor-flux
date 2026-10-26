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
