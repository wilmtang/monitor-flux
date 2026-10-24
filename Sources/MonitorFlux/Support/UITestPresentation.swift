// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import CoreGraphics

/// Disposable UI fixtures belong on the built-in display, never the primary work display.
/// Keep this separate from interactive safe mode, which is still an ordinary app session.
enum UITestPresentation {
    static var isEnabled: Bool {
        LaunchEnvironment.isUITest(ProcessInfo.processInfo.environment)
    }

    struct Display {
        var id: CGDirectDisplayID
        var isBuiltIn: Bool
        var isMain: Bool
        var isMirrored: Bool
    }

    static func targetID(in displays: [Display]) -> CGDirectDisplayID? {
        displays.first { $0.isBuiltIn && !$0.isMain && !$0.isMirrored }?.id
    }

    static func frame(size: CGSize, within visibleFrame: CGRect) -> CGRect? {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              size.width <= visibleFrame.width, size.height <= visibleFrame.height
        else { return nil }
        return CGRect(x: visibleFrame.midX - size.width / 2,
                      y: visibleFrame.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    @MainActor
    static var screen: NSScreen? {
        let screens = NSScreen.screens
        let displays = screens.compactMap { screen -> Display? in
            guard let id = displayID(for: screen) else { return nil }
            return Display(id: id, isBuiltIn: CGDisplayIsBuiltin(id) != 0,
                           isMain: id == CGMainDisplayID(), isMirrored: CGDisplayIsInMirrorSet(id) != 0)
        }
        guard let id = targetID(in: displays) else { return nil }
        return screens.first { displayID(for: $0) == id }
    }

    @MainActor
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Position before ordering front, so no frame ever flashes on the primary display.
    @MainActor
    static func place(_ window: NSWindow) -> Bool {
        guard let screen, let frame = frame(size: window.frame.size, within: screen.visibleFrame) else {
            window.orderOut(nil)
            AppLog.snapshot.error("UI test window refused: no suitable non-primary built-in display or window does not fit")
            return false
        }
        window.setFrame(frame, display: false)
        return true
    }
}
