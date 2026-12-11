// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import XCTest
@testable import MonitorFlux

final class PreferencesStoreRecoveryTests: XCTestCase {
    func testReadOnlyLoadKeepsNewAndLegacyRecoveryInMemory() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let orphan = Data("older invalid settings".utf8)
        let corrupt = Data("new invalid settings".utf8)
        defaults.set(orphan, forKey: prefix + "legacy")
        defaults.set(["missing-blob"], forKey: prefix + "pending")
        defaults.set(corrupt, forKey: PreferencesStore.preferencesKey)
        let stored = try XCTUnwrap(defaults.persistentDomain(forName: suite)) as NSDictionary

        let load = PreferencesStore.load(defaults: defaults, persistRecovery: false)

        XCTAssertEqual(load.preferences, .defaults)
        XCTAssertEqual(load.corruptRecoveries.map(\.data), [orphan, corrupt])
        XCTAssertEqual(try XCTUnwrap(defaults.persistentDomain(forName: suite)) as NSDictionary, stored)
    }

    func testCorruptBytesArePreservedExactlyAcrossNormalSaveAndRelaunch() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let corrupt = Data([0x00, 0xFF, 0x7B, 0x20, 0x62, 0x61, 0x64])
        defaults.set(corrupt, forKey: PreferencesStore.preferencesKey)

        let first = PreferencesStore.load(defaults: defaults)
        let firstRecovery = try XCTUnwrap(first.corruptRecovery)
        XCTAssertEqual(first.preferences, .defaults)
        XCTAssertEqual(firstRecovery.data, corrupt)

        // The app's normal debounce may save defaults immediately after recovery. That must not
        // resolve or replace the evidence, and the next launch must report the same incident ID.
        PreferencesStore.save(.defaults, defaults: defaults)
        let relaunched = PreferencesStore.load(defaults: defaults)
        XCTAssertEqual(relaunched.corruptRecovery, firstRecovery)
    }

    func testReadingOriginalBytesDoesNotResolveWarning() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let corrupt = Data("not valid settings".utf8)
        defaults.set(corrupt, forKey: PreferencesStore.preferencesKey)

        let recovery = try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)
        XCTAssertEqual(recovery.data, corrupt, "export source must be byte-for-byte identical")
        XCTAssertEqual(
            PreferencesStore.load(defaults: defaults).corruptRecovery?.identifier,
            recovery.identifier,
            "exporting/reading evidence must leave the warning pending"
        )
    }

    func testKeepDefaultsExplicitlyResolvesOnlyMatchingIncident() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("broken".utf8), forKey: PreferencesStore.preferencesKey)
        let recovery = try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)
        PreferencesStore.save(.defaults, defaults: defaults)

        PreferencesStore.resolveCorruptRecovery(identifier: "stale-id", defaults: defaults)
        XCTAssertNotNil(PreferencesStore.load(defaults: defaults).corruptRecovery)

        PreferencesStore.resolveCorruptRecovery(identifier: recovery.identifier, defaults: defaults)
        XCTAssertNil(PreferencesStore.load(defaults: defaults).corruptRecovery)
    }

    func testDistinctCorruptIncidentGetsDistinctIdentifier() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("first broken value".utf8), forKey: PreferencesStore.preferencesKey)
        let first = try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)

        defaults.set(Data("second broken value".utf8), forKey: PreferencesStore.preferencesKey)
        let second = try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)
        XCTAssertNotEqual(second.identifier, first.identifier)
        XCTAssertEqual(first.data, Data("first broken value".utf8))
        XCTAssertEqual(second.data, Data("second broken value".utf8))
    }

    func testOnlySuccessfulRecoveryImportResolvesIncident() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("broken".utf8), forKey: PreferencesStore.preferencesKey)
        let recovery = try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)

        XCTAssertThrowsError(try PreferencesStore.importData(
            Data("still broken".utf8),
            resolvingCorruptRecovery: recovery.identifier,
            defaults: defaults
        ))
        XCTAssertNotNil(PreferencesStore.load(defaults: defaults).corruptRecovery)

        let valid = try PreferencesStore.exportData(.defaults)
        _ = try PreferencesStore.importData(
            valid,
            resolvingCorruptRecovery: recovery.identifier,
            defaults: defaults
        )
        // Simulate the successful import's normal save, then verify the pending warning is gone.
        PreferencesStore.save(.defaults, defaults: defaults)
        XCTAssertNil(PreferencesStore.load(defaults: defaults).corruptRecovery)
    }

    // MARK: - F-07 (audit 2026-10-23): every unresolved incident stays reachable by identity

    private let prefix = "MonitorFlux.preferences.v1.corrupt."

    private func corruptLoad(_ bytes: String, _ defaults: UserDefaults) throws -> PreferencesStore.CorruptRecovery {
        defaults.set(Data(bytes.utf8), forKey: PreferencesStore.preferencesKey)
        return try XCTUnwrap(PreferencesStore.load(defaults: defaults).corruptRecovery)
    }

    func testSupersededIncidentStaysReachableAndIsResolvedOnlyByItsOwnIdentity() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try corruptLoad("first invalid", defaults)
        let second = try corruptLoad("second invalid", defaults)
        PreferencesStore.save(.defaults, defaults: defaults) // the app's normal debounce save

        // Relaunch: the newest is shown, the older stays listed with its exact bytes.
        XCTAssertEqual(PreferencesStore.load(defaults: defaults).corruptRecovery, second)
        XCTAssertEqual(PreferencesStore.pendingCorruptRecoveries(defaults: defaults), [first, second])

        // Resolving the current incident must not resolve (or delete) the superseded one.
        PreferencesStore.resolveCorruptRecovery(identifier: second.identifier, defaults: defaults)
        XCTAssertNil(defaults.data(forKey: prefix + second.identifier))
        XCTAssertEqual(defaults.data(forKey: prefix + first.identifier), Data("first invalid".utf8))
        let relaunched = PreferencesStore.load(defaults: defaults)
        XCTAssertEqual(relaunched.corruptRecovery, first, "the older incident is reachable again")
        XCTAssertEqual(relaunched.corruptRecovery?.data, Data("first invalid".utf8), "byte-exact export source")

        PreferencesStore.resolveCorruptRecovery(identifier: first.identifier, defaults: defaults)
        XCTAssertNil(PreferencesStore.load(defaults: defaults).corruptRecovery)
        XCTAssertEqual(PreferencesStore.pendingCorruptRecoveries(defaults: defaults), [])
        XCTAssertNil(defaults.data(forKey: prefix + first.identifier))
    }

    func testResolvingAnOlderIncidentKeepsTheCurrentOne() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try corruptLoad("first invalid", defaults)
        let second = try corruptLoad("second invalid", defaults)
        PreferencesStore.resolveCorruptRecovery(identifier: first.identifier, defaults: defaults)
        XCTAssertEqual(PreferencesStore.pendingCorruptRecoveries(defaults: defaults), [second])
        XCTAssertEqual(PreferencesStore.load(defaults: defaults).corruptRecovery, second)
    }

    func testRepeatedBytesReuseTheirIncidentWithoutANewBlob() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try corruptLoad("first invalid", defaults)
        XCTAssertEqual(try corruptLoad("first invalid", defaults), first)
        let second = try corruptLoad("second invalid", defaults)
        // The older bytes recur: same identity, now the newest, and still only two blobs.
        XCTAssertEqual(try corruptLoad("first invalid", defaults), first)
        XCTAssertEqual(PreferencesStore.pendingCorruptRecoveries(defaults: defaults), [second, first])
        let blobs = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix(prefix) && !$0.hasSuffix(".current") && !$0.hasSuffix(".pending")
        }
        XCTAssertEqual(blobs.count, 2)
    }

    func testOrphanedBlobsFromTheSinglePointerFormatAreAdopted() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // What the old single-pointer build left after two incidents: the first blob orphaned,
        // the pointer naming only the second. Plus a listed id whose bytes are gone must be dropped.
        let orphan = Data([0x00, 0xFF, 0x01])
        let current = Data("second invalid".utf8)
        defaults.set(orphan, forKey: prefix + "aaa-orphan")
        defaults.set(current, forKey: prefix + "bbb-current")
        defaults.set("bbb-current", forKey: prefix + "current")
        defaults.set(["zzz-dangling"], forKey: prefix + "pending") // listed, but its bytes are gone
        defaults.set(try PreferencesStore.exportData(.defaults), forKey: PreferencesStore.preferencesKey)

        let load = PreferencesStore.load(defaults: defaults)
        XCTAssertEqual(load.preferences, .defaults)
        XCTAssertEqual(load.corruptRecovery, .init(identifier: "bbb-current", data: current))
        XCTAssertEqual(PreferencesStore.pendingCorruptRecoveries(defaults: defaults), [
            .init(identifier: "aaa-orphan", data: orphan),
            .init(identifier: "bbb-current", data: current),
        ])
        XCTAssertEqual(defaults.stringArray(forKey: prefix + "pending"), ["aaa-orphan", "bbb-current"],
                       "the dangling id is dropped from the list")
        XCTAssertEqual(defaults.data(forKey: prefix + "aaa-orphan"), orphan, "no preserved bytes removed")
        XCTAssertEqual(defaults.data(forKey: prefix + "bbb-current"), current)
        // Resolving the pointer's incident leaves the adopted orphan reachable.
        PreferencesStore.resolveCorruptRecovery(identifier: "bbb-current", defaults: defaults)
        XCTAssertEqual(PreferencesStore.load(defaults: defaults).corruptRecovery,
                       .init(identifier: "aaa-orphan", data: orphan))
        XCTAssertEqual(defaults.string(forKey: prefix + "current"), "aaa-orphan",
                       "the legacy pointer tracks the newest pending incident")
    }

    func testRecoveryImportResolvesOnlyTheShownIncident() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try corruptLoad("first invalid", defaults)
        let second = try corruptLoad("second invalid", defaults)
        XCTAssertThrowsError(try PreferencesStore.importData(
            Data("still broken".utf8), resolvingCorruptRecovery: second.identifier, defaults: defaults
        ))
        XCTAssertEqual(PreferencesStore.pendingCorruptRecoveries(defaults: defaults), [first, second])

        _ = try PreferencesStore.importData(
            try PreferencesStore.exportData(.defaults), resolvingCorruptRecovery: second.identifier, defaults: defaults
        )
        PreferencesStore.save(.defaults, defaults: defaults)
        XCTAssertEqual(PreferencesStore.load(defaults: defaults).corruptRecovery, first)
    }

    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "MonitorFluxTests.PreferencesStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }
}
