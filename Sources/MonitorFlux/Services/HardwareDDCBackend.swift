// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import CoreGraphics

enum DDCControlKind: Sendable {
    case brightness
    case contrast
}

struct HardwareDDCBackend: Sendable {
    #if arch(arm64)
    private let arm64 = Arm64DDCBackend()
    #else
    private let native: NativeDDCBackend

    init(native: NativeDDCBackend = NativeDDCBackend()) {
        self.native = native
    }
    #endif

    var name: String {
        #if arch(arm64)
        "Native IOAVService"
        #else
        "Native IOKit"
        #endif
    }

    /// Drop any cached per-display I2C service handles. Called when the display layout
    /// changes so a re-plugged monitor re-resolves instead of writing to a stale handle.
    func invalidateServiceCache() {
        #if arch(arm64)
        Arm64DDCBackend.invalidateServiceCache()
        #endif
    }

    /// Which external displays can actually do DDC — a non-destructive capability check (no
    /// monitor round-trip). On Apple Silicon it's a global IOAVService→display match (so a
    /// non-DDC monitor beside a real one isn't credited a borrowed service); on Intel there's no
    /// equally cheap probe, so assume every external is capable (the prior, optimistic behavior).
    func ddcCapableDisplays(_ displays: [DisplayInfo]) -> Set<CGDirectDisplayID> {
        #if arch(arm64)
        return Arm64DDCBackend.capableDisplays(among: displays)
        #else
        return Set(displays.filter(\.isDDCTransportEligible).map(\.id))
        #endif
    }

    // Writes follow the native display route. An ordinal-only tool such as ddcctl
    // can resolve the same index to another monitor after discovery or hotplug.
    func setBrightness(_ value: Int, display: DisplayInfo) throws {
        #if arch(arm64)
        try arm64.setBrightness(value, display: display)
        #else
        try native.setBrightness(value, display: display)
        #endif
    }

    func setContrast(_ value: Int, display: DisplayInfo) throws {
        #if arch(arm64)
        try arm64.setContrast(value, display: display)
        #else
        try native.setContrast(value, display: display)
        #endif
    }

    func setVolume(_ value: Int, display: DisplayInfo) throws {
        #if arch(arm64)
        try arm64.setVolume(value, display: display)
        #else
        try native.setVolume(value, display: display)
        #endif
    }
}
