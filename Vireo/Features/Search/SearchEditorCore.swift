import SwiftUI

/// What a host's chrome gets to place: the glue-equipped text field, plus the
/// two dropdown actions chrome buttons need. The field arrives bare — hosts
/// apply their own style/layout modifiers (plain vs rounded border, width
/// rules), which propagate through the type-erased wrapper.
struct SearchEditorProxy {
    let field: AnyView
    /// The slider button's action: focus the field and open the next-token
    /// filter menu — explicit browsing. A second press (menu open) closes it.
    let browseFilters: () -> Void
    /// Close the dropdown without touching the text (the bar's ⨯ button).
    let dismissSuggestions: () -> Void
}

/// THE search editing core, hosted by both the search bar and the workflow
/// condition editor so the interaction glue exists exactly once (the 0.0.36
/// follow-up — WORKFLOWS.md §10): the autocomplete dropdown (fields,
/// contacts, index tags, `is:` sugar — SearchSuggestionEngine, the shared
/// brains) with unified keyboard+hover highlight, live per-suggestion result
/// counts, Enter/space chip promotion, the two-step backspace chip walk, and
/// the before:/after: calendar (CalendarMonthView).
///
/// Hosts differ only in chrome and in where the definition lives — the bar
/// wires the closures to global search state (AppState + SearchFieldModel),
/// the condition editor to its local bindings. The dropdown overlays the
/// host's chrome (topLeading, just below it), so a host's container must not
/// clip or restack it — no grouped-Form rows above (see WorkflowsSettings'
/// hand-built section cards + zIndex).
struct SearchEditorCore<Chrome: View>: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var contactStore: ContactStore

    /// The definition under edit, host-owned.
    @Binding var text: String
    var chips: [SearchChip]
    /// The chip armed for two-step backspace deletion (the host's strip
    /// renders it ringed). Any typing disarms it.
    @Binding var armedChip: UUID?

    var placeholder: String
    var accessibilityID: String = ""
    /// Chip acceptance — the bar merges into `AppState.searchChips`, the
    /// condition editor dedups into its local binding.
    var addChip: (SearchChip) -> Void
    /// Second-backspace removal. The host also clears its armed marker here
    /// (the bar's `removeSearchChip` does it; the editor nils its local).
    var removeChip: (SearchChip) -> Void
    /// Deliberate acceptance (click/Enter, not a keystroke) — the bar applies
    /// the query NOW instead of waiting out the typing debounce. Hosts that
    /// only stage text (the condition editor) leave it a no-op.
    var commitText: () -> Void = {}
    /// Live result count for one suggestion — each host counts against its
    /// own context: the bar's live search (`AppState.count(accepting:)`) vs
    /// the editor's staged definition (`count(accepting:chips:text:groupOps:)`).
    var count: (SearchChip) async -> Int?
    @ViewBuilder var chrome: (SearchEditorProxy) -> Chrome

    @State private var suggestions: [SearchSuggestion] = []
    @State private var counts: [String: Int] = [:]   // suggestion id → live result count
    @State private var highlighted = 0
    @State private var anchorHeight: CGFloat = 0
    @FocusState private var focused: Bool
    // Debounced suggestion recompute (see `scheduleRecompute`): the keystroke
    // itself does zero suggestion work; this task carries it after a beat.
    @State private var recomputeTask: Task<Void, Never>?
    @State private var recomputePending = false

    var body: some View {
        chrome(SearchEditorProxy(field: AnyView(field),
                                 browseFilters: browseFilters,
                                 dismissSuggestions: { suggestions = [] }))
            // Measure the chrome so the dropdown floats just below it, over
            // whatever the host puts underneath.
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { anchorHeight = g.size.height }
                    .onChange(of: g.size.height) { anchorHeight = $0 }
            })
            .overlay(alignment: .topLeading) {
                if focused, !suggestions.isEmpty || contactsPending || dateFieldWanted != nil {
                    dropdown.offset(y: anchorHeight + 4)
                }
            }
    }

    // MARK: - Field (the editing glue)

    /// ↑/↓ + Return accept, Esc dismisses; keyboard highlight and mouse hover
    /// share one index (the RecipientTokenField pattern). Selecting a value
    /// creates a chip; selecting a field completes the text so typing
    /// continues into the value.
    private var field: some View {
        TextField(placeholder, text: $text)
            .accessibilityIdentifier(accessibilityID)
            .focused($focused)
            // THE TYPING-LATENCY INVARIANT (the recurring "characters lag in
            // the search field" regression): a keystroke pays for NOTHING but
            // its own echo. Suggestions recompute after a short cancellable
            // pause; the disarm publishes only when a chip is actually armed —
            // in the bar `armedChip` is AppState's `selectedSearchChip`, and a
            // @Published assignment fires objectWillChange even when nil
            // overwrites nil, which invalidated the WHOLE window (sidebar,
            // list, reader) on every character — the exact failure
            // SearchFieldModel was built to prevent, defeated one line
            // downstream of it.
            .onChange(of: text) { scheduleRecompute()
                if !text.isEmpty, armedChip != nil { armedChip = nil } }   // typing disarms
            .onChange(of: focused) { _, f in
                if f { recompute() } else { cancelPendingRecompute(); suggestions = [] }
                if !f, armedChip != nil { armedChip = nil } }
            // Contacts/tags load async at startup — typing "from:lake" in the
            // first seconds otherwise computed sender suggestions against an
            // EMPTY contact list and the dropdown stayed blank until the next
            // keystroke. Recompute when the data lands (debounced — the
            // contact indexer publishes in bursts).
            .onChange(of: contactStore.contacts.count) { scheduleRecompute() }
            .onChange(of: state.knownTags) { scheduleRecompute() }
            .onKeyPress(.downArrow) {
                flushPendingRecompute()
                guard !suggestions.isEmpty else { return .ignored }
                highlighted = min(highlighted + 1, suggestions.count - 1); return .handled
            }
            .onKeyPress(.upArrow) {
                flushPendingRecompute()
                guard !suggestions.isEmpty else { return .ignored }
                highlighted = max(highlighted - 1, 0); return .handled
            }
            .onKeyPress(.return) {
                // Acting on `suggestions` one keystroke stale would accept the
                // wrong row — flush the pending recompute first.
                flushPendingRecompute()
                if !suggestions.isEmpty, suggestions.indices.contains(highlighted) {
                    accept(suggestions[highlighted]); return .handled
                }
                return promoteTrailingToken() ? .handled : .ignored
            }
            // A space right after a complete field:value promotes it to a chip —
            // the token visibly "becomes a pill" as you keep typing.
            .onKeyPress(.space) { promoteTrailingToken() ? .handled : .ignored }
            .onKeyPress(.escape) {
                guard !suggestions.isEmpty || recomputePending else { return .ignored }
                cancelPendingRecompute()   // or the dropdown pops back a beat after Esc
                suggestions = []; return .handled
            }
            // Backspace on an empty field walks the chips, two-step like compose's
            // recipient pills: first press arms the last chip (ringed in the strip),
            // second press removes it.
            .onKeyPress(.delete) {
                guard text.isEmpty, !chips.isEmpty else { return .ignored }
                let step = SearchEditing.backspaceStep(chips: chips, armed: armedChip)
                if let chip = step.remove {
                    removeChip(chip)
                } else {
                    armedChip = step.arm
                }
                return .handled
            }
    }

    // MARK: - Dropdown

    /// The user typed from:/to: but the contact list hasn't been built yet
    /// (first-ever launch — later launches warm-start from the disk cache).
    private var contactsPending: Bool {
        contactStore.contacts.isEmpty && SearchSuggestionEngine.wantsContacts(text)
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
            // before:/after: → a real calendar below the presets; picking a day
            // commits the chip (before:2026-01-04 style). Our own month grid —
            // the AppKit graphical DatePicker has a fixed tiny intrinsic size and
            // can't fill the dropdown.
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
        // Live result counts, one notmuch count per row (via the host's `count`
        // closure, so each host answers in its own context). Keyed on the
        // suggestion set: a new set cancels the in-flight pass — and count
        // subprocesses are terminate-on-cancel (NotmuchClient), so an abandoned
        // pass stops costing anything. The debounce waits for a real typing
        // pause: typing after `from:` reshuffles the sender suggestions on
        // every letter, and each pass is up to ~10 regex counts against the
        // whole index. AppState memoizes the answers (SuggestionCountCache),
        // so a set that settles back to already-priced rows costs nothing.
        .task(id: suggestions.map(\.id).joined(separator: "|")) {
            // Carry last-known counts for rows that survived the reshuffle —
            // stale decoration beats a blank flash; fresh values overwrite
            // below. (Counts NEVER gate the dropdown or the keystroke.)
            counts = SearchEditing.prunedCounts(counts, keeping: suggestions.map(\.id))
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            for suggestion in suggestions {
                guard !Task.isCancelled else { break }
                guard case .addChip(let chip) = suggestion.action else { continue }
                guard let n = await count(chip) else { continue }
                counts[suggestion.id] = n
            }
        }
    }

    // MARK: - Logic

    private func browseFilters() {
        cancelPendingRecompute()   // an explicit menu must not be clobbered a beat later
        guard suggestions.isEmpty else { suggestions = []; return }
        focused = true
        suggestions = SearchSuggestionEngine.suggest(text: text + " ",
                                                     contacts: contactStore.contacts,
                                                     tags: state.knownTags)
        highlighted = 0
    }

    /// Defer `recompute()` past the keystroke (cancellable — the next
    /// keystroke replaces it), so echoing the character is the only
    /// synchronous work typing ever does here.
    private func scheduleRecompute() {
        recomputePending = true
        recomputeTask?.cancel()
        recomputeTask = Task { @MainActor in
            try? await Task.sleep(for: SearchEditing.recomputeDelay)
            guard !Task.isCancelled else { return }
            recompute()
        }
    }

    /// Run a pending recompute NOW — for keyboard paths that act on
    /// `suggestions` and must not see a list one keystroke stale.
    private func flushPendingRecompute() {
        guard recomputePending else { return }
        recomputeTask?.cancel()
        recompute()
    }

    private func cancelPendingRecompute() {
        recomputeTask?.cancel()
        recomputePending = false
    }

    private func recompute() {
        recomputePending = false
        guard focused else { return }
        let t0 = Date()
        suggestions = SearchSuggestionEngine.suggest(text: text,
                                                     contacts: contactStore.contacts,
                                                     tags: state.knownTags)
        highlighted = 0
        // Tripwire (ARCHITECTURE.md style): suggestion math is pure in-memory
        // and should stay well under a frame — if it ever grows main-thread
        // teeth, the log names it before "typing feels slow" does.
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        if ms > 8 { DebugLog.warn("search: suggestion recompute took \(ms)ms") }
    }

    /// Turn a fully-typed trailing `field:value` token into a chip (Enter or
    /// space). False when the trailing token isn't promotable — the key then
    /// does its normal thing.
    private func promoteTrailingToken() -> Bool {
        guard let promotion = SearchEditing.promotion(of: text) else { return false }
        text = promotion.head
        commitText()
        addChip(promotion.chip)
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
        commitText()
        // text's onChange recomputes; a chip-add leaves the field menu open
        // only if there's still a token being typed (usually there isn't).
    }

    /// Calendar day picked → the trailing date token becomes a chip.
    private func acceptDate(_ day: Date, for dateField: (field: String, negated: Bool)) {
        text = SearchSuggestionEngine.head(of: text).trimmingCharacters(in: .whitespaces)
        commitText()
        addChip(SearchEditing.dateChip(day, for: dateField))
    }
}

/// The core's pure keystroke decisions, split from the view so they're unit-
/// testable (the glue itself is view-plumbing; these carry the behavior).
enum SearchEditing {
    /// Two-step backspace on an empty field: no armed chip → arm the last one;
    /// a (still-present) armed chip → it's the one to remove. `arm` is only
    /// meaningful when `remove` is nil — removal paths let the host clear its
    /// own armed marker, avoiding a redundant publish on the bar's state.
    static func backspaceStep(chips: [SearchChip], armed: UUID?)
        -> (remove: SearchChip?, arm: UUID?) {
        if let armed, let chip = chips.first(where: { $0.id == armed }) {
            return (chip, nil)
        }
        return (nil, chips.last?.id)
    }

    /// A fully-typed trailing `field:value` token promoted to a chip (Enter or
    /// space): the chip plus the text that remains. nil = not promotable.
    static func promotion(of text: String) -> (head: String, chip: SearchChip)? {
        let token = SearchSuggestionEngine.lastToken(of: text)
        guard let chip = SearchSuggestionEngine.chip(fromToken: token) else { return nil }
        return (SearchSuggestionEngine.head(of: text).trimmingCharacters(in: .whitespaces), chip)
    }

    /// How long a keystroke's suggestion recompute waits — long enough to
    /// batch burst typing off the input path, short enough that the dropdown
    /// still feels live (the query layer's own debounce is 0.6s; this is not
    /// that). Lives here, not on the generic `SearchEditorCore`, which can't
    /// hold static stored properties.
    static let recomputeDelay: Duration = .milliseconds(80)

    /// Live-count carry-over across a suggestion reshuffle: keep the last-known
    /// count for ids still shown (stale decoration beats a blank flash while
    /// the fresh pass runs), drop the rest so the dict can't grow across a
    /// long typing session.
    static func prunedCounts(_ counts: [String: Int], keeping ids: [String]) -> [String: Int] {
        let keep = Set(ids)
        return counts.filter { keep.contains($0.key) }
    }

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// A calendar day picked for a before:/after: token → the `yyyy-MM-dd` chip.
    /// (Lives here, not on the generic `SearchEditorCore`, because a generic
    /// type can't hold the shared `DateFormatter` as a static stored property.)
    static func dateChip(_ day: Date, for dateField: (field: String, negated: Bool)) -> SearchChip {
        SearchChip(field: dateField.field,
                   value: dayFormat.string(from: day),
                   negated: dateField.negated)
    }
}

/// One dropdown row: icon + completion + what it means. Same unified
/// keyboard/hover highlight as the compose recipient suggestions. Rendered
/// identically wherever `SearchEditorCore` is hosted.
struct SearchSuggestionRow: View {
    let suggestion: SearchSuggestion
    let count: Int?          // live result count (arrives async; nil = not yet/none)
    let highlighted: Bool
    let onTap: () -> Void
    let onHover: (Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: suggestion.icon)
                .frame(width: 16)
                .foregroundStyle(highlighted ? Color.white : .secondary)
                .padding(.leading, suggestion.indent ? 18 : 0)   // nested under a rollup
            Text(suggestion.label)
                .foregroundStyle(highlighted ? Color.white : .primary)
                .lineLimit(1)
                // Middle truncation: for a long ESP domain like
                // "cedarvaleschoolorg.cmail19.com" the TAIL is what tells you
                // it's a third-party sender — tail truncation hid exactly that.
                .truncationMode(.middle)
            if let detail = suggestion.detail {
                Text(detail).font(.caption)
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
            }
            Spacer(minLength: 0)
            if let count {
                Text(count.formatted())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(highlighted ? Theme.accent : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover(perform: onHover)
    }
}
