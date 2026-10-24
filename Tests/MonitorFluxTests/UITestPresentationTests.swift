// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics
import XCTest
@testable import MonitorFlux

final class UITestPresentationTests: XCTestCase {
    private let work = UITestPresentation.Display(id: 1, isBuiltIn: false, isMain: true, isMirrored: false)
    private let builtIn = UITestPresentation.Display(id: 2, isBuiltIn: true, isMain: false, isMirrored: false)

    func testMixedInventoryUsesBuiltInRegardlessOfOrdering() {
        XCTAssertEqual(UITestPresentation.targetID(in: [work, builtIn]), 2)
        XCTAssertEqual(UITestPresentation.targetID(in: [builtIn, work]), 2)
    }

    func testNoFallbackToExternalOrPrimaryDisplay() {
        XCTAssertNil(UITestPresentation.targetID(in: []))
        XCTAssertNil(UITestPresentation.targetID(in: [work])) // clamshell/external-only
        var primaryBuiltIn = builtIn
        primaryBuiltIn.isMain = true
        XCTAssertNil(UITestPresentation.targetID(in: [primaryBuiltIn, work]))
    }

    func testMirroringCannotPutFixturePixelsOnWorkDisplay() {
        var mirrored = builtIn
        mirrored.isMirrored = true
        XCTAssertNil(UITestPresentation.targetID(in: [work, mirrored]))
    }

    func testWindowIsContainedOnOffsetBuiltInScreen() throws {
        for visible in [CGRect(x: -1512, y: -300, width: 1512, height: 900),
                        CGRect(x: 3440, y: 700, width: 1512, height: 900)] {
            let frame = try XCTUnwrap(UITestPresentation.frame(size: CGSize(width: 800, height: 628), within: visible))
            XCTAssertTrue(visible.contains(frame))
            XCTAssertEqual(frame.midX, visible.midX)
            XCTAssertEqual(frame.midY, visible.midY)
        }
    }

    func testOversizedAndInvalidWindowsAreRefusedInsteadOfSpillingOntoWorkDisplay() {
        let visible = CGRect(x: 0, y: 0, width: 800, height: 600)
        for size in [CGSize(width: 801, height: 600), CGSize(width: 800, height: 601),
                     CGSize.zero, CGSize(width: CGFloat.infinity, height: 600)] {
            XCTAssertNil(UITestPresentation.frame(size: size, within: visible))
        }
    }
}
