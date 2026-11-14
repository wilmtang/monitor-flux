// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import AppKit
import CoreGraphics
import SwiftUI

/// Developer-facing state dump: everything the app knows about its environment, permissions,
/// color pipeline, DDC path, and each display — plus a one-click plaintext report for bug
/// reports. Values come straight from live store state; nothing here writes hardware except
/// the explicit reset button.
struct DiagnosticsView: View {
    @EnvironmentObject private var store: AppStore
    @State private var copiedReport = false
    @State private var resetMessage: String?
    @State private var showResetConfirmation = false

    private var report: DiagnosticsReport { DiagnosticsReport(store: store) }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                appSection
                colorSection.id("color")
                ddcSection.id("ddc")
                ForEach(store.orderedDisplays) { display in
                    displaySection(display)
                }
                actionsSection
                resetSection
            }
            .formStyle(.grouped)
            .navigationTitle("Diagnostics")
            .onAppear { scrollToLaunchTarget(using: proxy) }
        }
    }

    /// Screenshot-only framing (`MONITORFLUX_SCROLL_TO=color|ddc`) for below-the-fold rows.
    private func scrollToLaunchTarget(using proxy: ScrollViewProxy) {
        guard let anchor = ProcessInfo.processInfo.environment["MONITORFLUX_SCROLL_TO"],
              ["color", "ddc"].contains(anchor)
        else { return }
        for delay in [0.4, 0.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                proxy.scrollTo(anchor, anchor: .top)
            }
        }
    }

    // MARK: - Sections

    private var appSection: some View {
        Section("App") {
            LabeledContent("Version", value: AppInfo.version)
            if let commit = AppInfo.commit {
                LabeledContent("Commit") {
                    Text(commit)
                        .zoomFont(.caption, design: .monospaced)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 220, alignment: .trailing)
                }
            }
            if let buildDate = AppInfo.buildDate {
                LabeledContent("Built", value: buildDate)
            }
            LabeledContent("macOS", value: ProcessInfo.processInfo.operatingSystemVersionString)
            LabeledContent("Safe mode", value: store.safeMode ? "On — no hardware writes" : "Off")
            LabeledContent("Accessibility", value: store.accessibilityTrusted ? "Granted" : "Not granted")
            LabeledContent("Keyboard control", value: store.keyboardStatus)
            LabeledContent("Location access", value: store.locationStatus)
            LabeledContent("Login item", value: store.loginItemMessage)
            if !store.hotkeyConflicts.isEmpty {
                LabeledContent(
                    "Shortcut conflicts",
                    value: store.hotkeyConflicts.map(\.label).sorted().joined(separator: ", ")
                )
            }
        }
    }

    private var colorSection: some View {
        Section("Color Pipeline") {
            LabeledContent("Mode", value: store.preferences.colorMode.label)
            LabeledContent("Schedule from", value: store.preferences.scheduleSource.label)
            LabeledContent("Current", value: store.currentTemperature.map(KelvinFormatting.label(for:)) ?? "Off")
            LabeledContent("Gamma status", value: store.colorMessage)
            LabeledContent(
                "Preview",
                value: store.schedulePreviewMinute.map { "Scrubbing \(MinuteFormatting.label(for: $0))" } ?? "None"
            )
            if let times = store.solarTimes {
                LabeledContent("Sunrise today", value: report.solarLabel(times.sunriseMinutes))
                LabeledContent("Sunset today", value: report.solarLabel(times.sunsetMinutes))
            }
            LabeledContent(
                "Gamma conflict",
                value: report.gammaConflictSummary
            )
        }
    }

    private var ddcSection: some View {
        Section("DDC") {
            LabeledContent("Backend", value: store.ddcStatus.toolName)
            LabeledContent("Fallback path", value: store.ddcStatus.toolPath ?? "None")
            LabeledContent("Last status", value: store.ddcMessage)
        }
    }

    private func displaySection(_ display: DisplayInfo) -> some View {
        let preferences = store.displayPreferences(for: display)
        let bounds = CGDisplayBounds(display.id)
        return Section(display.name) {
            LabeledContent("Kind", value: report.displayKind(display))
            LabeledContent("Resolution", value: display.frameDescription)
            LabeledContent("Position", value: "(\(Int(bounds.origin.x)), \(Int(bounds.origin.y)))")
            LabeledContent("Display ID") {
                Text(String(display.id)).monospacedDigit()
            }
            LabeledContent("Identity key") {
                Text(display.persistentID)
                    .zoomFont(.caption, design: .monospaced)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260, alignment: .trailing)
            }
            if let master = display.mirrorMaster {
                LabeledContent("Mirrors", value: "Display \(master)")
            }
            if display.isBuiltIn {
                LabeledContent(
                    "Native backlight",
                    value: store.canUseNativeBrightness(display)
                        ? "\(Int((store.nativeBrightnessValue(for: display) * 100).rounded()))%"
                        : "Not available"
                )
            } else {
                LabeledContent("DDC", value: store.canUseDDC(for: display) ? "Capable" : "Not available")
                LabeledContent("Speakers", value: store.displayHasDetectedAudio(display) ? "Detected" : "None detected")
                LabeledContent(
                    "Hardware settings",
                    value: "Brightness \(preferences.hardwareBrightness)% · Contrast \(preferences.hardwareContrast)% · Volume \(preferences.hardwareVolume)%"
                )
            }
            LabeledContent("Dimming", value: report.dimmingLabel(display, preferences))
            LabeledContent("Warmth opt-in", value: preferences.colorEnabled ? "On" : "Off")
            LabeledContent("Scheduled", value: report.scheduledControlsLabel(display, preferences))
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                copyReport()
            } label: {
                Label(copiedReport ? "Copied" : "Copy Diagnostics Report", systemImage: copiedReport ? "checkmark" : "doc.on.doc")
            }
            .settingsPushButton()
            Text("Copies everything on this screen as plain text — paste it into a bug report.")
                .zoomFont(.caption)
                .foregroundStyle(.secondary)

            // Same action as the Schedule pane's button, so it carries the same plain-language
            // label — "gamma" belongs in the ⓘ tooltips, not on a control.
            Button {
                store.disableColorAndRestore()
            } label: {
                Label("Turn off warmth & reset colors", systemImage: "arrow.uturn.backward.circle")
            }
            .settingsPushButton()
        }
    }

    private var resetSection: some View {
        Section("Reset") {
            Button(role: .destructive) {
                showResetConfirmation = true
            } label: {
                Label("Reset All Settings…", systemImage: "arrow.counterclockwise")
            }
            .settingsPushButton()
            .confirmationDialog(
                "Reset all settings to defaults?",
                isPresented: $showResetConfirmation,
                titleVisibility: .visible
            ) {
                Button("Reset All Settings", role: .destructive) {
                    store.resetAllSettingsToDefaults()
                    resetMessage = "All settings were reset to their defaults."
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This restores every setting — warmth schedule, per-display brightness/contrast/color, keyboard shortcuts, and general options — to how they were on a fresh install. It can't be undone.")
            }
            Text(resetMessage ?? "Restores every setting to its default (a clean slate). Warmth and DDC are re-applied immediately; there's no undo.")
                .zoomFont(.caption)
                .foregroundStyle(resetMessage == nil ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Report

    private func copyReport() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report.text(), forType: .string)
        copiedReport = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedReport = false
        }
    }
}

/// The Diagnostics pane's labels and its copied plain-text report, built from the store alone so
/// the pane and the report share every string and the report text is unit-testable.
@MainActor
struct DiagnosticsReport {
    let store: AppStore

    // MARK: - Formatting

    func solarLabel(_ minutes: Int?) -> String {
        minutes.map(MinuteFormatting.label(for:)) ?? "—"
    }

    func displayKind(_ display: DisplayInfo) -> String {
        display.isVirtual ? "\(display.kindLabel) · AirPlay/virtual" : display.kindLabel
    }

    /// One line summarizing how this display dims: the mode plus both live components,
    /// e.g. "Automatic · DDC 70% · software 100%".
    func dimmingLabel(_ display: DisplayInfo, _ preferences: DisplayPreferences) -> String {
        if display.isVirtual {
            return "Software (overlay) · \(min(100, preferences.gammaBrightness))%"
        }
        let hardware: String = if display.isBuiltIn {
            store.canUseNativeBrightness(display)
                ? "backlight \(Int((store.nativeBrightnessValue(for: display) * 100).rounded()))%"
                : "no backlight API"
        } else {
            "DDC \(preferences.hardwareBrightness)%"
        }
        return "\(store.dimmingMode(for: display).label) · \(hardware) · software \(preferences.gammaBrightness)%"
    }

    /// What the schedule actually governs here. Read through the store's
    /// `isBrightnessScheduled`/`isContrastScheduled` — the same predicates the planner uses — not
    /// the raw preference flags, so this pane can't claim a control is scheduled when it's
    /// excluded (the macOS-managed built-in backlight, or contrast with no DDC path). A flag
    /// that's on but inert is called out rather than hidden: that's exactly the kind of
    /// "why isn't this doing anything" a bug report needs.
    func scheduledControlsLabel(_ display: DisplayInfo, _ preferences: DisplayPreferences) -> String {
        var scheduled: [String] = []
        if store.isBrightnessScheduled(display) {
            scheduled.append("brightness \(preferences.dayBrightness)→\(preferences.nightBrightness)%")
        } else if preferences.scheduleBrightness {
            scheduled.append("brightness on, not applied (macOS owns the built-in backlight)")
        }
        if store.isContrastScheduled(display) {
            scheduled.append("contrast \(preferences.dayContrast)→\(preferences.nightContrast)%")
        } else if preferences.scheduleContrast {
            scheduled.append("contrast on, not applied (no DDC path)")
        }
        return scheduled.isEmpty ? "Nothing" : scheduled.joined(separator: " · ")
    }

    var gammaConflictSummary: String {
        GammaConflictApp.diagnosticsSummary(detected: store.gammaConflictDetected, apps: store.gammaConflictApps)
    }

    /// The whole pane as plain text, mirroring the rows above so the report and the screen
    /// can't drift apart in structure.
    func text() -> String {
        var lines: [String] = []
        lines.append("MonitorFlux Diagnostics")
        lines.append("Version: \(AppInfo.version)")
        if let commit = AppInfo.commit {
            lines.append("Commit: \(commit)")
        }
        if let buildDate = AppInfo.buildDate {
            lines.append("Built: \(buildDate)")
        }
        lines.append("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("Safe mode: \(store.safeMode ? "on" : "off")")
        lines.append("Accessibility: \(store.accessibilityTrusted ? "granted" : "not granted")")
        lines.append("Keyboard control: \(store.keyboardStatus)")
        lines.append("Location access: \(store.locationStatus)")
        lines.append("Login item: \(store.loginItemMessage)")
        if !store.hotkeyConflicts.isEmpty {
            lines.append("Shortcut conflicts: \(store.hotkeyConflicts.map(\.label).sorted().joined(separator: ", "))")
        }

        lines.append("")
        lines.append("Color pipeline")
        lines.append("Mode: \(store.preferences.colorMode.label)")
        lines.append("Schedule from: \(store.preferences.scheduleSource.label)")
        lines.append("Current: \(store.currentTemperature.map(KelvinFormatting.label(for:)) ?? "Off")")
        lines.append("Gamma status: \(store.colorMessage)")
        if let minute = store.schedulePreviewMinute {
            lines.append("Preview: scrubbing \(MinuteFormatting.label(for: minute))")
        }
        if let times = store.solarTimes {
            lines.append("Sunrise today: \(solarLabel(times.sunriseMinutes))")
            lines.append("Sunset today: \(solarLabel(times.sunsetMinutes))")
        }
        lines.append("Gamma conflict: \(gammaConflictSummary)")

        lines.append("")
        lines.append("DDC")
        lines.append("Backend: \(store.ddcStatus.toolName)")
        lines.append("Fallback path: \(store.ddcStatus.toolPath ?? "none")")
        lines.append("Last status: \(store.ddcMessage)")

        for display in store.orderedDisplays {
            let preferences = store.displayPreferences(for: display)
            let bounds = CGDisplayBounds(display.id)
            lines.append("")
            lines.append("Display: \(display.name)")
            lines.append("Kind: \(displayKind(display))")
            lines.append("Resolution: \(display.frameDescription) at (\(Int(bounds.origin.x)), \(Int(bounds.origin.y)))")
            lines.append("Display ID: \(display.id)")
            lines.append("Identity key: \(display.persistentID)")
            if let master = display.mirrorMaster {
                lines.append("Mirrors: display \(master)")
            }
            if display.isBuiltIn {
                let backlight = store.canUseNativeBrightness(display)
                    ? "\(Int((store.nativeBrightnessValue(for: display) * 100).rounded()))%"
                    : "not available"
                lines.append("Native backlight: \(backlight)")
            } else {
                lines.append("DDC: \(store.canUseDDC(for: display) ? "capable" : "not available")")
                lines.append("Speakers: \(store.displayHasDetectedAudio(display) ? "detected" : "none detected")")
                lines.append("Hardware: brightness \(preferences.hardwareBrightness)%, contrast \(preferences.hardwareContrast)%, volume \(preferences.hardwareVolume)%")
            }
            lines.append("Dimming: \(dimmingLabel(display, preferences))")
            lines.append("Warmth opt-in: \(preferences.colorEnabled ? "on" : "off")")
            lines.append("Scheduled: \(scheduledControlsLabel(display, preferences))")
        }
        return lines.joined(separator: "\n")
    }
}
