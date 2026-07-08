import SwiftUI

/// The search bar's EDITING core, re-hosted on local bindings — for editing a
/// saved query definition (a workflow's condition) anywhere outside the bar,
/// with the full vocabulary: the autocomplete dropdown (fields, contacts,
/// tags, `is:` sugar — SearchSuggestionEngine, the same brains), live result
/// counts per suggestion, the browse-filters button, the before:/after:
/// calendar, Enter/space chip promotion, and the two-step backspace chip walk.
///
/// This exists so panes don't rebuild the bar's interaction glue ad hoc; the
/// bar itself still runs its own copy wired to the global search state —
/// migrating it onto this component is deliberate follow-up work, not a
/// side-effect of a settings feature (the bar is the app's most regression-
/// prone surface).
struct SearchConditionEditor: View {
    @EnvironmentObject var state: AppState
    @Binding var chips: [SearchChip]
    @Binding var text: String
    @Binding var groupOps: [String: String]
    var placeholder = "from:*@school.org is:unread"

    @State private var suggestions: [SearchSuggestion] = []
    @State private var counts: [String: Int] = [:]
    @State private var highlighted = 0
    @State private var armedChip: UUID?
    @State private var fieldHeight: CGFloat = 0
    @FocusState private var focused: Bool

    var body: some View {
        // Field ABOVE the chips, the search bar's own order (bar on top,
        // chip strip below).
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                field
                HoverIconButton(size: CGSize(width: 22, height: 22), action: browseFilters) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .help("Browse filters")
            }
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { fieldHeight = g.size.height }
                    .onChange(of: g.size.height) { fieldHeight = $0 }
            })
            // The dropdown hangs below the field, floating over whatever the
            // pane puts underneath — the bar's own overlay discipline. The
            // HOST must not clip or restack it (no Form rows above; see
            // WorkflowsSettings' section cards).
            .overlay(alignment: .topLeading) {
                if focused, !suggestions.isEmpty || contactsPending || dateFieldWanted != nil {
                    dropdown.offset(y: fieldHeight + 4)
                }
            }
            .zIndex(10)
            if !chips.isEmpty {
                WorkflowChipsStrip(chips: $chips, groupOps: $groupOps, armedID: armedChip)
            }
        }
        .zIndex(10)
    }

    private var field: some View {
        TextField(chips.isEmpty ? placeholder : "More terms…", text: $text)
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: .infinity)
            .focused($focused)
            .onChange(of: text) { recompute()
                if !text.isEmpty { armedChip = nil } }   // typing disarms
            .onChange(of: focused) { _, f in f ? recompute() : (suggestions = [])
                if !f { armedChip = nil } }
            .onChange(of: state.contacts.count) { recompute() }
            .onChange(of: state.knownTags) { recompute() }
            .onKeyPress(.downArrow) {
                guard !suggestions.isEmpty else { return .ignored }
                highlighted = min(highlighted + 1, suggestions.count - 1); return .handled
            }
            .onKeyPress(.upArrow) {
                guard !suggestions.isEmpty else { return .ignored }
                highlighted = max(highlighted - 1, 0); return .handled
            }
            .onKeyPress(.return) {
                if !suggestions.isEmpty, suggestions.indices.contains(highlighted) {
                    accept(suggestions[highlighted]); return .handled
                }
                return promoteTrailingToken() ? .handled : .ignored
            }
            .onKeyPress(.space) { promoteTrailingToken() ? .handled : .ignored }
            .onKeyPress(.escape) {
                guard !suggestions.isEmpty else { return .ignored }
                suggestions = []; return .handled
            }
            .onKeyPress(.delete) {
                guard text.isEmpty, !chips.isEmpty else { return .ignored }
                if let armed = armedChip, let chip = chips.first(where: { $0.id == armed }) {
                    chips.removeAll { $0.id == chip.id }
                    armedChip = nil
                } else {
                    armedChip = chips.last?.id
                }
                return .handled
            }
    }

    private var contactsPending: Bool {
        state.contacts.isEmpty && SearchSuggestionEngine.wantsContacts(text)
    }

    private var dateFieldWanted: (field: String, negated: Bool)? {
        SearchSuggestionEngine.dateField(of: text)
    }

    private var dropdown: some View {
        VStack(spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                SearchSuggestionRow(suggestion: suggestion, count: counts[suggestion.id],
                                    highlighted: index == highlighted) {
                    accept(suggestion)
                } onHover: { hovering in if hovering { highlighted = index } }
            }
            if suggestions.isEmpty, contactsPending {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading contacts — first scan of the mailbox takes a minute…")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }
            if let dateField = dateFieldWanted {
                if !suggestions.isEmpty { Divider().padding(.vertical, 2) }
                CalendarMonthView { day in acceptDate(day, for: dateField) }
                    .padding(.horizontal, 6).padding(.vertical, 4)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(.quaternary))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .frame(width: 360, alignment: .leading)
        // Live counts per suggestion, evaluated against THIS definition (the
        // staged chips + typed head), not the global search — the number
        // answers "what would this workflow match", the bar's own discipline
        // (debounce, cancel on reshuffle).
        .task(id: suggestions.map(\.id).joined(separator: "|")) {
            counts = [:]
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            for suggestion in suggestions {
                guard !Task.isCancelled else { break }
                guard case .addChip(let chip) = suggestion.action else { continue }
                guard let n = await state.count(accepting: chip, chips: chips,
                                                text: text, groupOps: groupOps) else { continue }
                counts[suggestion.id] = n
            }
        }
    }

    // MARK: - Logic (the bar's, on local bindings)

    private func browseFilters() {
        guard suggestions.isEmpty else { suggestions = []; return }
        focused = true
        suggestions = SearchSuggestionEngine.suggest(text: text + " ",
                                                     contacts: state.contacts,
                                                     tags: state.knownTags)
        highlighted = 0
    }

    private func recompute() {
        guard focused else { return }
        suggestions = SearchSuggestionEngine.suggest(text: text,
                                                     contacts: state.contacts,
                                                     tags: state.knownTags)
        highlighted = 0
    }

    private func promoteTrailingToken() -> Bool {
        let token = SearchSuggestionEngine.lastToken(of: text)
        guard let chip = SearchSuggestionEngine.chip(fromToken: token) else { return false }
        text = SearchSuggestionEngine.head(of: text).trimmingCharacters(in: .whitespaces)
        addChip(chip)
        return true
    }

    private func accept(_ suggestion: SearchSuggestion) {
        let head = SearchSuggestionEngine.head(of: text)
        switch suggestion.action {
        case .insertText(let insert):
            text = head + insert
        case .addChip(let chip):
            text = head.trimmingCharacters(in: .whitespaces)
            addChip(chip)
        }
    }

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    private func acceptDate(_ day: Date, for dateField: (field: String, negated: Bool)) {
        text = SearchSuggestionEngine.head(of: text).trimmingCharacters(in: .whitespaces)
        addChip(SearchChip(field: dateField.field,
                           value: Self.dayFormat.string(from: day),
                           negated: dateField.negated))
    }

    /// Same merge rule as `AppState.addSearchChip`: an identical chip
    /// (field + case-insensitive value + polarity) never duplicates.
    private func addChip(_ chip: SearchChip) {
        if chips.contains(where: {
            $0.field == chip.field && $0.negated == chip.negated
                && $0.value.caseInsensitiveCompare(chip.value) == .orderedSame
        }) { return }
        chips.append(chip)
    }
}
