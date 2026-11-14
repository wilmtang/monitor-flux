import XCTest
@testable import MonitorFlux

final class SettingsSidebarWidthTests: XCTestCase {
    private func width(step: Int) -> (min: CGFloat, ideal: CGFloat) {
        var preferences = AppPreferences()
        preferences.fontSizeStep = step
        return preferences.settingsSidebarWidth
    }

    func testDefaultZoomKeepsTheOriginalWidths() {
        let width = width(step: AppPreferences.defaultFontSizeStep)
        XCTAssertEqual(width.min, 210)
        XCTAssertEqual(width.ideal, 240)
    }

    func testWidthsGrowWithZoomUntilTheCap() {
        var previous = width(step: AppPreferences.fontSizeStepRange.lowerBound)
        for step in AppPreferences.fontSizeStepRange.dropFirst() {
            let current = width(step: step)
            XCTAssertGreaterThanOrEqual(current.min, previous.min)
            XCTAssertGreaterThanOrEqual(current.ideal, previous.ideal)
            XCTAssertLessThanOrEqual(current.min, current.ideal)
            previous = current
        }
    }

    func testLargestZoomLeavesMostOfTheDefaultWindowToTheDetailPane() {
        let width = width(step: AppPreferences.fontSizeStepRange.upperBound)
        XCTAssertEqual(width.min, AppPreferences.settingsSidebarMaxMinWidth)
        XCTAssertEqual(width.ideal, AppPreferences.settingsSidebarMaxIdealWidth)
        XCTAssertLessThan(width.ideal, 800 / 2)
    }
}
