#!/usr/bin/env swift
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: launch_test_app.swift APP_BUNDLE | --check-display\n".utf8))
    exit(2)
}

// Fail before launching: a closed lid, mirrored panel, or built-in primary is not a
// license to put verification UI on the user's work display.
guard NSScreen.screens.contains(where: { screen in
    guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    else { return false }
    return CGDisplayIsBuiltin(id) != 0 && id != CGMainDisplayID() && CGDisplayIsInMirrorSet(id) == 0
}) else {
    FileHandle.standardError.write(Data("test launch refused: no non-primary, unmirrored built-in display\n".utf8))
    exit(1)
}
if CommandLine.arguments[1] == "--check-display" {
    print("UI test display available")
    exit(0)
}
let bundleURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = false
configuration.createsNewApplicationInstance = true
configuration.environment = ProcessInfo.processInfo.environment
configuration.environment["MONITORFLUX_TEST"] = "1"

var result: Result<pid_t, Error>?
NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { application, error in
    if let error {
        result = .failure(error)
    } else if let pid = application?.processIdentifier, pid > 1 {
        result = .success(pid)
    } else {
        result = .failure(NSError(
            domain: "MonitorFluxLaunch",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Launch returned no usable application PID"]
        ))
    }
}

while result == nil {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
}

switch result! {
case let .success(pid):
    print(pid)
case let .failure(error):
    FileHandle.standardError.write(Data("launch failed: \(error.localizedDescription)\n".utf8))
    exit(1)
}
