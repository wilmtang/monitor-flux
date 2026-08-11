// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import XCTest
@testable import MonitorFlux

final class PreferencesStoreRecoveryTests: XCTestCase {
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

    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "MonitorFluxTests.PreferencesStore.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }
}
