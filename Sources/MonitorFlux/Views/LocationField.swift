// SPDX-License-Identifier: AGPL-3.0-or-later
// Copyright (C) 2026 wilmtang. Part of MonitorFlux, free software under the GNU
// Affero General Public License v3.0 or later. See LICENSE. No warranty.

import SwiftUI

/// The Follow-sunset "Location" row. Resolved state: the place name — or the raw coordinates
/// when no name is known — plus a Change button. Editing state: one search field over the
/// offline place index with up to five inline suggestion rows; the field understands a city
/// prefix ("seatt"), a 5-digit US ZIP, or raw coordinates ("47.61, -122.33"), which is what
/// replaced the two bare latitude/longitude fields. Up/Down move the highlighted suggestion (the
/// top one to start), Return accepts it, Esc cancels.
///
/// Search state (query, suggestions) is view-local; the store is touched exactly once, when a
/// result is picked (`applyPlace`) — never per keystroke.
struct LocationField: View {
    @EnvironmentObject private var store: AppStore
    @State private var isEditing: Bool
    @State private var query: String
    @State private var suggestions: [Place] = []
    /// The suggestion Return picks (`SuggestionHighlight`); nil while there are none.
    @State private var highlighted: Int?
    /// Loaded lazily on first edit; nil until then (suggestion rows just don't appear yet).
    @State private var index: PlaceIndex?
    @FocusState private var fieldFocused: Bool

    init() {
        // Verification hook: `MONITORFLUX_LOCATION_QUERY=seat` opens the row in its editing
        // state pre-filled, so a screenshot run can capture the suggestion list without
        // scripting focus and keystrokes.
        let seeded = ProcessInfo.processInfo.environment["MONITORFLUX_LOCATION_QUERY"]
        _isEditing = State(initialValue: seeded != nil)
        _query = State(initialValue: seeded ?? "")
    }

    var body: some View {
        if isEditing {
            editor
        } else {
            LabeledContent("Location") {
                HStack(spacing: 10) {
                    Text(store.preferences.locationDisplayLabel)
                        .foregroundStyle(.secondary)
                    Button("Change…") {
                        beginEditing()
                    }
                    .settingsPushButton()
                }
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Location", text: $query, prompt: Text("City or ZIP"))
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit(acceptHighlightedSuggestion)
                    // Only while there are rows to move through; otherwise the keys keep their
                    // ordinary text-field meaning.
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        guard !suggestions.isEmpty else { return .ignored }
                        highlighted = SuggestionHighlight.moved(
                            highlighted,
                            by: press.key == .upArrow ? -1 : 1,
                            count: suggestions.count
                        )
                        return .handled
                    }
                Button("Cancel") {
                    endEditing()
                }
                .settingsPushButton()
            }

            ForEach(Array(suggestions.enumerated()), id: \.offset) { offset, place in
                let isHighlighted = offset == highlighted
                Button {
                    pick(place)
                } label: {
                    HStack {
                        // Tinted on the Text itself: .plain buttons flatten a foreground
                        // style set on the button, and gray rows don't read as clickable.
                        Text(suggestionLabel(for: place))
                            .zoomFont(.callout)
                            .foregroundStyle(Color.accentColor)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    // The row Return picks, so arrowing through the list shows where it is.
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color.accentColor.opacity(isHighlighted ? 0.15 : 0))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isHighlighted ? .isSelected : [])
            }

            if suggestions.isEmpty, !query.trimmingCharacters(in: .whitespaces).isEmpty, index != nil {
                Text("No matches. Try a larger nearby city, a US ZIP, or coordinates like 47.61, -122.33.")
                    .zoomFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onExitCommand {
            endEditing()
        }
        .task {
            index = await store.loadedPlaceIndex()
            refreshSuggestions()
        }
        .onChange(of: query) {
            refreshSuggestions()
        }
    }

    /// Coordinates get an action verb — they're a command ("use this spot"), not a found place.
    private func suggestionLabel(for place: Place) -> String {
        place.countryCode.isEmpty && place.zip == nil
            ? "Use \(place.name)"
            : place.qualifiedName
    }

    private func beginEditing() {
        query = ""
        suggestions = []
        highlighted = nil
        isEditing = true
        // The field mounts on this render pass; focus lands next turn of the run loop.
        DispatchQueue.main.async {
            fieldFocused = true
        }
    }

    private func endEditing() {
        isEditing = false
        query = ""
        suggestions = []
        highlighted = nil
    }

    private func refreshSuggestions() {
        suggestions = index?.search(query) ?? []
        highlighted = SuggestionHighlight.reset(count: suggestions.count)
    }

    private func acceptHighlightedSuggestion() {
        guard let row = SuggestionHighlight.clamped(highlighted, count: suggestions.count) else {
            return
        }
        pick(suggestions[row])
    }

    private func pick(_ place: Place) {
        store.applyPlace(place)
        endEditing()
    }
}
