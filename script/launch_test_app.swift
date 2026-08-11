#!/usr/bin/env swift
// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: launch_test_app.swift APP_BUNDLE\n".utf8))
    exit(2)
}

let bundleURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = false
configuration.createsNewApplicationInstance = true
configuration.environment = ProcessInfo.processInfo.environment

var result: Result<pid_t, Error>?
NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { application, error in
    if let error {
        result = .failure(error)
    } else if let application {
        result = .success(application.processIdentifier)
    } else {
        result = .failure(NSError(
            domain: "MonitorFluxLaunch",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Launch returned no application"]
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
