// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

#if arch(x86_64)
import XCTest
@testable import MonitorFlux

final class IntelDDCRoutingTests: XCTestCase {
    func testNativeFailureNeverWritesThroughAnOrdinalThatCanChangeAfterDiscovery() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        // Discovery shows the intended display at index 1. In the next invocation the
        // same index points to a replacement display, whether or not macOS has notified us.
        let executable = directory.appendingPathComponent("ddcctl")
        try """
        #!/bin/sh
        case "$1" in
          -h)
            printf '%s\\n' 'D: CGDisplay intended dispID(#54) (1920x1080 0°) 88.00 DPI' 'I: found 1 external display'
            ;;
          -d)
            printf '%s\\n' '77' >> "${0%/*}/writes"
            ;;
        esac
        """.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let previousPath = getenv("PATH").map { String(cString: $0) }
        // The retired backend sorted all candidate paths. The /./ prefix puts this fake
        // ahead of its standard search directories even if a real ddcctl is installed.
        guard setenv("PATH", "/." + directory.path, 1) == 0 else {
            return XCTFail("Could not install the fixture PATH")
        }
        defer {
            if let previousPath {
                setenv("PATH", previousPath, 1)
            } else {
                unsetenv("PATH")
            }
        }

        let display = DisplayInfo(id: 54, name: "Fixture monitor", frameDescription: "", isBuiltIn: false)
        let backend = HardwareDDCBackend(native: NativeDDCBackend(resolveFramebuffer: { id in
            XCTAssertEqual(id, display.id)
            return 0
        }))
        for write in [backend.setBrightness, backend.setContrast] {
            XCTAssertThrowsError(try write(40, display)) { error in
                guard case NativeDDCError.missingFramebuffer = error else {
                    return XCTFail("Expected the native framebuffer error, got \(error)")
                }
            }
        }
        let writes = directory.appendingPathComponent("writes")
        if files.fileExists(atPath: writes.path) {
            let targets = try String(contentsOf: writes, encoding: .utf8).split(whereSeparator: \.isNewline)
            XCTFail("Ordinal-only tool wrote to display IDs \(targets)")
        }
    }
}
#endif
