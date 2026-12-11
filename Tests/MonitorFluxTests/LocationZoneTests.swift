// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import XCTest
@testable import MonitorFlux

/// F-06 (audit 2026-10-23): the traveling hint and the Follow-sunset solar day must use one
/// validated place zone. Store cases inject a tiny offline place index; no geocoding, no
/// hardware (safe mode).
@MainActor
final class LocationZoneTests: XCTestCase {
    private let tokyo = (latitude: "35.6895", longitude: "139.6917")

    private func zone(_ id: String) -> TimeZone { TimeZone(identifier: id)! }

    private func solarPreferences(zoneID: String) -> AppPreferences {
        var p = AppPreferences.defaults
        p.scheduleSource = .solar
        p.latitude = tokyo.latitude
        p.longitude = tokyo.longitude
        p.locationTimeZoneID = zoneID
        p.dismissedLocationMismatchKey = ""
        return p
    }

    private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone("UTC")
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    // MARK: - Pure resolution

    func testNormalizationClearsUnrecognizedZoneAndKeepsValidOnes() {
        var p = AppPreferences.defaults
        p.locationTimeZoneID = "Invalid/Zone"
        XCTAssertEqual(p.normalized().locationTimeZoneID, "", "invalid id becomes unknown, queueing resolution")
        p.locationTimeZoneID = "Asia/Tokyo"
        XCTAssertEqual(p.normalized().locationTimeZoneID, "Asia/Tokyo")
        p.locationTimeZoneID = ""
        XCTAssertEqual(p.normalized().locationTimeZoneID, "")
    }

    func testHintUsesTheStoredSelectedZoneNotTheCoordinatesNearestCity() throws {
        // Tokyo coordinates, but the user's pick carries Los Angeles: the schedule computes its
        // solar day in Los Angeles, so the hint must reason about Los Angeles too.
        let p = solarPreferences(zoneID: "America/Los_Angeles")
        let now = utc(2026, 7, 1, 12)
        XCTAssertNil(LocationZone.mismatch(for: p, systemZone: zone("America/Los_Angeles"), now: now))
        let mismatch = try XCTUnwrap(LocationZone.mismatch(for: p, systemZone: zone("Asia/Tokyo"), now: now))
        XCTAssertEqual(mismatch.placeZoneID, "America/Los_Angeles")
        XCTAssertEqual(mismatch.dismissalKey, "America/Los_Angeles|Asia/Tokyo")
    }

    func testUnknownZoneNeverWarnsAndOtherModesClear() {
        let now = utc(2026, 7, 1, 12)
        for id in ["", "Invalid/Zone"] {
            XCTAssertNil(LocationZone.mismatch(for: solarPreferences(zoneID: id), systemZone: zone("Asia/Tokyo"), now: now))
        }
        var setTimes = solarPreferences(zoneID: "America/Los_Angeles")
        setTimes.scheduleSource = .manualTimes
        XCTAssertNil(LocationZone.mismatch(for: setTimes, systemZone: zone("Asia/Tokyo"), now: now))
    }

    func testSameOffsetDifferentZonesAndDSTUseTheStoredZone() {
        let summer = utc(2026, 7, 1, 12), winter = utc(2026, 1, 15, 12)
        let madrid = solarPreferences(zoneID: "Europe/Madrid")
        XCTAssertNil(LocationZone.mismatch(for: madrid, systemZone: zone("Europe/Paris"), now: summer))
        let phoenix = solarPreferences(zoneID: "America/Phoenix")
        XCTAssertNotNil(LocationZone.mismatch(for: phoenix, systemZone: zone("America/Denver"), now: summer))
        XCTAssertNil(LocationZone.mismatch(for: phoenix, systemZone: zone("America/Denver"), now: winter))
    }

    func testSolarDaySelectionFollowsTheSameZoneAsTheHint() {
        // At 12:00 UTC Tokyo's March 20 solar transit has passed, while Los Angeles is
        // still starting its March 20. The next Tokyo transit falls that evening on the
        // Los Angeles clock, so falling back to that zone selects a different solar day.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone("America/Los_Angeles")
        let date = utc(2026, 3, 20, 12)
        let tokyoDay = ColorSchedule.resolved(preferences: solarPreferences(zoneID: "Asia/Tokyo"),
                                              date: date, calendar: calendar)
        let outputDay = ColorSchedule.resolved(preferences: solarPreferences(zoneID: "America/Los_Angeles"),
                                               date: date, calendar: calendar)
        XCTAssertNotEqual(tokyoDay, outputDay, "fixture must make the zone choice observable")
        // An unknown zone selects the output calendar's day — and the hint is quiet, the same
        // "treat it as the Mac's zone" policy.
        for unknown in ["", "Invalid/Zone"] {
            let p = solarPreferences(zoneID: unknown)
            XCTAssertEqual(ColorSchedule.resolved(preferences: p, date: date, calendar: calendar), outputDay)
            XCTAssertNil(LocationZone.mismatch(for: p, systemZone: calendar.timeZone, now: date))
        }
        // A known stored zone drives both the day and the hint.
        XCTAssertNotNil(LocationZone.mismatch(for: solarPreferences(zoneID: "Asia/Tokyo"),
                                              systemZone: calendar.timeZone, now: date))
    }

    // MARK: - Store integration (safe mode, injected offline index)

    /// A zone at least two hours from this Mac's clock, so the hint fires on any test host.
    private var farZoneID: String {
        let offset = TimeZone.current.secondsFromGMT(for: Date())
        return abs(offset - 9 * 3600) >= 2 * 3600 ? "Asia/Tokyo" : "America/Los_Angeles"
    }

    /// One indexed city at the Tokyo coordinates, labelled with `zoneID`.
    private func fixtureIndex(zoneID: String) -> PlaceIndex {
        PlaceIndex.load(from: """
        T\t\(zoneID)
        A\tTokyo
        C\tFixture City\t0\tJP\t35.6895\t139.6917\t1000000\t0
        """)
    }

    private func importData(zoneID: String) throws -> Data {
        var p = solarPreferences(zoneID: zoneID)
        p.colorMode = .off
        p.keyboardControlEnabled = false
        p.followBuiltInBrightness = false
        return try JSONEncoder().encode(p) // raw, not normalized: exactly what a file holds
    }

    private func spin(until condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(condition(), "condition not reached", file: file, line: line)
    }

    /// Wait until every offline lookup already awaiting the place index has run its post-load
    /// main-actor step: await the (shared, cached) index load, then take one more main-actor hop
    /// so continuations resumed by the same load are drained first.
    private func settleResolutions(_ store: AppStore) {
        let loaded = expectation(description: "place index loaded")
        Task { @MainActor in
            _ = await store.loadedPlaceIndex()
            await Task.yield()
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 2)
        let hop = expectation(description: "main actor drained")
        DispatchQueue.main.async { hop.fulfill() }
        wait(for: [hop], timeout: 2)
    }

    func testInvalidZoneImportResolvesOfflineThenRefreshesHint() throws {
        let far = farZoneID
        let index = fixtureIndex(zoneID: far)
        try withSafeAppStore(placeIndexLoader: { index }) { store in
            _ = try store.importPreferences(from: importData(zoneID: "Invalid/Zone"))
            XCTAssertEqual(store.preferences.locationTimeZoneID, "", "import never keeps an invalid zone")
            XCTAssertNil(store.locationMismatch, "unknown zone: same quiet fallback as the solar day")
            spin { store.preferences.locationTimeZoneID == far }
            XCTAssertEqual(store.locationMismatch?.placeZoneID, far, "hint refreshed when the zone committed")
            XCTAssertEqual(store.locationMismatch,
                           LocationZone.mismatch(for: store.preferences, systemZone: .current, now: Date()))
            // Dismissal is keyed by the same zone the schedule uses.
            store.dismissLocationMismatch()
            XCTAssertEqual(store.preferences.dismissedLocationMismatchKey, "\(far)|\(TimeZone.current.identifier)")
            XCTAssertNil(store.locationMismatch)
            store.refreshLocationMismatch()
            XCTAssertNil(store.locationMismatch)
            store.prepareForTermination()
        }
    }

    func testLegacyEmptyZoneResolvesButAValidPickIsNeverReplaced() throws {
        let far = farZoneID
        let index = fixtureIndex(zoneID: far)
        try withSafeAppStore(placeIndexLoader: { index }) { store in
            _ = try store.importPreferences(from: importData(zoneID: ""))
            spin { store.preferences.locationTimeZoneID == far }

            // A valid stored zone that disagrees with the nearest indexed city stays put, and the
            // hint follows it rather than the index.
            let mac = TimeZone.current.identifier
            _ = try store.importPreferences(from: importData(zoneID: mac))
            settleResolutions(store)
            XCTAssertEqual(store.preferences.locationTimeZoneID, mac)
            XCTAssertNil(store.locationMismatch, "the stored zone is the Mac's own; the far nearest city is ignored")
            store.prepareForTermination()
        }
    }

    func testMissingIndexLeavesZoneUnknownWithConsistentFallback() throws {
        try withSafeAppStore(placeIndexLoader: { PlaceIndex() }) { store in
            _ = try store.importPreferences(from: importData(zoneID: "Invalid/Zone"))
            settleResolutions(store)
            XCTAssertEqual(store.preferences.locationTimeZoneID, "")
            XCTAssertNil(store.locationMismatch)
            let times = try XCTUnwrap(store.solarTimes)
            let expected = SolarCalculator.times(latitude: 35.6895, longitude: 139.6917, date: Date(),
                                                 locationTimeZone: .current, outputTimeZone: .current)
            XCTAssertEqual(times.sunriseMinutes, expected.sunriseMinutes)
            XCTAssertEqual(times.sunsetMinutes, expected.sunsetMinutes)
            store.prepareForTermination()
        }
    }

    func testImportFencesAnInFlightDeviceFixLookupWithTheSameCoordinates() throws {
        // Only the generation can fence this: the import keeps the same coordinates and keeps
        // following the device, so the naming lookup's value checks all still pass.
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let index = fixtureIndex(zoneID: farZoneID)
        try withSafeAppStore(placeIndexLoader: { gate.wait(); return index }) { store in
            store.applyLocation(.init(latitude: 35.6895, longitude: 139.6917))
            XCTAssertEqual(store.preferences.locationTimeZoneID, "", "naming lookup now in flight")
            let mac = TimeZone.current.identifier
            var imported = solarPreferences(zoneID: mac)
            imported.locationFollowsDevice = true
            imported.locationName = "Imported Name"
            imported.colorMode = .off
            imported.keyboardControlEnabled = false
            imported.followBuiltInBrightness = false
            XCTAssertEqual(imported.latitude, store.preferences.latitude)
            XCTAssertEqual(imported.longitude, store.preferences.longitude)
            _ = try store.importPreferences(from: JSONEncoder().encode(imported))
            gate.signal()
            settleResolutions(store)
            XCTAssertEqual(store.preferences.locationTimeZoneID, mac)
            XCTAssertEqual(store.preferences.locationName, "Imported Name")
            store.prepareForTermination()
        }
    }

    func testStaleResolutionCannotOverwriteANewerPick() throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let staleIndex = fixtureIndex(zoneID: farZoneID)
        try withSafeAppStore(placeIndexLoader: { gate.wait(); return staleIndex }) { store in
            _ = try store.importPreferences(from: importData(zoneID: ""))
            // The user picks a place while the nearest-city lookup is still loading.
            let picked = try XCTUnwrap(PlaceIndex.load(from: """
            T\tEurope/London
            A\tEngland
            C\tLondon\t0\tGB\t51.5072\t-0.1276\t9000000\t0
            """).search("London").first)
            store.applyPlace(picked)
            gate.signal()
            settleResolutions(store)
            XCTAssertEqual(store.preferences.locationTimeZoneID, "Europe/London")
            XCTAssertEqual(store.locationMismatch,
                           LocationZone.mismatch(for: store.preferences, systemZone: .current, now: Date()))
            store.prepareForTermination()
        }
    }
}
