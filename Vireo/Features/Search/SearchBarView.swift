import SwiftUI

/// The message-list search field: structured chips + free text + the
/// autocomplete dropdown. The editing core — dropdown, keyboard glue, chip
/// promotion, calendar — is `SearchEditorCore`, shared with the workflow
/// condition editor; this view is the bar's chrome around it, wired to the
/// GLOBAL search state (AppState + SearchFieldModel).
struct SearchBarView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var searchField: SearchFieldModel
    @Environment(\.openWindow) private var openWindow

    // "Save as Smart Mailbox" naming prompt.
    @State private var namingMailbox = false
    @State private var mailboxName = ""

    /// The mailbox/nest/flock the list is scoped to — computed WITHOUT the
    /// search state on purpose: while a query is active the field shows the
    /// query, not this placeholder, so "Search: …" would never be read here.
    private var scopeTitle: String {
        ListScopeTitle.title(sidebarSelection: state.sidebarSelection,
                             isExplicitSearch: false,
                             searchText: "",
                             accounts: state.accounts,
                             savedSearches: state.savedSearches,
                             allAccountsLabel: AppState.allAccountsName)
    }

    var body: some View {
        SearchEditorCore(
            text: $searchField.text,
            chips: state.searchChips,
            armedChip: $state.selectedSearchChip,
            // The placeholder only belongs in a truly empty bar — next to a
            // chip it reads as leftover text. It also names the scope (0.0.76):
            // "Search Inbox · All Accounts" says what the list is showing AND
            // what a search covers, without spending a pixel of toolbar height.
            placeholder: state.searchChips.isEmpty ? "Search \(scopeTitle)" : "",
            // UI-smoke hook (VireoUITests): the placeholder — the only other
            // handle — disappears whenever chips are present.
            accessibilityID: "search.field",
            addChip: { state.addSearchChip(field: $0.field, value: $0.value, negated: $0.negated) },
            removeChip: { state.removeSearchChip($0) },
            // Click/Enter, not a keystroke — apply the query now.
            commitText: { state.commitSearchTextNow() },
            count: { await state.count(accepting: $0) }
        ) { editor in
            bar(editor)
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

    /// The bar's chrome: magnifier + field + clear + auxiliary buttons in the
    /// capsule. The dropdown overlays THIS (the core anchors to its chrome),
    /// so it floats just below the capsule, over the list.
    private func bar(_ editor: SearchEditorProxy) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.callout).foregroundStyle(.secondary)
            // Chips render in SearchChipsStrip (their own full-width row below the
            // toolbar) — the bar itself stays a slim single line.
            editor.field
                // The field is the bar's only flexible member: it compresses with the
                // column down to a usable floor (the buttons are fixed-size), and
                // layoutPriority hands it all the remaining width first.
                .textFieldStyle(.plain)
                .frame(minWidth: ListColumnLayout.searchFieldMinWidth)
                .layoutPriority(1)
                // The window's default first responder is this field — during the
                // launch splash that meant an invisible focused field swallowing
                // keystrokes under the bird. Not focusable until the splash is gone.
                .disabled(state.showLaunchOverlay)
            if !searchField.text.isEmpty || !state.searchChips.isEmpty {
                Button { state.clearSearch(); editor.dismissSuggestions() } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .help("Clear search")
                // UI-smoke hook (VireoUITests): a bare-symbol button has no
                // stable label to query by.
                .accessibilityIdentifier("search.clear")
            }
            // ONE in-field affordance at every width (2026-10-02, "reduce
            // toolbar competition"): the {} raw-query toggle, the save-as-Nest
            // menu and Browse Filters used to be three icons in the field
            // above narrow widths. They are the narrow layout's overflow menu
            // everywhere now; ⇧⌘F still browses filters.
            searchOptionsMenu(browse: editor.browseFilters)
        }
        // One header height (2026-10-02): the field is exactly as tall as the
        // View chip, sync and compose beside it — never padding-derived.
        .padding(.horizontal, 8)
        .frame(height: Theme.headerControlHeight)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(.quaternary.opacity(0.5)))
    }

    // MARK: - The in-field options menu

    /// Save current view (Datadog model): with a saved search active, Save
    /// updates it in place, Save As… forks it, Revert discards bar edits.
    /// Otherwise it's just "pin this query to the sidebar".
    @ViewBuilder private var saveMenuItems: some View {
        if let name = state.activeSavedSearchName {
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
            let name = state.activeSavedSearchName.map { "\($0) workflow" } ?? "Search workflow"
            state.createWorkflow(named: name, condition: state.currentSearchQueryString,
                                 chips: state.searchChips, text: state.searchText,
                                 groupOps: state.searchGroupOps)
            openWindow(id: "settings")
        }
        .disabled(state.currentSearchQueryString.isEmpty)
    }

    /// Search's own secondary actions in one pull-down: the {} raw-query
    /// toggle (chips ⇄ friendly query text, Home Assistant model), the
    /// save-as-Nest menu, and Browse Filters (the dropdown IS the advanced
    /// search). Accent while it has something to say — raw mode, a melted
    /// query that can go back to chips, or a nest with unsaved edits.
    private func searchOptionsMenu(browse: @escaping () -> Void) -> some View {
        HoverIconMenu(size: CGSize(width: 22, height: 22), help: searchOptionsHelp) {
            Button(rawModeMenuTitle, action: toggleRawMode)
                .disabled(rawModeDisabled)
            Divider()
            saveMenuItems
            Divider()
            Button("Browse Filters…", action: browse)
                .keyboardShortcut("f", modifiers: [.command, .shift])   // shows ⇧⌘F in the menu
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption)
                .foregroundStyle(searchOptionsTint ?? Color.secondary)
        }
        // A pull-down's key equivalents only fire while it's open, so ⇧⌘F rides
        // an invisible stand-in for the old browse-filters button.
        .background(
            Button("", action: browse)
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .buttonStyle(.plain)
                .opacity(0)
                .accessibilityHidden(true)
        )
        .accessibilityIdentifier("search.options")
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

    // MARK: - Logic

    /// Raw-query mode: no chips, and the text carries syntax chips can't show.
    private var isRawMode: Bool {
        state.searchChips.isEmpty && SearchSuggestionEngine.isRawQuerySyntax(searchField.text)
    }

    private var searchOptionsHelp: String {
        if let name = state.activeSavedSearchName, state.activeSavedSearchIsDirty {
            return "Search options — Nest “\(name)” has unsaved changes"
        }
        if state.canUnmeltSearch { return "Search options — raw query (can go back to chips)" }
        if isRawMode { return "Search options — raw query mode" }
        return "Search options — raw query, save as Nest, browse filters (⇧⌘F)"
    }

    /// Accent while the menu has state worth a glance: unsaved nest edits,
    /// raw-query mode, or a melted query that can still go back to chips —
    /// the cues the standalone {} and save buttons used to carry.
    private var searchOptionsTint: Color? {
        let dirtyNest = state.activeSavedSearch != nil && state.activeSavedSearchIsDirty
        return dirtyNest || isRawMode || state.canUnmeltSearch ? Theme.accent : nil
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
}
