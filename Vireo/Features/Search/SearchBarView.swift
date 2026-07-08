import SwiftUI

/// The message-list search field: structured chips + free text + the autocomplete
/// dropdown. Fields are suggested for a bare token, contacts for `from:`/`to:`,
/// index tags for `tag:`/`in:`, sugar values for `is:`. ↑/↓ + Return accept, Esc
/// dismisses; keyboard highlight and mouse hover share one index (the
/// RecipientTokenField pattern). Selecting a value creates a chip; selecting a
/// field completes the text so typing continues into the value.
struct SearchBarView: View {
    /// Narrow-column mode (see `ListColumnLayout`): the auxiliary buttons ({}
    /// raw-query toggle, save menu, browse-filters) fold into ONE overflow menu
    /// so the field keeps its minimum width instead of clipping under the
    /// sidebar divider. Every folded action stays reachable from the menu.
    var compact: Bool = false
    /// Shorter field (tighter vertical padding) — the two-row narrow header
    /// fits buttons + search inside the standard toolbar height.
    var slim: Bool = false

    @EnvironmentObject var state: AppState
    @EnvironmentObject var searchField: SearchFieldModel
    @Environment(\.openWindow) private var openWindow

    @State private var suggestions: [SearchSuggestion] = []
    @State private var counts: [String: Int] = [:]   // suggestion id → live result count
    @State private var highlighted = 0
    @State private var barHeight: CGFloat = 0
    @FocusState private var focused: Bool

    // "Save as Smart Mailbox" naming prompt.
    @State private var namingMailbox = false
    @State private var mailboxName = ""
    // Calendar selection for before:/after: — committing a day makes the chip.

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.callout).foregroundStyle(.secondary)
            // Chips render in SearchChipsStrip (their own full-width row below the
            // toolbar) — the bar itself stays a slim single line.
            field
            if !searchField.text.isEmpty || !state.searchChips.isEmpty {
                Button { state.clearSearch(); suggestions = [] } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .help("Clear search")
                // UI-smoke hook (VireoUITests): a bare-symbol button has no
                // stable label to query by.
                .accessibilityIdentifier("search.clear")
            }
            if compact {
                overflowMenu
            } else {
                rawModeButton
                saveMenu
                browseFiltersButton
            }
        }
        .padding(.horizontal, 8).padding(.vertical, slim ? 4 : 7)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(.quaternary.opacity(0.5)))
        // Measure the bar so the dropdown floats just below it, over the list.
        .background(GeometryReader { g in
            Color.clear
                .onAppear { barHeight = g.size.height }
                .onChange(of: g.size.height) { barHeight = $0 }
        })
        .overlay(alignment: .topLeading) {
            if focused, !suggestions.isEmpty || contactsPending || dateFieldWanted != nil {
                dropdown.offset(y: barHeight + 4)
            }
        }
        .alert("Save as Nest", isPresented: $namingMailbox) {
            TextField("Name", text: $mailboxName)
            Button("Save") {
                state.saveCurrentSearch(named: mailboxName)
                mailboxName = ""
            }
            Button("Cancel", role: .cancel) { mailboxName = "" }
        } message: {
            Text("Pins this search to the sidebar as a Nest. Nests always search all mail.")
        }
        .task { await state.refreshKnownTags() }
    }

    // MARK: - Trailing controls (full layout)

    /// Chips ⇄ raw query (the Home Assistant model): with chips, one click
    /// melts them into editable FRIENDLY query text; while that text is
    /// pristine, a second click flips straight back to the chips. Once
    /// edited, there's no reverse parse — the text is the interface.
    private var rawModeButton: some View {
        HoverIconButton(size: CGSize(width: 22, height: 22),
                        disabled: rawModeDisabled,
                        action: toggleRawMode) {
            Image(systemName: "curlybraces")
                .font(.caption)
                .foregroundStyle(isRawMode || state.canUnmeltSearch ? Theme.accent : Color.secondary)
        }
        .help(state.canUnmeltSearch ? "Back to chips"
              : isRawMode ? "Raw query mode — edited syntax can't go back to chips"
              : "Edit as raw query")
    }

    /// Save current view (Datadog model): with a saved search active, Save
    /// updates it in place, Save As… forks it, Revert discards bar edits.
    /// Otherwise it's just "pin this query to the sidebar".
    private var saveMenu: some View {
        HoverIconMenu(size: CGSize(width: 22, height: 22), help: saveMenuHelp) {
            saveMenuItems
        } label: {
            Image(systemName: saveMenuIcon)
                .font(.caption)
                .foregroundStyle(saveMenuTint ?? Color.secondary)
        }
    }

    /// Shared between the standalone save menu and the compact overflow menu.
    @ViewBuilder private var saveMenuItems: some View {
        if let name = state.activeSavedSearch {
            Button("Save Changes to “\(name)”") { state.updateActiveSavedSearch() }
                .disabled(!state.activeSavedSearchIsDirty)
            Button("Save As New Nest…") { mailboxName = ""; namingMailbox = true }
            Divider()
            Button("Revert Changes") { state.revertActiveSavedSearch() }
                .disabled(!state.activeSavedSearchIsDirty)
            Divider()
            createWorkflowButton
        } else {
            Button("Save as Nest…") { mailboxName = ""; namingMailbox = true }
                .disabled(state.currentSearchQueryString.isEmpty)
            Divider()
            createWorkflowButton
        }
    }

    /// "When mail matching THIS arrives, act on it" — seed a workflow from
    /// whatever's in the bar and land in the Settings ▸ Workflows editor to
    /// pick the actions. Created disabled; nothing runs until enabled there.
    private var createWorkflowButton: some View {
        Button("Create Workflow from Search…") {
            let name = state.activeSavedSearch.map { "\($0) workflow" } ?? "Search workflow"
            state.createWorkflow(named: name, condition: state.currentSearchQueryString,
                                 chips: state.searchChips, text: state.searchText,
                                 groupOps: state.searchGroupOps)
            openWindow(id: "settings")
        }
        .disabled(state.currentSearchQueryString.isEmpty)
    }

    /// Browse the filter menu on demand (the old advanced-search panel is
    /// gone — it was a lossy second interface that couldn't represent chip
    /// groups; the dropdown IS the advanced search now).
    private var browseFiltersButton: some View {
        HoverIconButton(size: CGSize(width: 22, height: 22), action: browseFilters) {
            Image(systemName: "slider.horizontal.3")
                .font(.caption)
                .foregroundStyle(Color.secondary)
        }
        .help("Browse filters (⇧⌘F)")
        .keyboardShortcut("f", modifiers: [.command, .shift])
    }

    // MARK: - Compact overflow (narrow column)

    /// The three auxiliary controls folded into one pull-down so the field keeps
    /// `ListColumnLayout.searchFieldMinWidth` in a narrow column. Same actions,
    /// same enable/disable rules — only the chrome collapses.
    private var overflowMenu: some View {
        HoverIconMenu(size: CGSize(width: 22, height: 22), help: "More search actions") {
            Button(rawModeMenuTitle, action: toggleRawMode)
                .disabled(rawModeDisabled)
            Divider()
            saveMenuItems
            Divider()
            Button("Browse Filters…", action: browseFilters)
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption)
                .foregroundStyle(saveMenuTint ?? Color.secondary)
        }
        // A pull-down's key equivalents only fire while it's open, so ⇧⌘F rides
        // an invisible stand-in for the folded browse-filters button.
        .background(
            Button("", action: browseFilters)
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .buttonStyle(.plain)
                .opacity(0)
                .accessibilityHidden(true)
        )
    }

    private var rawModeDisabled: Bool {
        state.searchChips.isEmpty && !state.canUnmeltSearch && !isRawMode
    }

    /// Menu-item wording for the {} toggle's current direction.
    private var rawModeMenuTitle: String {
        if state.canUnmeltSearch { return "Back to Chips" }
        if isRawMode { return "Toggle Query Workbench" }
        return "Edit as Raw Query"
    }

    private var field: some View {
        // The placeholder only belongs in a truly empty bar — next to a chip it
        // reads as leftover text.
        TextField(state.searchChips.isEmpty ? "Search all mail" : "", text: $searchField.text)
            .textFieldStyle(.plain)
            // UI-smoke hook (VireoUITests): the placeholder — the only other
            // handle — disappears whenever chips are present.
            .accessibilityIdentifier("search.field")
            // The field is the bar's only flexible member: it compresses with the
            // column down to a usable floor (the buttons are fixed-size), and
            // layoutPriority hands it all the remaining width first.
            .frame(minWidth: ListColumnLayout.searchFieldMinWidth)
            .layoutPriority(1)
            // The window's default first responder is this field — during the
            // launch splash that meant an invisible focused field swallowing
            // keystrokes under the bird. Not focusable until the splash is gone.
            .disabled(state.showLaunchOverlay)
            .focused($focused)
            .onChange(of: searchField.text) { recompute()
                if !searchField.text.isEmpty { state.selectedSearchChip = nil } }   // typing disarms
            .onChange(of: focused) { _, f in f ? recompute() : (suggestions = [])
                if !f { state.selectedSearchChip = nil } }
            // Contacts/tags load async at startup — typing "from:lake" in the
            // first seconds otherwise computed sender suggestions against an
            // EMPTY contact list and the dropdown stayed blank until the next
            // keystroke. Recompute when the data lands.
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
            // A space right after a complete field:value promotes it to a chip —
            // the token visibly "becomes a pill" as you keep typing.
            .onKeyPress(.space) { promoteTrailingToken() ? .handled : .ignored }
            .onKeyPress(.escape) {
                guard !suggestions.isEmpty else { return .ignored }
                suggestions = []; return .handled
            }
            // Backspace on an empty field walks the chips, two-step like compose's
            // recipient pills: first press arms the last chip (ringed in the strip),
            // second press removes it.
            .onKeyPress(.delete) {
                guard searchField.text.isEmpty, !state.searchChips.isEmpty else { return .ignored }
                if let armed = state.selectedSearchChip,
                   let chip = state.searchChips.first(where: { $0.id == armed }) {
                    state.removeSearchChip(chip)
                } else {
                    state.selectedSearchChip = state.searchChips.last?.id
                }
                return .handled
            }
    }

    /// The user typed from:/to: but the contact list hasn't been built yet
    /// (first-ever launch — later launches warm-start from the disk cache).
    private var contactsPending: Bool {
        state.contacts.isEmpty && SearchSuggestionEngine.wantsContacts(searchField.text)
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
        // Live result counts, one notmuch count per row. Keyed on the suggestion
        // set: a new set cancels the in-flight pass — and count subprocesses are
        // terminate-on-cancel (NotmuchClient), so an abandoned pass stops
        // costing anything. The debounce waits for a real typing pause: typing
        // after `from:` reshuffles the sender suggestions on every letter, and
        // each pass is up to ~10 regex counts against the whole index.
        .task(id: suggestions.map(\.id).joined(separator: "|")) {
            counts = [:]
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            for suggestion in suggestions {
                guard !Task.isCancelled else { break }
                guard case .addChip(let chip) = suggestion.action else { continue }
                guard let n = await state.count(accepting: chip) else { continue }
                counts[suggestion.id] = n
            }
        }
    }

    // MARK: - Logic

    /// Raw-query mode: no chips, and the text carries syntax chips can't show.
    private var isRawMode: Bool {
        state.searchChips.isEmpty && SearchSuggestionEngine.isRawQuerySyntax(searchField.text)
    }

    private var saveMenuHelp: String {
        guard let name = state.activeSavedSearch else { return "Save as Nest" }
        return state.activeSavedSearchIsDirty ? "Nest “\(name)” has unsaved changes" : "Nest “\(name)”"
    }

    /// With no nest active the menu is "Save as Nest…" — the bird. With one
    /// active it's a Save/Save As/Revert menu, so it wears the standard save
    /// glyph (SF has no floppy; square.and.arrow.down is the platform's save),
    /// NOT the nest's own icon — that read as "this is the nest", not "save it".
    private var saveMenuIcon: String {
        state.activeSavedSearch == nil ? "bird" : "square.and.arrow.down"
    }

    /// Accent while there are unsaved changes — a quiet "you've diverged" cue.
    private var saveMenuTint: Color? {
        state.activeSavedSearch != nil && state.activeSavedSearchIsDirty
            ? Theme.accent : nil
    }

    /// The slider button / ⇧⌘F: focus the field and open the next-token filter
    /// menu — explicit browsing, unlike the unprompted-on-launch popup this
    /// replaced. A second press (menu already open) closes it.
    private func browseFilters() {
        guard suggestions.isEmpty else { suggestions = []; return }
        focused = true
        suggestions = SearchSuggestionEngine.suggest(text: searchField.text + " ",
                                                     contacts: state.contacts,
                                                     tags: state.knownTags)
        highlighted = 0
    }

    /// The {} button: chips → friendly raw text (and the Query Workbench opens in
    /// the reader pane); pristine raw text → chips (workbench closes); already-raw
    /// edited text → toggle the workbench. Deliberate clicks only — the workbench
    /// never opens from mere focus or typing.
    private func toggleRawMode() {
        if !state.searchChips.isEmpty {
            state.meltSearchToQuery()
            state.queryWorkbenchActive = true
        } else if state.canUnmeltSearch {
            state.unmeltSearch()   // clears queryWorkbenchActive itself
        } else if isRawMode {
            state.queryWorkbenchActive.toggle()
        }
    }

    private var dateFieldWanted: (field: String, negated: Bool)? {
        SearchSuggestionEngine.dateField(of: searchField.text)
    }

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// Calendar day picked → the trailing date token becomes a chip.
    private func acceptDate(_ day: Date, for dateField: (field: String, negated: Bool)) {
        searchField.text = SearchSuggestionEngine.head(of: searchField.text)
            .trimmingCharacters(in: .whitespaces)
        state.commitSearchTextNow()
        state.addSearchChip(field: dateField.field,
                            value: Self.dayFormat.string(from: day),
                            negated: dateField.negated)
    }

    private func recompute() {
        guard focused else { return }
        suggestions = SearchSuggestionEngine.suggest(text: searchField.text,
                                                     contacts: state.contacts,
                                                     tags: state.knownTags)
        highlighted = 0
    }

    /// Turn a fully-typed trailing `field:value` token into a chip (Enter or
    /// space). False when the trailing token isn't promotable — the key then does
    /// its normal thing.
    private func promoteTrailingToken() -> Bool {
        let token = SearchSuggestionEngine.lastToken(of: searchField.text)
        guard let chip = SearchSuggestionEngine.chip(fromToken: token) else { return false }
        searchField.text = SearchSuggestionEngine.head(of: searchField.text)
            .trimmingCharacters(in: .whitespaces)
        state.commitSearchTextNow()
        state.addSearchChip(field: chip.field, value: chip.value, negated: chip.negated)
        return true
    }

    private func accept(_ suggestion: SearchSuggestion) {
        let head = SearchSuggestionEngine.head(of: searchField.text)
        switch suggestion.action {
        case .insertText(let text):
            searchField.text = head + text
        case .addChip(let chip):
            searchField.text = head.trimmingCharacters(in: .whitespaces)
            state.addSearchChip(field: chip.field, value: chip.value, negated: chip.negated)
        }
        state.commitSearchTextNow()   // click/Enter, not a keystroke — apply now
        // searchText's onChange recomputes; a chip-add leaves the field menu open
        // only if there's still a token being typed (usually there isn't).
    }
}

/// One dropdown row: icon + completion + what it means. Same unified
/// keyboard/hover highlight as the compose recipient suggestions.
/// Internal: shared with `SearchConditionEditor` (the workflow condition
/// editor) so both dropdowns render identically.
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
