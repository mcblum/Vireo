import SwiftUI

/// The message-list search field: structured chips + free text + the
/// autocomplete dropdown. The editing core — dropdown, keyboard glue, chip
/// promotion, calendar — is `SearchEditorCore`, shared with the workflow
/// condition editor; this view is the bar's chrome around it, wired to the
/// GLOBAL search state (AppState + SearchFieldModel).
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
            if compact {
                overflowMenu(browse: editor.browseFilters)
            } else {
                rawModeButton
                saveMenu
                browseFiltersButton(browse: editor.browseFilters)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, slim ? 4 : 7)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(.quaternary.opacity(0.5)))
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

    /// Browse the filter menu on demand (the old advanced-search panel is
    /// gone — it was a lossy second interface that couldn't represent chip
    /// groups; the dropdown IS the advanced search now).
    private func browseFiltersButton(browse: @escaping () -> Void) -> some View {
        HoverIconButton(size: CGSize(width: 22, height: 22), action: browse) {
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
    private func overflowMenu(browse: @escaping () -> Void) -> some View {
        HoverIconMenu(size: CGSize(width: 22, height: 22), help: "More search actions") {
            Button(rawModeMenuTitle, action: toggleRawMode)
                .disabled(rawModeDisabled)
            Divider()
            saveMenuItems
            Divider()
            Button("Browse Filters…", action: browse)
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption)
                .foregroundStyle(saveMenuTint ?? Color.secondary)
        }
        // A pull-down's key equivalents only fire while it's open, so ⇧⌘F rides
        // an invisible stand-in for the folded browse-filters button.
        .background(
            Button("", action: browse)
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

    // MARK: - Logic

    /// Raw-query mode: no chips, and the text carries syntax chips can't show.
    private var isRawMode: Bool {
        state.searchChips.isEmpty && SearchSuggestionEngine.isRawQuerySyntax(searchField.text)
    }

    private var saveMenuHelp: String {
        guard let name = state.activeSavedSearchName else { return "Save as Nest" }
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
