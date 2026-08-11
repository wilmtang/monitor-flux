// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import XCTest
@testable import MonitorFlux

final class SolarCalculatorTests: XCTestCase {
    private func utcDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        return calendar.date(from: components)!
    }

    func testEquatorEquinoxIsRoughlySixToSix() {
        let utc = TimeZone(identifier: "UTC")!
        let times = SolarCalculator.times(latitude: 0, longitude: 0, date: utcDate(2023, 3, 20), timeZone: utc)

        XCTAssertEqual(Double(try XCTUnwrap(times.sunriseMinutes)), 6 * 60, accuracy: 20)
        XCTAssertEqual(Double(try XCTUnwrap(times.sunsetMinutes)), 18 * 60, accuracy: 20)
    }

    func testSeattleSummerSolsticeIsALongDay() throws {
        let tz = TimeZone(identifier: "America/Los_Angeles")!
        let times = SolarCalculator.times(latitude: 47.6, longitude: -122.3, date: utcDate(2023, 6, 21), timeZone: tz)

        let sunrise = try XCTUnwrap(times.sunriseMinutes)
        let sunset = try XCTUnwrap(times.sunsetMinutes)
        XCTAssertLessThan(sunrise, sunset)
        // Almanac: ~05:11 sunrise, ~21:11 sunset PDT.
        XCTAssertEqual(Double(sunrise), 5 * 60 + 11, accuracy: 25)
        XCTAssertEqual(Double(sunset), 21 * 60 + 11, accuracy: 25)
    }

    func testLongitude179PreservesValidWrappedEvents() throws {
        let utc = TimeZone(identifier: "UTC")!
        let times = SolarCalculator.times(latitude: 0, longitude: 179, date: utcDate(2026, 3, 20), timeZone: utc)

        XCTAssertEqual(Double(try XCTUnwrap(times.sunriseMinutes)), 18 * 60 + 9, accuracy: 20)
        XCTAssertEqual(Double(try XCTUnwrap(times.sunsetMinutes)), 6 * 60 + 16, accuracy: 20)
        XCTAssertGreaterThan(try XCTUnwrap(times.sunriseMinutes), try XCTUnwrap(times.sunsetMinutes))
        XCTAssertLessThan(try XCTUnwrap(times.sunrise), try XCTUnwrap(times.sunset))
    }

    func testNorthernSummerDayMayWrapPastCivilMidnight() throws {
        let reykjavik = TimeZone(identifier: "Atlantic/Reykjavik")!
        let times = SolarCalculator.times(
            latitude: 64.15,
            longitude: -21.9,
            date: utcDate(2026, 6, 21),
            timeZone: reykjavik
        )

        XCTAssertGreaterThan(try XCTUnwrap(times.sunriseMinutes), try XCTUnwrap(times.sunsetMinutes))
        XCTAssertLessThan(try XCTUnwrap(times.sunrise), try XCTUnwrap(times.sunset))
    }

    func testPlaceCivilDateIsIndependentOfMacOutputZone() {
        let seattle = TimeZone(identifier: "America/Los_Angeles")!
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let instant = Date(timeIntervalSince1970: 1_767_226_800)

        let onSeattleClock = SolarCalculator.times(
            latitude: 47.6,
            longitude: -122.3,
            date: instant,
            locationTimeZone: seattle,
            outputTimeZone: seattle
        )
        let onTokyoClock = SolarCalculator.times(
            latitude: 47.6,
            longitude: -122.3,
            date: instant,
            locationTimeZone: seattle,
            outputTimeZone: tokyo
        )

        XCTAssertEqual(onSeattleClock.sunrise, onTokyoClock.sunrise)
        XCTAssertEqual(onSeattleClock.sunset, onTokyoClock.sunset)
        XCTAssertNotEqual(onSeattleClock.sunriseMinutes, onTokyoClock.sunriseMinutes)
    }

    func testPlaceAndOutputDSTBoundariesKeepOrderedAbsoluteEvents() throws {
        let seattle = TimeZone(identifier: "America/Los_Angeles")!
        let denver = TimeZone(identifier: "America/Denver")!
        for date in [utcDate(2026, 3, 8), utcDate(2026, 11, 1)] {
            let times = SolarCalculator.times(
                latitude: 47.6,
                longitude: -122.3,
                date: date,
                locationTimeZone: seattle,
                outputTimeZone: denver
            )
            XCTAssertLessThan(try XCTUnwrap(times.sunrise), try XCTUnwrap(times.sunset))
            XCTAssertNotNil(times.sunriseMinutes)
            XCTAssertNotNil(times.sunsetMinutes)
        }
    }

    func testPolarSummerHasNoSunset() {
        let utc = TimeZone(identifier: "UTC")!
        let times = SolarCalculator.times(latitude: 78, longitude: 15, date: utcDate(2023, 6, 21), timeZone: utc)

        XCTAssertNil(times.sunriseMinutes)
        XCTAssertNil(times.sunsetMinutes)
    }

    func testPolarWinterHasNoSunrise() {
        let utc = TimeZone(identifier: "UTC")!
        let times = SolarCalculator.times(latitude: 78, longitude: 15, date: utcDate(2023, 12, 21), timeZone: utc)

        XCTAssertNil(times.sunriseMinutes)
        XCTAssertNil(times.sunsetMinutes)
    }
}
