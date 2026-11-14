// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import Foundation
import SwiftUI

/// The time markers shared by the warmth curve and the per-display hardware charts: the live
/// "now" line, and — while a preview is scrubbed — a faint reference at the real current time
/// plus the prominent marker at the previewed minute. Driven by `TimelineView(.everyMinute)`, the
/// laziest cadence that keeps the position at the schedule's one-minute resolution. Sits above
/// the curve, below the handles.
///
/// The prominent marker is the preview control: drag it, or — once it has keyboard focus — step
/// it a quarter hour with the arrow keys and press Escape to reset; VoiceOver gets the same as an
/// adjustable "Preview time" with a Reset action. What a preview *does* stays with the caller:
/// `onPreview` decides whether scrubbing adopts warmth's clock mode, and `onReset` ends it.
struct SchedulePreviewMarkers: View {
    let size: CGSize
    /// The minute being previewed, or `nil` while showing now.
    let previewMinute: Int?
    let onPreview: (Int) -> Void
    let onReset: () -> Void

    var body: some View {
        TimelineView(.everyMinute) { context in
            let nowMinute = Self.minuteOfDay(from: context.date)
            ZStack {
                // A faint marker at the real "now" while the preview is held elsewhere, so the
                // user keeps a sense of the actual clock. Decorative: the active marker's value
                // already says whether it's now or a preview.
                if previewMinute != nil {
                    visual(at: nowMinute, prominent: false)
                        .frame(width: 7, height: size.height)
                        .position(x: x(for: nowMinute), y: size.height / 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                activeMarker(at: previewMinute ?? nowMinute)
            }
        }
    }

    /// The live now, or the scrubbed preview. Always draggable.
    private func activeMarker(at minute: Int) -> some View {
        let isPreviewing = previewMinute != nil
        // A wide invisible grab strip around the thin line so it's easy to catch. `.position`
        // reports the drag location in the chart's space (not the moving strip's), so the marker
        // tracks the cursor without feeding back on itself.
        return visual(at: minute, prominent: true)
            .frame(width: 26, height: size.height)
            .contentShape(Rectangle())
            // Focusable like a native slider: reachable with keyboard navigation, without taking
            // focus (and a ring) on every mouse drag.
            .focusable(interactions: .activate)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                let forward = press.key == .rightArrow || press.key == .upArrow
                onPreview(SchedulePreviewStep.stepped(from: minute, forward: forward))
                return .handled
            }
            .onKeyPress(.escape) {
                guard isPreviewing else { return .ignored }
                onReset()
                return .handled
            }
            .position(x: x(for: minute), y: size.height / 2)
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        guard size.width > 0 else { return }
                        let dragged = Int((value.location.x / size.width * 1440).rounded())
                            .clamped(to: ControlRanges.minuteOfDay)
                        onPreview(dragged)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel(SchedulePreviewStep.accessibilityLabel)
            .accessibilityValue(SchedulePreviewStep.accessibilityValue(minute: minute, isPreviewing: isPreviewing))
            .accessibilityHint(SchedulePreviewStep.accessibilityHint)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    onPreview(SchedulePreviewStep.stepped(from: minute, forward: true))
                case .decrement:
                    onPreview(SchedulePreviewStep.stepped(from: minute, forward: false))
                @unknown default:
                    break
                }
            }
            .accessibilityActions {
                if isPreviewing {
                    Button(SchedulePreviewStep.resetActionName, action: onReset)
                }
            }
    }

    private func visual(at minute: Int, prominent: Bool) -> some View {
        ZStack {
            Capsule()
                .fill(.white.opacity(prominent ? 0.9 : 0.3))
                .frame(width: prominent ? 2 : 1.5, height: size.height)
                .shadow(color: .white.opacity(prominent ? 0.4 : 0), radius: 3)
            Circle()
                .fill(.white.opacity(prominent ? 1 : 0.45))
                .frame(width: 7, height: 7)
                .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                .offset(y: -size.height / 2)
        }
    }

    private func x(for minute: Int) -> CGFloat {
        CGFloat(minute) / 1440.0 * size.width
    }

    private static func minuteOfDay(from date: Date) -> Int {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }
}
