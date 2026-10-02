import SwiftUI
import AppKit

/// Claude-Desktop-style source list: accounts and expandable groups on top,
/// then the Folders section (smart mailboxes). Account rows have a hover ⋯ menu
/// (Move to Group / New Group / Top Level) and are drag-and-droppable into
/// groups or back to top.
struct SidebarView: View {
    @EnvironmentObject var folderStore: FolderStore
    @EnvironmentObject var unreadCounter: UnreadCounter
    @EnvironmentObject var state: AppState
    @EnvironmentObject var appUpdater: AppUpdater
    // Observes ComposeModel directly for the toolbar-item-hider gate below —
    // AppState's `composeDraft` forwarder is non-published (see ComposeModel).
    @EnvironmentObject var compose: ComposeModel
    @Environment(\.openWindow) private var openWindow
    @State private var expanded: Set<String> = []
    /// Collapsed section ids ("accounts"/"folders"/"nests"), persisted across
    /// relaunches as a comma-joined string.
    @AppStorage("collapsedSidebarSections") private var collapsedSectionsCSV = ""
    /// The sections' display order (drag a header to rearrange), persisted.
    @AppStorage("sidebarSectionOrder") private var sectionOrderCSV = ""
    /// Smart-mailbox row order (drag to rearrange), persisted.
    @AppStorage("smartMailboxOrder") private var smartOrderCSV = ""
    /// Hidden Flock slugs (comma-joined), persisted. View-level UI state: hiding a
    /// flock only hides its sidebar row — the `kind/*` tags and counts are untouched.
    @AppStorage("hiddenFlocks") private var hiddenFlocksCSV = ""
    /// Reveal the hidden flocks in place (the Folders "Show hidden" pattern).
    @State private var showHiddenFlocks = false
    /// Settings ▸ Appearance master toggle: off hides the whole FLOCKS section
    /// (and, with it, the summary-line glyph). Default on.
    @AppStorage(MailKind.showFlocksKey) private var showFlocks = true

    private static let canonicalSections = ["accounts", "folders", "nests", "flocks"]

    /// Stored order, tolerant of junk: unknown ids drop, missing ones append
    /// in canonical order (so a future section slots in without migration).
    private var sectionOrder: [String] {
        let stored = sectionOrderCSV.split(separator: ",").map(String.init)
            .filter { Self.canonicalSections.contains($0) }
        return stored + Self.canonicalSections.filter { !stored.contains($0) }
    }

    private func moveSection(id: String, toIndex index: Int) {
        var order = sectionOrder
        guard let from = order.firstIndex(of: id) else { return }
        let moved = order.remove(at: from)
        let dest = min(max(from < index ? index - 1 : index, 0), order.count)
        order.insert(moved, at: dest)
        sectionOrderCSV = order.joined(separator: ",")
    }

    /// Smart mailboxes in the user's order (same tolerant-merge pattern).
    private var orderedSmartMailboxes: [SmartMailbox] {
        let byID = Dictionary(uniqueKeysWithValues: SmartMailbox.all.map { ($0.id, $0) })
        var out = smartOrderCSV.split(separator: ",").compactMap { byID[String($0)] }
        out += SmartMailbox.all.filter { box in !out.contains(where: { $0.id == box.id }) }
        return out
    }

    private func moveSmartMailbox(id: String, toIndex index: Int) {
        var order = orderedSmartMailboxes.map(\.id)
        guard let from = order.firstIndex(of: id) else { return }
        let moved = order.remove(at: from)
        let dest = min(max(from < index ? index - 1 : index, 0), order.count)
        order.insert(moved, at: dest)
        smartOrderCSV = order.joined(separator: ",")
    }

    @State private var newFolderAccount: Account?            // account awaiting a new-folder name
    @State private var newFolderName = ""
    @State private var pendingNewGroupAccount: String?   // account awaiting a new group name
    @State private var newGroupName = ""
    @State private var showNewGroupPrompt = false        // standalone (context menu)
    @State private var showNewNestGroupPrompt = false    // standalone (context menu)
    @State private var renamingAccount: String?          // account being renamed
    @State private var renameText = ""
    @State private var renamingGroup: String?            // group being renamed
    @State private var renameGroupText = ""
    @State private var renamingSearch: String?
    @State private var searchRenameText = ""
    @State private var deletingSearch: String?
    /// Nest-group state (the account-group pattern, name-keyed). `nestExpanded`
    /// is its own set so a nest group and an account group sharing a name
    /// never toggle together.
    @State private var nestExpanded: Set<String> = []
    /// Expanded folder/label nodes, keyed by node id so a real folder and a
    /// synthetic container never toggle together. Persisted so a label tree
    /// doesn't re-collapse on every relaunch.
    @State private var folderExpanded: Set<String> = SidebarView.loadFolderExpansion()
    /// The user's own folders group — collapsible, persisted, defaults open.
    @State private var myFoldersExpanded: Bool =
        AppDefaults.store.object(forKey: "myFoldersExpanded") as? Bool ?? true
    @State private var renamingNestGroup: String?
    @State private var nestGroupRenameText = ""
    @State private var deletingNestGroup: String?
    @State private var iconPickingNestGroup: String?
    @State private var pendingNewNestGroupNest: String?   // nest awaiting a new group name
    @State private var newNestGroupName = ""
    @State private var iconPickingSearch: String?   // nest whose icon popover is up
    @State private var iconPickingAccount: String?  // account id, same pattern
    @State private var iconPickingGroup: String?    // group name, same pattern
    @State private var deleteStep1: String?              // account: first confirm
    @State private var deleteStep2: String?              // account: final confirm
    @State private var deletingGroup: String?            // group: confirm
    /// The one live drag (accounts, folders, or nests) — rows observe it to
    /// open their placeholder gap / dim themselves. See SidebarDnD.
    @StateObject private var dragState = SidebarDragState()
    @State private var dropContainerActive: DropContainer?   // group/header move-into highlight
    @State private var renamingFolder: MailFolder?       // folder being renamed
    @State private var folderRenameText = ""
    @State private var emptyTarget: FolderConfirm?       // folder awaiting empty confirm (+count)
    @State private var deleteTarget: FolderConfirm?      // folder awaiting delete confirm (+count)
    @State private var clearingFallen = false         // "Clear Fallen…" pending confirm
    /// Appearance ▸ "Show icons for accounts in groups" — grouped rows can drop
    /// their icon so the member list reads tighter (the group header carries
    /// the visual identity). Loose top-level accounts always keep theirs.
    @AppStorage("pmShowGroupedAccountIcons") private var showGroupedAccountIcons = true

    var body: some View {
        core
            // The compose slab covers this column — no hover/clicks from under it
            // (gated inside the column, not on the split view — see ComposeCoveredGate).
            .modifier(ComposeCoveredGate())
            // Empty the window toolbar while a draft is up, so Refresh/Compose
            // stop floating above the panel. Mounted here rather than on the
            // root chain: it must outlive the panel to put the items back, and
            // VireoApp's chain is at the type-checker's limit.
            .background(
                WindowToolbarItemHider(hidden: compose.composeDraft != nil)
                    .frame(width: 0, height: 0)
            )
    }

    // The column proper, split out of `body` so its (type-checker-limit) modifier
    // chain type-checks as its own expression.
    private var core: some View {
        VStack(spacing: 0) {
        // The scroll content claims AT LEAST the viewport height, so the
        // empty-space context menu works anywhere below the last row — no
        // invisible 400pt line to know about (owner request 2026-08-02).
        GeometryReader { viewport in
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                // Sections render in the user's order — drag a header to
                // rearrange the strip itself.
                ForEach(Array(sectionOrder.enumerated()), id: \.element) { si, section in
                    switch section {
                    case "accounts": accountsSection(index: si)
                    case "folders":  foldersSection(index: si)
                    case "flocks":   flocksSection(index: si)
                    default:         searchesSection(index: si)
                    }
                }
                ReorderTail(container: .sections, count: sectionOrder.count, drag: dragState,
                            accepts: { $0.hasPrefix("section:") },
                            onMove: { id, _, idx in
                                moveSection(id: String(id.dropFirst("section:".count)), toIndex: idx)
                            })
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: max(400, viewport.size.height), alignment: .top)
            .contentShape(Rectangle())
            .contextMenu {
                // Nest things, then account things (labels say which "group" kind).
                Button("New Nest") { state.newNest() }
                Button("New Nest Group") { newNestGroupName = ""; showNewNestGroupPrompt = true }
                Divider()
                Button("New Account") { state.presentAddAccount = true }
                Button("New Account Group") { newGroupName = ""; showNewGroupPrompt = true }
                Divider()
                Button("Settings…") { openWindow(id: "settings") }
            }
        }
        }
            // Pinned to the bottom of the sidebar — always reachable. Fixed height
            // so its top divider lines up with the message list's footer.
            Divider()
            // When Sparkle has downloaded an update, a pill sits directly above
            // Settings (Claude-Desktop style). It PERSISTS until relaunch/dismiss —
            // it replaced the old bottom-center UpdateToast, whose bug was that it
            // cleared on app activation so it was never seen (see App/Updater.swift).
            if let version = appUpdater.updateReady {
                UpdatePill(version: version,
                           isDownloaded: appUpdater.updateIsDownloaded,
                           install: appUpdater.installNow,
                           installOnQuit: appUpdater.installOnQuit,
                           dismiss: appUpdater.dismiss)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            // The Assistant toggle now lives as a sparkles icon in the reader's
            // top-right toolbar (it pops the right-side drawer).
            SidebarRow(title: "Settings", icon: "gearshape") {
                openWindow(id: "settings")
            }
            .frame(height: Theme.bottomBarHeight)
        }
        .frame(minWidth: 210)
        // Persist the sidebar width as the user drags (its nearest enclosing NSSplitView
        // is the INNER split; this reads the sidebar pane). Restored by feeding the column's
        // `ideal` from the stored value — see VireoApp `pmSidebarWidth`.
        .background(SplitColumnWidthPersister(key: "pmSidebarWidth",
                                             range: WindowFloors.sidebar...380))
        .onAppear { ensureContextFoldersLoaded(); state.refreshUnreadCounts() }   // restore selection on launch → load its folders
        .onChange(of: state.sidebarSelection) { ensureContextFoldersLoaded() }
        .onChange(of: state.inboxVersion) { state.refreshLoadedFolders(); state.refreshUnreadCounts() }   // sync may add folders + change unread
        .alert("New Folder", isPresented: Binding(
            get: { newFolderAccount != nil },
            set: { if !$0 { newFolderAccount = nil; newFolderName = "" } }
        )) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                if let account = newFolderAccount { state.createFolder(in: account, named: newFolderName) }
                newFolderAccount = nil; newFolderName = ""
            }
            Button("Cancel", role: .cancel) { newFolderAccount = nil; newFolderName = "" }
        } message: {
            // "Work/Clients" is how a subfolder is spelled — the same way
            // Gmail writes a nested label — so say so rather than making the
            // user discover it.
            Text("Create a folder in “\(newFolderAccount?.displayName ?? "")”. Use a slash for a subfolder, like “Work/Clients”. It syncs to the server on the next sync.")
        }
        .alert("New Group", isPresented: $showNewGroupPrompt) {
            TextField("Group name", text: $newGroupName)
            Button("Create") {
                if state.createGroup(named: newGroupName) {
                    expanded.insert(newGroupName.trimmingCharacters(in: .whitespaces))
                }
                newGroupName = ""
            }
            Button("Cancel", role: .cancel) { newGroupName = "" }
        }
        .alert("New Group", isPresented: Binding(
            get: { pendingNewGroupAccount != nil },
            set: { if !$0 { pendingNewGroupAccount = nil; newGroupName = "" } }
        )) {
            TextField("Group name", text: $newGroupName)
            Button("Create") {
                if let acct = pendingNewGroupAccount, state.createGroup(named: newGroupName) {
                    state.moveAccount(acct, toGroup: newGroupName.trimmingCharacters(in: .whitespaces))
                    expanded.insert(newGroupName.trimmingCharacters(in: .whitespaces))
                }
                pendingNewGroupAccount = nil; newGroupName = ""
            }
            Button("Cancel", role: .cancel) { pendingNewGroupAccount = nil; newGroupName = "" }
        } message: { Text("Name a new group for this account.") }
        .alert("Rename Account", isPresented: Binding(
            get: { renamingAccount != nil },
            set: { if !$0 { renamingAccount = nil; renameText = "" } }
        )) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let acct = renamingAccount { state.renameAccount(acct, to: renameText) }
                renamingAccount = nil; renameText = ""
            }
            Button("Cancel", role: .cancel) { renamingAccount = nil; renameText = "" }
        }
        .alert("Rename Group", isPresented: Binding(
            get: { renamingGroup != nil },
            set: { if !$0 { renamingGroup = nil; renameGroupText = "" } }
        )) {
            TextField("Name", text: $renameGroupText)
            Button("Rename") {
                if let g = renamingGroup { state.renameGroup(g, to: renameGroupText) }
                renamingGroup = nil; renameGroupText = ""
            }
            Button("Cancel", role: .cancel) { renamingGroup = nil; renameGroupText = "" }
        }
        .alert("Delete “\(state.accountName(deleteStep1))”?", isPresented: Binding(
            get: { deleteStep1 != nil },
            set: { if !$0 { deleteStep1 = nil } }
        )) {
            Button("Continue", role: .destructive) {
                let acct = deleteStep1; deleteStep1 = nil; deleteStep2 = acct
            }
            Button("Cancel", role: .cancel) { deleteStep1 = nil }
        } message: { Text("Remove this account from Vireo?") }
        .alert("Are you sure?", isPresented: Binding(
            get: { deleteStep2 != nil },
            set: { if !$0 { deleteStep2 = nil } }
        )) {
            Button("Delete Account", role: .destructive) {
                if let acct = deleteStep2 { state.deleteAccount(acct) }
                deleteStep2 = nil
            }
            Button("Cancel", role: .cancel) { deleteStep2 = nil }
        } message: {
            Text("This removes the account, its saved password, and its downloaded mail. This can't be undone.")
        }
        .alert("Delete group “\(deletingGroup ?? "")”?", isPresented: Binding(
            get: { deletingGroup != nil },
            set: { if !$0 { deletingGroup = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let g = deletingGroup { state.deleteGroup(g) }
                deletingGroup = nil
            }
            Button("Cancel", role: .cancel) { deletingGroup = nil }
        } message: { Text("Member accounts move back to the top level; the mail isn't affected.") }
        // Its own modifier (not a chained `.alert`) — the body's modifier
        // chain is already at the type-checker's limit (the SidebarView lesson).
        .modifier(ClearFallenConfirm(clearing: $clearingFallen, clear: state.clearFallen))
        // Folder rename/empty/delete confirmations — bundled in one modifier so the
        // body's modifier chain stays short enough for the SwiftUI type-checker.
        .modifier(FolderActionAlerts(
            state: state,
            renamingFolder: $renamingFolder, folderRenameText: $folderRenameText,
            emptyTarget: $emptyTarget, deleteTarget: $deleteTarget))
    }

    // MARK: - Sections (each = draggable header + dimmable content)

    /// ACCOUNTS: header doubles as the "drop an account back to top level"
    /// target (ring) AND the section drag handle; content dims while the
    /// section itself is being dragged.
    @ViewBuilder private func accountsSection(index: Int) -> some View {
        let ungrouped = state.ungroupedAccounts
        collapsibleHeader("ACCOUNTS", section: "accounts", help: SidebarSectionCopy.accounts)
            .overlay { containerRing(.topLevel) }
            .modifier(ReorderGapVisuals(id: "section:accounts", container: .sections,
                                        index: index, drag: dragState))
            .onDrop(of: [.text], delegate: SectionHeaderDropDelegate(
                index: index, drag: dragState, accountDropContainer: .topLevel,
                containerActive: $dropContainerActive,
                onMoveAccountIn: handleMoveInto,
                onMoveSection: { id, _, idx in
                    moveSection(id: String(id.dropFirst("section:".count)), toIndex: idx)
                }))

        if !sectionCollapsed("accounts") {
            Group {
                if state.accounts.count > 1 { allAccountsRow() }   // pinned unified view, not reorderable

                ForEach(Array(ungrouped.enumerated()), id: \.element.id) { i, account in
                    accountRow(account, indent: 0, container: .topLevel, index: i)
                }
                tailZone(.topLevel, index: ungrouped.count)

                ForEach(Array(state.groups.enumerated()), id: \.element.id) { gi, group in
                    groupRow(group, index: gi)
                    if expanded.contains(group.name) {
                        let members = state.accounts(in: group)
                        ForEach(Array(members.enumerated()), id: \.element.id) { i, account in
                            accountRow(account, indent: Theme.sidebarMemberIndent, container: .group(group.name), index: i)
                        }
                        tailZone(.group(group.name), index: members.count)
                    }
                }
                if !state.groups.isEmpty {
                    ReorderTail(container: .groups, count: state.groups.count, drag: dragState,
                                accepts: { $0.hasPrefix("group:") },
                                onMove: { id, _, idx in
                                    state.moveGroup(named: String(id.dropFirst("group:".count)), toIndex: idx)
                                })
                }
            }
            .opacity(dragState.draggedID == "section:accounts" ? 0.35 : 1)
        }
    }

    // MARK: - Rows

    private func accountRow(_ account: Account, indent: CGFloat,
                            container: DropContainer, index: Int) -> some View {
        SidebarRow(title: account.displayName,
                   icon: (indent > 0 && !showGroupedAccountIcons)
                       ? nil : (account.icon ?? "person.crop.circle"),
                   iconColor: NestStyle.color(forKey: account.color),
                   state: scopeMarking(id: account.id, rowScope: .account(account.id)),
                   badge: unreadCounter.accountUnread[account.id], indent: indent,
                   menu: AnyView(accountMenu(account))) {
            state.sidebarSelection = account.id      // show all the account's mail
            state.loadFolders(for: account)          // populate the Folders section below
        }
        .popover(isPresented: Binding(
            get: { iconPickingAccount == account.id },
            set: { if !$0 { iconPickingAccount = nil } }
        ), arrowEdge: .trailing) {
            NestIconPicker(icon: account.icon, color: account.color,
                           defaultIcon: "person.crop.circle") { icon, color in
                state.setAccountStyle(account.id, icon: icon, color: color)
            }
        }
        // Placeholder-gap reorder: rows part to show where this account lands.
        .reorderable(id: account.id, container: container, index: index,
                     drag: dragState,
                     accepts: { isAccountDragID($0) },
                     onMove: handleReorder)
        // Right-click an account → the account menu (most-specific wins over the
        // sidebar's own context menu).
        .contextMenu { accountMenuItems(account) }
    }

    /// Pinned, non-reorderable row spanning every configured account — selecting it
    /// shows the unified inbox (and the Folders section lists folders common to all).
    private func allAccountsRow() -> some View {
        let group = state.allAccountsGroup
        return SidebarRow(
            title: AppState.allAccountsName, icon: "tray.2",
            state: scopeMarking(id: group.id, rowScope: .group(AppState.allAccountsName)),
            badge: unreadCounter.groupUnread[AppState.allAccountsName]
        ) {
            state.sidebarSelection = "gfolder:\(CommonFolder.inbox.rawValue):\(AppState.allAccountsName)"
            for account in state.accounts { state.loadFolders(for: account) }
        }
    }

    /// The account actions, shared by the hover ⋯ menu and the right-click menu.
    @ViewBuilder private func accountMenuItems(_ account: Account) -> some View {
        Button("Mark All as Read") { state.markInboxRead(forAccounts: [account.id]) }
        Divider()
        Button("Rename…") { renameText = account.displayName; renamingAccount = account.id }
        Button("Change Icon…") { iconPickingAccount = account.id }
        Menu("Move to Group") {
            ForEach(state.groups) { group in
                Button(group.name) { state.moveAccount(account.id, toGroup: group.name) }
            }
            if !state.groups.isEmpty { Divider() }
            Button("New Group…") { pendingNewGroupAccount = account.id }
        }
        if state.groups.contains(where: { $0.accounts.contains(account.id) }) {
            Button("Move to Top Level") { state.moveAccount(account.id, toGroup: nil) }
        }
        Divider()
        Button("Delete Account", role: .destructive) { deleteStep1 = account.id }
    }

    private func accountMenu(_ account: Account) -> some View {
        Menu { accountMenuItems(account) } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    /// How an ACCOUNTS-section row is marked (`SidebarRowState`): `.active`
    /// when the selection is the row's own id, `.scope` when the selection
    /// sits INSIDE it (a group's common Inbox, an account's folder — or a
    /// member account of this group while the group is collapsed), and
    /// `.inactive` (dimmed) otherwise — including every account/group row
    /// while an unscoped nest, flock or smart mailbox is selected (owner,
    /// 2026-10-02: accounts must not snap back to full strength then).
    private func scopeMarking(id: String, rowScope: SidebarScope,
                              collapsedMemberIDs: [String] = []) -> SidebarRowState {
        SidebarRowState.resolve(
            isSelected: state.sidebarSelection == id,
            holdsSelection: SidebarRowState.holds(rowScope: rowScope,
                                                  currentScope: SidebarScope.current(in: state),
                                                  collapsedMemberIDs: collapsedMemberIDs),
            hasSelection: state.sidebarSelection != nil)
    }

    /// How a DESTINATION row (mailbox, folder, nest, nest group, flock, smart
    /// mailbox, Snoozed …) is marked: `.active` when it is the selection,
    /// `.scope` when it is a collapsed parent hiding the selection, else
    /// `.inactive` (dimmed) — across every section, since exactly one
    /// destination is active app-wide.
    private func destinationMarking(id: String, holdsSelection: Bool = false) -> SidebarRowState {
        SidebarRowState.resolve(isSelected: state.sidebarSelection == id,
                                holdsSelection: holdsSelection,
                                hasSelection: state.sidebarSelection != nil)
    }

    private func groupRow(_ group: MailGroup, index: Int) -> some View {
        let isOpen = expanded.contains(group.name)
        return SidebarRow(
            title: group.name, icon: group.icon ?? "rectangle.3.group",
            iconColor: NestStyle.color(forKey: group.color),
            state: scopeMarking(id: group.id, rowScope: .group(group.name),
                                collapsedMemberIDs: isOpen ? [] : group.accounts),
            badge: unreadCounter.groupUnread[group.name],
            chevron: "chevron.right", chevronRotated: isOpen,
            menu: AnyView(groupMenu(group))
        ) {
            // Default a group to its INBOX (not all of its mail), and highlight that
            // Inbox row in the Folders section. The group's gfolder selection still
            // resolves the Folders section to this group (folderContext == .group).
            state.sidebarSelection = "gfolder:\(CommonFolder.inbox.rawValue):\(group.name)"
            toggle(group.name)                  // expand/collapse the member list
            // Load members' folders so the Folders section can show common ones.
            for account in state.accounts(in: group) { state.loadFolders(for: account) }
        }
        // Icon-picker popover DIRECTLY on the row, below the drag/drop
        // modifiers (the accountRow arrangement — above them, presentation
        // deferred to the next click; same fix as nestGroupRow).
        .popover(isPresented: Binding(
            get: { iconPickingGroup == group.name },
            set: { if !$0 { iconPickingGroup = nil } }
        ), arrowEdge: .trailing) {
            NestIconPicker(icon: group.icon, color: group.color,
                           defaultIcon: "rectangle.3.group") { icon, color in
                state.setGroupStyle(group.name, icon: icon, color: color)
            }
        }
        .overlay { containerRing(.group(group.name)) }
        // Two drag roles on one row (one routing delegate — stacked onDrops
        // shadow each other): drag the GROUP to reorder the strip, or drop an
        // ACCOUNT into it (ring + append), as before.
        .modifier(ReorderGapVisuals(id: "group:\(group.name)", container: .groups,
                                    index: index, drag: dragState))
        .onDrop(of: [.text], delegate: GroupRowDropDelegate(
            groupName: group.name, index: index, drag: dragState,
            containerActive: $dropContainerActive,
            onMoveAccountIn: handleMoveInto,
            onMoveGroup: { id, _, idx in
                state.moveGroup(named: String(id.dropFirst("group:".count)), toIndex: idx)
            }))
        .contextMenu { groupMenuItems(group) }   // most-specific menu wins
    }

    @ViewBuilder private func groupMenuItems(_ group: MailGroup) -> some View {
        Button("Mark All as Read") { state.markInboxRead(forAccounts: group.accounts) }
        Divider()
        Button("Rename…") { renameGroupText = group.name; renamingGroup = group.name }
        Button("Change Icon…") { iconPickingGroup = group.name }
        Button(expanded.contains(group.name) ? "Collapse" : "Expand") { toggle(group.name) }
        Divider()
        Button("Delete Group", role: .destructive) { deletingGroup = group.name }
    }

    private func groupMenu(_ group: MailGroup) -> some View {
        Menu { groupMenuItems(group) } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    /// "NESTS" — saved searches pinned from the search bar (a vireo keeps its
    /// mail in nests). Hidden until the first one exists; rows badge unread like
    /// any mailbox. Snoozed lives here too while anything sleeps — this section
    /// is ALWAYS visible, unlike the smart-mailbox list (which is the contextual
    /// bottom area and vanishes whenever an account/group is selected).
    @ViewBuilder private func searchesSection(index: Int) -> some View {
        if !state.savedSearches.isEmpty || !state.nestGroups.isEmpty
            || unreadCounter.snoozedCount > 0 || state.reminderCount > 0
            || state.scheduledSendCount > 0 || state.sidebarSelection == "scheduled"
            || unreadCounter.fallenCount > 0 || state.sidebarSelection == "fallen" {
            collapsibleHeader("NESTS", section: "nests", help: SidebarSectionCopy.nests)
                .modifier(SavedSearchAlerts(
                    state: state, renamingSearch: $renamingSearch,
                    searchRenameText: $searchRenameText, deletingSearch: $deletingSearch))
                .modifier(ReorderGapVisuals(id: "section:nests", container: .sections,
                                            index: index, drag: dragState))
                .onDrop(of: [.text], delegate: SectionHeaderDropDelegate(
                    index: index, drag: dragState, accountDropContainer: nil,
                    containerActive: $dropContainerActive,
                    onMoveAccountIn: handleMoveInto,
                    onMoveSection: { id, _, idx in
                        moveSection(id: String(id.dropFirst("section:".count)), toIndex: idx)
                    }))
            if !sectionCollapsed("nests") {
            Group {
                if unreadCounter.snoozedCount > 0 || state.sidebarSelection == "snoozed" {
                    SidebarRow(title: "Snoozed", icon: "clock",
                               state: destinationMarking(id: "snoozed"),
                               badge: unreadCounter.snoozedCount, badgeKind: .total) {
                        state.sidebarSelection = "snoozed"
                    }
                }
                // Messages with a pending "Remind Me" — appears only while any
                // exist (the Snoozed pattern). Backed by an id-list query from
                // ReminderStore, since plain reminders touch no tags.
                if state.reminderCount > 0 || state.sidebarSelection == "reminders" {
                    SidebarRow(title: "Reminders", icon: "bell",
                               state: destinationMarking(id: "reminders"),
                               badge: state.reminderCount, badgeKind: .total) {
                        state.sidebarSelection = "reminders"
                    }
                }
                // Send Later drafts waiting to fire (0.0.55) — the Snoozed
                // pattern again, but backed by ScheduledSendEngine's draft
                // records, not notmuch: MessageListView swaps in
                // ScheduledListView for this selection.
                if state.scheduledSendCount > 0 || state.sidebarSelection == "scheduled" {
                    SidebarRow(title: "Scheduled", icon: "paperplane",
                               state: destinationMarking(id: "scheduled"),
                               badge: state.scheduledSendCount, badgeKind: .total) {
                        state.sidebarSelection = "scheduled"
                    }
                }
                // Fallen (BACKUPS.md §2.2): a built-in, undeletable/
                // unrenamable nest — like Snoozed/Reminders, not a SavedSearch —
                // shown only while non-empty (or currently open, so restoring
                // the last message doesn't yank the row out from under you).
                if unreadCounter.fallenCount > 0 || state.sidebarSelection == "fallen" {
                    SidebarRow(title: "Fallen", icon: "questionmark.folder",
                               state: destinationMarking(id: "fallen"),
                               badge: unreadCounter.fallenCount, badgeKind: .total) {
                        state.sidebarSelection = "fallen"
                    }
                    .contextMenu {
                        // Nest-level bulk restore (BACKUPS.md §2.4) — EVERYTHING
                        // in Fallen via the engine's uncapped id query, not
                        // the list selection: ⌘A only reaches the newest-2000
                        // display cap, so at DR scale select-all-restore left
                        // the rest "reappearing" (2026-07-24 demo field find).
                        // No confirmation — restore isn't destructive.
                        Button("Restore All to Inbox") { state.restoreAllFromFallen(toOriginal: false) }
                        Button("Restore All to Original Folders") { state.restoreAllFromFallen(toOriginal: true) }
                        Divider()
                        Button("Mark All as Read") { state.markAllRead(sidebarID: "fallen") }
                        Divider()
                        // The bulk escape hatch (BACKUPS.md §2.3) — other-client
                        // deletions that keep haunting Fallen. Single-step
                        // confirm (not the two-step account-delete pattern —
                        // that's reserved for account deletion specifically).
                        Button("Clear Fallen…", role: .destructive) { clearingFallen = true }
                    }
                }
                // ONE unified top-level sequence: loose nests and group
                // headers interleave (nestSidebarOrder) — a group can sit
                // anywhere among the nests. Gap indexes are merged-list
                // positions; both drag kinds target the `.nests` container.
                let order = state.nestSidebarDisplayOrder
                ForEach(Array(order.enumerated()), id: \.element) { i, id in
                    nestOrderEntry(id, index: i)
                }
                ReorderTail(container: .nests, count: order.count, drag: dragState,
                            accepts: isTopLevelNestDragID,
                            onMove: handleNestReorder)
            }
            .opacity(dragState.draggedID == "section:nests" ? 0.35 : 1)
            // Its own view node for the group alerts — the header above
            // already hosts the nest rename/delete pair (one presenter per
            // node, CLAUDE.md #8).
            .modifier(NestGroupAlerts(
                state: state,
                renamingGroup: $renamingNestGroup, renameText: $nestGroupRenameText,
                deletingGroup: $deletingNestGroup,
                pendingNewGroupNest: $pendingNewNestGroupNest,
                showStandalonePrompt: $showNewNestGroupPrompt, newGroupName: $newNestGroupName,
                expand: { nestExpanded.insert($0) }))
            }
        }
    }

    /// One entry of the unified NESTS order: a "nestgroup:" id renders the
    /// group header (+ expanded members and their tail); anything else is a
    /// loose nest's row. `index` is the entry's merged-list position — the
    /// gap/drop slot for BOTH drag kinds.
    @ViewBuilder private func nestOrderEntry(_ id: String, index i: Int) -> some View {
        if id.hasPrefix("nestgroup:") {
            if let group = state.nestGroups.first(where: { $0.id == id }) {
                nestGroupRow(group, index: i)
                if nestExpanded.contains(group.name) {
                    let members = state.savedSearches(inNestGroup: group.name)
                    ForEach(Array(members.enumerated()), id: \.element.id) { j, saved in
                        nestRow(saved, indent: Theme.sidebarMemberIndent,
                                container: .nestGroup(group.name), index: j)
                    }
                    ReorderTail(container: .nestGroup(group.name), count: members.count,
                                drag: dragState,
                                accepts: isNestDragID,
                                onMove: handleNestReorder)
                }
            }
        } else if let saved = state.savedSearches.first(where: { $0.id == id }) {
            nestRow(saved, container: .nests, index: i)
        }
    }

    /// A NEST drag id ("nest:<name>") — and never a Nest-GROUP header drag
    /// ("nestgroup:<name>", which does NOT share the "nest:" prefix but is
    /// excluded defensively anyway).
    private func isNestDragID(_ id: String) -> Bool {
        id.hasPrefix("nest:") && !id.hasPrefix("nestgroup:")
    }

    /// What the unified top-level container accepts: nests AND group headers —
    /// they interleave in one sequence.
    private func isTopLevelNestDragID(_ id: String) -> Bool {
        isNestDragID(id) || id.hasPrefix("nestgroup:")
    }

    /// Slot-aware move within the NESTS section. `.nests` slots are positions
    /// in the UNIFIED sequence and take both drag kinds; `.nestGroup` slots
    /// are member positions and take nests only (the accepts filters).
    private func handleNestReorder(_ id: String, _ container: DropContainer, _ index: Int) {
        switch container {
        case .nests:
            if id.hasPrefix("nestgroup:") {
                state.moveNestGroup(named: String(id.dropFirst("nestgroup:".count)), toIndex: index)
            } else {
                state.moveSavedSearch(named: String(id.dropFirst("nest:".count)),
                                      toGroup: nil, atIndex: index)
            }
        case .nestGroup(let group):
            state.moveSavedSearch(named: String(id.dropFirst("nest:".count)),
                                  toGroup: group, atIndex: index)
            nestExpanded.insert(group)
        case .topLevel, .group, .groups, .folders, .sections, .smart,
             .tokenOptions, .templates, .templateFolders, .mailingLists, .mailingListFolders:
            break   // nest drops never target these (accepts filter)
        }
    }

    /// One Nest-group row: chevron + name + summed unread badge; a row click
    /// toggles expansion AND selects the group's union view — exactly the
    /// account-group row behavior (adjacent sections must behave identically).
    private func nestGroupRow(_ group: NestGroup, index: Int) -> some View {
        let isOpen = nestExpanded.contains(group.name)
        // Summed in the view from the members' existing per-nest counts — the
        // counter itself is untouched by grouping.
        let unread = state.savedSearches(inNestGroup: group.name)
            .compactMap { unreadCounter.savedSearchUnread[$0.name] }
            .reduce(0, +)
        return SidebarRow(
            title: group.name, icon: group.icon ?? "rectangle.3.group",
            iconColor: NestStyle.color(forKey: group.color),
            // Collapsed, it stands in for an active member nest.
            state: destinationMarking(
                id: group.id,
                holdsSelection: !isOpen && state.savedSearches(inNestGroup: group.name)
                    .contains { $0.id == state.sidebarSelection }),
            badge: unread,
            chevron: "chevron.right", chevronRotated: isOpen,
            menu: AnyView(nestGroupMenu(group))
        ) {
            state.sidebarSelection = group.id   // the members' union view
            toggleNestGroup(group.name)         // expand/collapse the member list
        }
        // The icon-picker popover anchors DIRECTLY on the row, below the
        // drag/drop modifiers — the accountRow arrangement. Attached above
        // ReorderGapVisuals/.onDrop it presented one runloop late (the picker
        // appeared only after the next click somewhere else).
        .popover(isPresented: Binding(
            get: { iconPickingNestGroup == group.name },
            set: { if !$0 { iconPickingNestGroup = nil } }
        ), arrowEdge: .trailing) {
            NestIconPicker(icon: group.icon, color: group.color,
                           defaultIcon: "rectangle.3.group") { icon, color in
                state.setNestGroupStyle(group.name, icon: icon, color: color)
            }
        }
        .overlay { containerRing(.nestGroup(group.name)) }
        // Two drag roles on one row (one routing delegate — stacked onDrops
        // shadow each other): drag the GROUP to any UNIFIED top-level slot
        // (interleaved among loose nests), or drop a NEST into it (ring +
        // append) — the account-group row pattern.
        .modifier(ReorderGapVisuals(id: "nestgroup:\(group.name)", container: .nests,
                                    index: index, drag: dragState))
        .onDrop(of: [.text], delegate: NestGroupRowDropDelegate(
            groupName: group.name, index: index, drag: dragState,
            containerActive: $dropContainerActive,
            onMoveNestIn: { id, groupName in
                state.moveSavedSearch(named: String(id.dropFirst("nest:".count)),
                                      toGroup: groupName)
                nestExpanded.insert(groupName)   // show the landing
            },
            onMoveGroup: { id, _, idx in
                state.moveNestGroup(named: String(id.dropFirst("nestgroup:".count)), toIndex: idx)
            }))
        .contextMenu { nestGroupMenuItems(group) }   // most-specific menu wins
    }

    @ViewBuilder private func nestGroupMenuItems(_ group: NestGroup) -> some View {
        Button("Mark All as Read") { state.markAllRead(sidebarID: group.id) }
        Divider()
        Button("Rename…") { nestGroupRenameText = group.name; renamingNestGroup = group.name }
        Button("Change Icon…") { iconPickingNestGroup = group.name }
        Button(nestExpanded.contains(group.name) ? "Collapse" : "Expand") { toggleNestGroup(group.name) }
        Divider()
        Button("Delete Group", role: .destructive) { deletingNestGroup = group.name }
    }

    private func nestGroupMenu(_ group: NestGroup) -> some View {
        Menu { nestGroupMenuItems(group) } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    private func toggleNestGroup(_ name: String) {
        if nestExpanded.contains(name) { nestExpanded.remove(name) } else { nestExpanded.insert(name) }
    }

    /// One Nest row: custom icon/color (Notion-style), context menu, and the
    /// icon-picker popover (anchored here so "Change Icon…" opens beside the row).
    /// Modifier ORDER is the accountRow order — row, popover, `reorderable`,
    /// contextMenu LAST. With the (eager-built) context menu inside the drag
    /// source instead, the drag preview snapshots the menu-hosting wrapper:
    /// the hang, jerky tracking, and drop "double view" of 2026-08-02.
    private func nestRow(_ saved: SavedSearch, indent: CGFloat = 0,
                         container: DropContainer, index: Int) -> some View {
        SidebarRow(title: saved.name, icon: saved.icon ?? NestStyle.defaultIcon,
                   iconColor: NestStyle.color(forKey: saved.color),
                   state: destinationMarking(id: saved.id),
                   badge: unreadCounter.savedSearchUnread[saved.name],
                   indent: indent) {
            state.sidebarSelection = saved.id
        }
        .popover(isPresented: Binding(
            get: { iconPickingSearch == saved.name },
            set: { if !$0 { iconPickingSearch = nil } }
        ), arrowEdge: .trailing) {
            NestIconPicker(icon: saved.icon, color: saved.color) { icon, color in
                state.setSavedSearchStyle(saved.name, icon: icon, color: color)
            }
        }
        // Placeholder-gap reorder: rows part to show where the drag lands. A
        // TOP-LEVEL row also opens gaps for GROUP drags (one unified
        // sequence); member rows take nests only.
        .reorderable(id: "nest:\(saved.name)", container: container, index: index,
                     drag: dragState,
                     accepts: container == .nests ? isTopLevelNestDragID : isNestDragID,
                     onMove: handleNestReorder)
        .contextMenu { nestMenuItems(saved) }
    }

    /// The nest actions (the right-click menu).
    @ViewBuilder private func nestMenuItems(_ saved: SavedSearch) -> some View {
            Button("Rename\u{2026}") { searchRenameText = saved.name; renamingSearch = saved.name }
            Button("Change Icon\u{2026}") { iconPickingSearch = saved.name }
            Button("Mark All as Read") { state.markAllRead(sidebarID: saved.id) }
            // Visual grouping only — the nest's query, identity, badge, and
            // settings ride along untouched (the account-row Move to Group shape).
            Menu("Move to Group") {
                ForEach(state.nestGroups) { group in
                    Button(group.name) {
                        state.moveSavedSearch(named: saved.name, toGroup: group.name)
                        nestExpanded.insert(group.name)
                    }
                }
                if !state.nestGroups.isEmpty { Divider() }
                Button("New Group\u{2026}") { newNestGroupName = ""; pendingNewNestGroupNest = saved.name }
            }
            if saved.group != nil {
                Button("Move to Top Level") { state.moveSavedSearch(named: saved.name, toGroup: nil) }
            }
            Divider()
            // Nests search all mail by default; Inbox Only narrows the list, the
            // unread badge, and Mark All as Read to the inbox — so a nest badge
            // reads like an account badge when that's what you want.
            Toggle("Inbox Only", isOn: Binding(
                get: { saved.inboxOnly },
                set: { state.setSavedSearchInboxOnly(saved.name, $0) }
            ))
            // System banner when NEW unread mail starts matching this nest.
            Toggle("Notifications", isOn: Binding(
                get: { saved.notify },
                set: { state.setSavedSearchNotify(saved.name, $0) }
            ))
            Divider()
            // Seed a workflow from this nest's query and land in the
            // Settings ▸ Workflows editor to pick the actions. The nest is
            // untouched; the workflow gets its own copy of the condition.
            Button("Create Workflow from Nest…") {
                state.createWorkflow(named: "\(saved.name) workflow",
                                     condition: saved.query, chips: saved.chips,
                                     text: saved.text, groupOps: saved.groupOps)
                openWindow(id: "settings")
            }
            Divider()
            Button("Delete", role: .destructive) { deletingSearch = saved.name }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggle(_ name: String) {
        if expanded.contains(name) { expanded.remove(name) } else { expanded.insert(name) }
    }

    private func sectionCollapsed(_ id: String) -> Bool {
        collapsedSectionsCSV.split(separator: ",").map(String.init).contains(id)
    }

    private func toggleSection(_ id: String) {
        var set = Set(collapsedSectionsCSV.split(separator: ",").map(String.init))
        if !set.insert(id).inserted { set.remove(id) }
        collapsedSectionsCSV = set.sorted().joined(separator: ",")
    }

    private func isFlockHidden(_ kind: MailKind) -> Bool {
        hiddenFlocksCSV.split(separator: ",").map(String.init).contains(kind.rawValue)
    }
    private func setFlockHidden(_ kind: MailKind, _ hidden: Bool) {
        var set = Set(hiddenFlocksCSV.split(separator: ",").map(String.init))
        if hidden { set.insert(kind.rawValue) } else { set.remove(kind.rawValue) }
        hiddenFlocksCSV = set.sorted().joined(separator: ",")
    }

    /// Header text + rotating chevron, one full-width hit target. `help` is a
    /// one-line tooltip clarifying what the section actually is (0.0.76 — Nests
    /// and Flocks read as decorative bird-wordplay names with no obvious
    /// relationship; see `SidebarSectionCopy`). The "· unread" caption that
    /// used to follow NESTS/FLOCKS is gone (2026-10-02): a bold label + the
    /// accent pill say "unread" on the row itself, and each count keeps its
    /// "N unread" tooltip.
    private func collapsibleHeader(_ title: String, section id: String, help: String? = nil) -> some View {
        CollapsibleSectionHeader(title: title, collapsed: sectionCollapsed(id), help: help) {
            toggleSection(id)
        }
    }

    // MARK: - Flocks section (AI mail-kind nests)

    /// The AI "Flocks": the built-in mail-kind nests (Personal, Receipt, …), present
    /// only when the assistant is configured (no kinds exist otherwise). Each row is a
    /// `kind:<slug>` selection backed by a `kind/<slug>` notmuch tag; individually
    /// hideable, with a Folders-style "Show N hidden" reveal to bring them back.
    @ViewBuilder private func flocksSection(index: Int) -> some View {
        if state.llm.isConfigured && showFlocks {
            collapsibleHeader("FLOCKS", section: "flocks", help: SidebarSectionCopy.flocks)
                .modifier(ReorderGapVisuals(id: "section:flocks", container: .sections,
                                            index: index, drag: dragState))
                .onDrop(of: [.text], delegate: SectionHeaderDropDelegate(
                    index: index, drag: dragState, accountDropContainer: nil,
                    containerActive: $dropContainerActive,
                    onMoveAccountIn: handleMoveInto,
                    onMoveSection: { id, _, idx in
                        moveSection(id: String(id.dropFirst("section:".count)), toIndex: idx)
                    }))
            if !sectionCollapsed("flocks") {
                Group {
                    ForEach(MailKind.flocks, id: \.self) { kind in
                        if showHiddenFlocks || !isFlockHidden(kind)
                            || state.sidebarSelection == "kind:\(kind.rawValue)" {
                            flockRow(kind)
                        }
                    }
                    // Reveal / re-hide the hidden flocks in place (the Folders pattern).
                    let hiddenCount = MailKind.flocks.filter(isFlockHidden).count
                    if hiddenCount > 0 {
                        SidebarRow(title: showHiddenFlocks ? "Hide hidden flocks" : "Show \(hiddenCount) hidden",
                                   icon: showHiddenFlocks ? "eye.slash" : "eye") {
                            showHiddenFlocks.toggle()
                        }
                    }
                }
            }
        }
    }

    /// One Flock row: the kind's colored glyph (its per-kind sidebar tint — the
    /// nests are identity anchors, so they carry color here even though the
    /// message-list summary glyph stays neutral), its unread badge, and a
    /// Mark-all / Hide context menu. A hidden flock reads dimmed while revealed.
    private func flockRow(_ kind: MailKind) -> some View {
        let id = "kind:\(kind.rawValue)"
        let hidden = isFlockHidden(kind)
        return SidebarRow(title: kind.title, icon: kind.icon,
                          iconColor: kind.nestColor,
                          state: destinationMarking(id: id),
                          badge: unreadCounter.kindUnread[kind.rawValue]) {
            state.sidebarSelection = id
        }
        .opacity(hidden ? 0.45 : 1)
        .contextMenu {
            Button("Mark All as Read") { state.markAllRead(sidebarID: id) }
            Divider()
            Button(hidden ? "Show Flock" : "Hide Flock") { setFlockHidden(kind, !hidden) }
        }
    }

    // MARK: - Folders section (contextual to the current selection)

    private enum FolderContext: Equatable { case account(Account), group(MailGroup), none }

    /// What the bottom Folders section shows: a selected account's own folders,
    /// a selected group's common folders, or (otherwise) the smart mailboxes.
    /// The scope is read out of the selection by `SidebarScope` — the same
    /// rule the ACCOUNTS rows use for their scope marking, so the row marked
    /// as the scope and the folders listed here can never disagree. (A folder
    /// or synthetic container keeps its account in context, or the tree would
    /// collapse back to the smart mailboxes the moment a parent row was clicked.)
    private var folderContext: FolderContext {
        switch SidebarScope.current(in: state) {
        case .account(let id):
            return state.accounts.first(where: { $0.id == id }).map { .account($0) } ?? .none
        case .group(let name):
            return state.resolvedGroup(named: name).map { .group($0) } ?? .none
        case nil:
            return .none
        }
    }

    @ViewBuilder private func foldersSection(index: Int) -> some View {
        foldersHeader
            .modifier(ReorderGapVisuals(id: "section:folders", container: .sections,
                                        index: index, drag: dragState))
            .onDrop(of: [.text], delegate: SectionHeaderDropDelegate(
                index: index, drag: dragState, accountDropContainer: nil,
                containerActive: $dropContainerActive,
                onMoveAccountIn: handleMoveInto,
                onMoveSection: { id, _, idx in
                    moveSection(id: String(id.dropFirst("section:".count)), toIndex: idx)
                }))
        if !sectionCollapsed("folders") {
            folderRows
                .opacity(dragState.draggedID == "section:folders" ? 0.35 : 1)
        }
    }

    @ViewBuilder private var folderRows: some View {
        switch folderContext {
        case .account(let account):
            if let all = folderStore.accountFolders[account.id] {
                // The tree, and the hidden set DERIVED from it — a hidden
                // parent hides its subtree at render time, because
                // hiddenFolders itself must keep one entry per folder to
                // mirror LSUB (see FolderVisibility).
                let tree = FolderTree.build(all)
                let hiddenPaths = FolderVisibility.hidden(
                    tree: tree,
                    hiddenPaths: Set(all.map(\.relativePath).filter {
                        state.isFolderHidden(accountID: account.id, relativePath: $0)
                    }))
                let visible = FolderTree.visibleRows(tree, expanded: folderExpanded)
                    .filter { state.showHiddenFolders || !hiddenPaths.contains($0.relativePath) }
                // Gmail's shape: the mailboxes every account has, then the ones
                // the user made. Split by ROLE at the top level — a node under
                // a role folder (a server's INBOX/… namespace) travels with it.
                let standard = visible.filter { $0.folder?.common != nil || isUnderRole($0, in: tree) }
                let mine = visible.filter { !($0.folder?.common != nil || isUnderRole($0, in: tree)) }
                ForEach(standard, id: \.id) { node in
                    folderRow(node, account: account, hidden: hiddenPaths.contains(node.relativePath),
                              siblingIndex: siblingIndex(of: node, in: all))
                }
                if !mine.isEmpty {
                    // A little air between the two groups, then a collapsible
                    // header for the user's own — so a long folder list can be
                    // folded away without hiding the mailboxes you navigate by.
                    Color.clear.frame(height: 8)
                    SidebarRow(title: "FOLDERS", icon: nil,
                               chevron: "chevron.right", chevronRotated: myFoldersExpanded) {
                        myFoldersExpanded.toggle()
                        AppDefaults.store.set(myFoldersExpanded, forKey: Self.myFoldersKey)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if myFoldersExpanded {
                        ForEach(mine, id: \.id) { node in
                            folderRow(node, account: account,
                                      hidden: hiddenPaths.contains(node.relativePath),
                                      siblingIndex: siblingIndex(of: node, in: all))
                        }
                    }
                }
                // Tail drop zone: reorder to the end of the TOP-LEVEL group
                // (nested rows reorder among their own siblings inline).
                ReorderTail(container: .folders(account.id),
                            count: all.filter { $0.parentPath == nil }.count, drag: dragState,
                            accepts: { $0.hasPrefix("folder:") },
                            onMove: { id, _, idx in
                                state.moveFolder(accountID: account.id, folderID: id, toIndex: idx)
                            })
                // Reveal/hide the hidden folders. Count hidden among the
                // SCANNED folders, never the persisted set's raw size: stale
                // entries — deleted folders, renamed paths, fixture debris in
                // the shared defaults — otherwise advertise hidden folders the
                // reveal can't show ("Show 24 hidden" revealing nothing, the
                // 2026-07-24 demo field find; the reveal filters the scan, so
                // the count must too). Counts the DERIVED set, so a hidden
                // parent's subfolders are included — they're hidden too.
                let hiddenCount = hiddenPaths.count
                if hiddenCount > 0 {
                    SidebarRow(title: state.showHiddenFolders ? "Hide hidden folders" : "Show \(hiddenCount) hidden",
                               icon: state.showHiddenFolders ? "eye.slash" : "eye") {
                        state.showHiddenFolders.toggle()
                    }
                }
            } else {
                SidebarRow(title: "Loading folders…", icon: "ellipsis") {}
            }
        case .group(let group):
            ForEach(state.commonFolders(inGroup: group), id: \.self) { common in
                let sel = "gfolder:\(common.rawValue):\(group.name)"
                SidebarRow(title: common.rawValue, icon: common.icon,
                           state: destinationMarking(id: sel)) {
                    state.sidebarSelection = sel
                }
            }
        case .none:
            let smart = orderedSmartMailboxes
            ForEach(Array(smart.enumerated()), id: \.element.id) { i, box in
                SidebarRow(title: box.title, icon: box.icon,
                           state: destinationMarking(id: box.id)) {
                    state.sidebarSelection = box.id
                }
                .reorderable(id: "smart:\(box.id)", container: .smart, index: i,
                             drag: dragState,
                             accepts: { $0.hasPrefix("smart:") },
                             onMove: { id, _, idx in
                                 moveSmartMailbox(id: String(id.dropFirst("smart:".count)), toIndex: idx)
                             })
                .contextMenu {
                    Button("Mark All as Read") { state.markAllRead(sidebarID: box.id) }
                }
            }
            ReorderTail(container: .smart, count: smart.count, drag: dragState,
                        accepts: { $0.hasPrefix("smart:") },
                        onMove: { id, _, idx in
                            moveSmartMailbox(id: String(id.dropFirst("smart:".count)), toIndex: idx)
                        })
            // (Snoozed renders in the always-visible NESTS section, not here —
            // this contextual list disappears whenever an account is selected.)
        }
    }

    /// Whether this node sits under a ROLE folder — a server's `INBOX/…`
    /// namespace travels with the standard mailboxes, not with the user's own.
    private func isUnderRole(_ node: FolderTreeNode, in tree: [FolderTreeNode]) -> Bool {
        guard let folder = node.folder, let parent = folder.parentPath else { return false }
        let root = parent.split(separator: "/").first.map(String.init) ?? parent
        return MailFolder.canonicalize(root) != nil
    }

    /// A folder's position among its OWN siblings — what the reorder takes
    /// (the sidebar shows a tree, so a flat index would be meaningless).
    private func siblingIndex(of node: FolderTreeNode, in all: [MailFolder]) -> Int {
        guard let folder = node.folder else { return 0 }
        return all.filter { $0.parentPath == folder.parentPath }
            .firstIndex { $0.relativePath == folder.relativePath } ?? 0
    }

    /// One folder/label row. A node with children gets a trailing chevron and
    /// a click that BOTH selects and toggles — the nest-group/account-group
    /// behavior, so adjacent sections read identically.
    @ViewBuilder
    private func folderRow(_ node: FolderTreeNode, account: Account,
                           hidden: Bool, siblingIndex: Int) -> some View {
        let hasChildren = !node.children.isEmpty
        let isOpen = folderExpanded.contains(node.id)
        SidebarRow(title: node.title, icon: node.icon,
                   // Collapsed, a parent stands in for an active subfolder.
                   state: destinationMarking(
                       id: node.id,
                       holdsSelection: !isOpen && state.sidebarSelection
                           .map(node.descendantsContain(id:)) == true),
                   indent: CGFloat(node.depth) * Theme.sidebarMemberIndent,
                   chevron: hasChildren ? "chevron.right" : nil,
                   chevronRotated: isOpen) {
            state.sidebarSelection = node.id
            if hasChildren { toggleFolder(node.id) }
        }
        .opacity(hidden ? 0.45 : 1)
        // A synthetic container has no maildir to reorder, rename or delete —
        // it only exists to hold children.
        .modifier(FolderRowReorder(node: node, accountID: account.id, drag: dragState,
                                   index: siblingIndex, state: state))
        .contextMenu { folderMenu(node, account: account, hidden: hidden, isOpen: isOpen) }
    }

    @ViewBuilder
    private func folderMenu(_ node: FolderTreeNode, account: Account,
                            hidden: Bool, isOpen: Bool) -> some View {
        if !node.children.isEmpty {
            Button(isOpen ? "Collapse" : "Expand") { toggleFolder(node.id) }
            Divider()
        }
        if let folder = node.folder {
            Button("Mark All as Read") { state.markFolderRead(folder) }
            Divider()
            Button("New Folder…") { newFolderName = ""; newFolderAccount = account }
            Button("New Subfolder…") {
                newFolderName = folder.relativePath + "/"
                newFolderAccount = account
            }
            if folder.common == nil {
                Button("Rename…") { folderRenameText = folder.leaf; renamingFolder = folder }
            }
            Button("Empty Folder…") {
                let f = folder
                Task { emptyTarget = FolderConfirm(folder: f, count: await state.folderMessageCount(f)) }
            }
            // Hide/Show sits in its own band: it is the one item here that
            // changes what you SEE rather than what the folder holds, so it
            // gets a rule above and (via Delete's) below.
            Divider()
            // Plain verb, jargon in the tooltip. For a folder the user made,
            // hiding IS an IMAP UNSUBSCRIBE pushed to the server — so it also
            // hides in Postbox and anything else honouring the subscription
            // list. That's worth disclosing, but "Subscribe & Show" put the
            // protocol in the menu title and read as jargon (owner, 2026-09-12).
            // Role folders are hidden locally only and never unsubscribed.
            Button(hidden ? "Show Folder" : "Hide Folder") {
                state.setFolder(relativePath: folder.relativePath, hidden: !hidden, accountID: account.id)
            }
            .help(folder.common == nil
                  ? (hidden ? "Show it here, and in other apps that hide unsubscribed folders"
                            : "Hides it here, and in other apps that hide unsubscribed folders")
                  : (hidden ? "Show it in this list" : "Hides it from this list only"))
            if folder.common == nil {
                Divider()
                Button("Delete Folder…", role: .destructive) {
                    let f = folder
                    // Delete takes the subtree (IMAP DELETE + the local
                    // removeItem both do), so the confirm counts it.
                    Task {
                        emptyTarget = nil
                        deleteTarget = FolderConfirm(
                            folder: f,
                            count: await state.folderMessageCount(f, recursive: true),
                            subfolders: state.folderStore.subfolderCount(f, accountID: account.id))
                    }
                }
            }
        } else {
            // Synthetic container: the server exposes it only to hold children.
            Button("New Folder…") { newFolderName = ""; newFolderAccount = account }
            Button("New Subfolder…") {
                newFolderName = node.relativePath + "/"
                newFolderAccount = account
            }
        }
    }

    private func toggleFolder(_ id: String) {
        if folderExpanded.contains(id) { folderExpanded.remove(id) } else { folderExpanded.insert(id) }
        AppDefaults.store.set(Array(folderExpanded), forKey: Self.folderExpansionKey)
    }

    private static let folderExpansionKey = "folderExpanded"
    private static let myFoldersKey = "myFoldersExpanded"

    private static func loadFolderExpansion() -> Set<String> {
        Set(AppDefaults.store.stringArray(forKey: folderExpansionKey) ?? [])
    }

    /// "FOLDERS" header — with a right-justified ＋ to add a folder when a single
    /// account is in context.
    private var foldersHeader: some View {
        HStack(spacing: 4) {
            SectionHeaderToggle(title: "MAILBOXES", collapsed: sectionCollapsed("folders")) {
                toggleSection("folders")
            }
            Spacer()
            if case .account(let account) = folderContext {
                HoverIconButton(size: CGSize(width: 22, height: 20),
                                action: { newFolderName = ""; newFolderAccount = account }) {
                    Image(systemName: "plus").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                .help("New folder in “\(account.displayName)”")
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 2)
        .frame(maxWidth: .infinity)
    }

    /// Load the in-context account's folders if we haven't yet (called off-body).
    private func ensureContextFoldersLoaded() {
        if case .account(let account) = folderContext, folderStore.accountFolders[account.id] == nil {
            state.loadFolders(for: account)
        }
    }

    // MARK: - Drag & drop

    /// Move the dragged account into a container at a precise index (reorder).
    private func handleReorder(_ address: String, _ container: DropContainer, _ index: Int) {
        switch container {
        case .topLevel: state.moveAccount(address, toGroup: nil, at: index)
        case .group(let name):
            state.moveAccount(address, toGroup: name, at: index)
            expanded.insert(name)
        case .folders, .nests, .nestGroup, .groups, .sections, .smart, .tokenOptions, .templates, .templateFolders, .mailingLists, .mailingListFolders:
            break   // account drops never target these (accepts filter)
        }
    }

    /// Move the dragged account into a container (appended) — group/header drops.
    private func handleMoveInto(_ address: String, _ container: DropContainer) {
        switch container {
        case .topLevel: state.moveAccount(address, toGroup: nil)
        case .group(let name): state.moveAccount(address, toGroup: name); expanded.insert(name)
        case .folders, .nests, .nestGroup, .groups, .sections, .smart, .tokenOptions, .templates, .templateFolders, .mailingLists, .mailingListFolders:
            break   // never a move-into target
        }
    }

    /// A "drop into this container" ring (group header / ACCOUNTS header).
    @ViewBuilder private func containerRing(_ container: DropContainer) -> some View {
        RoundedRectangle(cornerRadius: Theme.controlRadius)
            .strokeBorder(Theme.accent, lineWidth: 2)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Theme.accent.opacity(0.12)))
            .opacity(dropContainerActive == container ? 1 : 0)
            .allowsHitTesting(false)
    }

    /// A container's "insert at the end" zone, drawn just below its last account row.
    private func tailZone(_ container: DropContainer, index: Int) -> some View {
        ReorderTail(container: container, count: index, drag: dragState,
                    accepts: { isAccountDragID($0) },
                    onMove: handleReorder)
    }

}

/// A folder + its message count, captured when a destructive folder action is
/// invoked so the confirmation alert can name the folder and the count.
/// Destructive-confirm wording for a folder, kept pure and out of the view so
/// the subfolder clause is unit-testable. That clause is the point: IMAP DELETE
/// takes the whole subtree, so a confirm naming only this folder's own mail
/// would understate what is about to be destroyed.
enum SidebarDeleteCopy {
    static func deleteMessage(count: Int, subfolders: Int) -> String {
        let mail = "\(count) message\(count == 1 ? "" : "s")"
        let subs = subfolders == 0 ? ""
            : ", its \(subfolders) subfolder\(subfolders == 1 ? "" : "s") and everything in them,"
        return "This removes the folder\(subs) and its \(mail) from the server and this Mac. This can't be undone."
    }
}

/// Makes a folder row drag-reorderable among its own siblings — and leaves a
/// SYNTHETIC container alone, since there is no maildir to reorder and no
/// persisted order entry to write.
private struct FolderRowReorder: ViewModifier {
    let node: FolderTreeNode
    let accountID: String
    let drag: SidebarDragState
    let index: Int
    let state: AppState

    func body(content: Content) -> some View {
        if node.isSynthetic {
            content
        } else {
            content.reorderable(id: node.id, container: .folders(accountID), index: index,
                                drag: drag,
                                accepts: { $0.hasPrefix("folder:") },
                                onMove: { id, _, idx in
                                    state.moveFolder(accountID: accountID, folderID: id, toIndex: idx)
                                })
        }
    }
}

private struct FolderConfirm: Identifiable {
    let folder: MailFolder
    let count: Int
    /// Subfolders that go with it (Delete only — IMAP DELETE and the local
    /// removeItem both take the subtree, so the confirm has to say so).
    var subfolders: Int = 0
    var id: String { folder.id }
}

/// The rename / empty / delete confirmation alerts for a folder, factored out of
/// `SidebarView.body` to keep that view's modifier chain type-checkable.
/// The rename / delete confirmations for a saved search, bundled in one modifier
/// (the sidebar body's alert chain is at the SwiftUI type-checker's limit).
private struct SavedSearchAlerts: ViewModifier {
    let state: AppState
    @Binding var renamingSearch: String?
    @Binding var searchRenameText: String
    @Binding var deletingSearch: String?

    func body(content: Content) -> some View {
        content
            .alert("Rename Nest", isPresented: Binding(
                get: { renamingSearch != nil },
                set: { if !$0 { renamingSearch = nil; searchRenameText = "" } }
            )) {
                TextField("Name", text: $searchRenameText)
                Button("Rename") {
                    if let name = renamingSearch { state.renameSavedSearch(name, to: searchRenameText) }
                    renamingSearch = nil; searchRenameText = ""
                }
                Button("Cancel", role: .cancel) { renamingSearch = nil; searchRenameText = "" }
            }
            .alert("Delete \u{201C}\(deletingSearch ?? "")\u{201D}?", isPresented: Binding(
                get: { deletingSearch != nil },
                set: { if !$0 { deletingSearch = nil } }
            )) {
                Button("Delete", role: .destructive) {
                    if let name = deletingSearch { state.deleteSavedSearch(name) }
                    deletingSearch = nil
                }
                Button("Cancel", role: .cancel) { deletingSearch = nil }
            } message: { Text("Only the nest is removed; the mail isn't affected.") }
    }
}

/// "Clear Fallen…" (BACKUPS.md §2.3's bulk escape hatch) — its own tiny
/// modifier rather than one more chained `.alert` on `core` (the SidebarView
/// lesson: that chain is already at the type-checker's limit).
private struct ClearFallenConfirm: ViewModifier {
    @Binding var clearing: Bool
    let clear: () -> Void

    func body(content: Content) -> some View {
        content.alert("Clear Fallen?", isPresented: $clearing) {
            Button("Delete Forever", role: .destructive) { clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Permanently deletes every message in Fallen — their vault copies are removed too. This can't be undone.")
        }
    }
}

private struct FolderActionAlerts: ViewModifier {
    let state: AppState
    @Binding var renamingFolder: MailFolder?
    @Binding var folderRenameText: String
    @Binding var emptyTarget: FolderConfirm?
    @Binding var deleteTarget: FolderConfirm?

    func body(content: Content) -> some View {
        content
            .alert("Rename Folder", isPresented: Binding(
                get: { renamingFolder != nil },
                set: { if !$0 { renamingFolder = nil; folderRenameText = "" } }
            )) {
                TextField("Folder name", text: $folderRenameText)
                Button("Rename") {
                    if let f = renamingFolder { state.renameFolder(f, to: folderRenameText) }
                    renamingFolder = nil; folderRenameText = ""
                }
                Button("Cancel", role: .cancel) { renamingFolder = nil; folderRenameText = "" }
            } message: { Text("Renames the folder on the server and this Mac on the next sync.") }
            .alert("Empty “\(emptyTarget?.folder.display ?? "")”?", isPresented: Binding(
                get: { emptyTarget != nil },
                set: { if !$0 { emptyTarget = nil } }
            )) {
                Button("Empty Folder", role: .destructive) {
                    if let t = emptyTarget { state.emptyFolder(t.folder) }
                    emptyTarget = nil
                }
                Button("Cancel", role: .cancel) { emptyTarget = nil }
            } message: {
                Text("This permanently deletes \(emptyTarget?.count ?? 0) message\(emptyTarget?.count == 1 ? "" : "s") in this folder. This can't be undone.")
            }
            .alert("Delete “\(deleteTarget?.folder.display ?? "")”?", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            )) {
                Button("Delete Folder", role: .destructive) {
                    if let t = deleteTarget { state.deleteFolder(t.folder) }
                    deleteTarget = nil
                }
                Button("Cancel", role: .cancel) { deleteTarget = nil }
            } message: {
                // The subfolder clause is the point: DELETE takes the whole
                // subtree server-side, so a confirm that named only this
                // folder's own mail would understate what is about to go.
                Text(SidebarDeleteCopy.deleteMessage(count: deleteTarget?.count ?? 0,
                                                     subfolders: deleteTarget?.subfolders ?? 0))
            }
    }
}

private struct SmartMailbox {
    let id: String, title: String, icon: String
    static let all = [
        SmartMailbox(id: "inbox", title: "Inbox", icon: "tray"),
        SmartMailbox(id: "unread", title: "Unread", icon: "envelope.badge"),
        SmartMailbox(id: "flagged", title: "Flagged", icon: "flag"),
        SmartMailbox(id: "spam", title: "Spam", icon: "xmark.bin"),
        SmartMailbox(id: "all", title: "All Mail", icon: "archivebox"),
    ]
}

/// One sidebar row: selectable, hover-highlighted, optional disclosure chevron
/// and a trailing ⋯ menu shown on hover.
/// Sidebar update-ready pill (Claude-Desktop style): two lines — "Relaunch to
/// update" over "v. X" — with the static brand bird as its mark. The whole pill
/// is one hit target (HoverRow → hover background + hand cursor, Rule #0); click
/// installs and relaunches. A hover ✕ dismisses without relaunching. Sits
/// directly above the pinned Settings row; persists until the user acts.
private struct UpdatePill: View {
    let version: String
    /// Already downloaded and staged — the whole pill is one click that relaunches.
    /// When false the update still has to be fetched, so the pill must ASK rather
    /// than promise a relaunch it can't deliver instantly.
    let isDownloaded: Bool
    let install: () -> Void
    let installOnQuit: () -> Void
    let dismiss: () -> Void

    var body: some View {
        Group { if isDownloaded { stagedPill } else { foundPill } }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            // --smoke render probe: an update pill that never appears is THE historical
            // failure mode of the update UI (see App/Updater.swift + SmokeTest).
            .onAppear { SmokeTest.updatePillDidRender = true }
    }

    /// Downloaded: one hit target, one outcome — "Relaunch to update" is literally
    /// true here (the bits are on disk; the click just swaps and relaunches).
    private var stagedPill: some View {
        HoverRow(onTap: install) {
            HStack(spacing: 8) {
                mark
                VStack(alignment: .leading, spacing: 1) {
                    Text("Relaunch to update")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.accent)
                    Text("v. \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
        } trailing: {
            dismissButton
        }
    }

    /// Found but not downloaded: no whole-row tap (it would have to mean one of two
    /// things), so the actions are explicit pills under the title.
    private var foundPill: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                mark
                VStack(alignment: .leading, spacing: 1) {
                    Text("Update available")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.accent)
                    Text("v. \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                dismissButton
            }
            HStack(spacing: 6) {
                TextPillButton(title: "Install now", tint: Theme.accent, filled: true, action: install)
                TextPillButton(title: "On quit", tint: .secondary, action: installOnQuit)
                    .help("Download now and install the next time you quit Vireo")
            }
            .padding(.leading, 30)   // aligns under the title, past the bird mark
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var mark: some View {
        VireoBirdMark(color: Theme.accent, animated: false, perch: false)
            .frame(width: 22, height: 19)
    }

    private var dismissButton: some View {
        Button(action: dismiss) { Image(systemName: "xmark") }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss until the next update")
    }
}

private struct SidebarRow: View {
    let title: String
    let icon: String?                // nil = no icon (grouped accounts w/ icons off)
    var iconColor: Color? = nil      // custom tint (Nest icons); nil = the default grey
    /// How the row is marked (`SidebarRowState.resolve`, 2026-10-02). No
    /// state draws a fill or an accent: `.active` and `.scope` sit at full
    /// strength, `.inactive` dims its label + icon to
    /// `Theme.sidebarInactiveScopeOpacity` (full again on hover), so the
    /// active row reads by contrast. `.active` tells VoiceOver "selected",
    /// `.scope` "Current scope". Utility rows (Settings, "Show N hidden")
    /// keep the default `.none`.
    var state: SidebarRowState = .none
    var badge: Int? = nil            // trailing count, right-aligned in one column
    /// What `badge` counts — drives its visual treatment (0.0.76) and whether
    /// the label goes bold (`SidebarCountKind.emphasizesLabel`). Mailbox,
    /// account, group, Nest and Flock counts are unread (the default);
    /// Snoozed/Reminders/Scheduled/Fallen count presence and pass `.total`.
    var badgeKind: SidebarCountKind = .unread
    /// Override for the count's `.help()` tooltip. nil uses
    /// `badgeKind.defaultHelp(count:)`.
    var badgeHelp: String? = nil
    var indent: CGFloat = 0
    var chevron: String? = nil
    /// Rotates the chevron 90° (expanded) with a quick spring — one glyph,
    /// animated, instead of a down/right swap (the 0.57 sweetness pass's
    /// first item, folded into the nest-groups branch).
    var chevronRotated: Bool = false
    var menu: AnyView? = nil
    let onTap: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 6) {
            // No leading chevron slot at all: every row's icon starts at the
            // same left edge, and expandable rows read "Personal ›" — the
            // chevron TRAILS the label (owner ruling 2026-08-02; member rows
            // still read deeper via their `indent` alone).
            if let icon {
                Image(systemName: icon)
                    .frame(width: 18)
                    .foregroundStyle(iconColor ?? Color.secondary)
                    .opacity(contentOpacity)
            }
            // Bold (semibold) means ONE thing: unread mail waits there
            // (2026-10-02). Active/scope rows without unread read medium;
            // their main mark is contrast (every other row dims).
            Text(title).lineLimit(1)
                .fontWeight(SidebarRowState.labelWeight(
                    isUnread: badgeKind.emphasizesLabel(count: badge),
                    isActiveOrScope: state.isActiveOrScope))
                .foregroundStyle(Color.primary)
                .opacity(contentOpacity)
                // The dimming is visual only; VoiceOver hears the marking here.
                .accessibilityAddTraits(state == .active ? .isSelected : [])
                .accessibilityValue(state == .scope ? "Current scope" : "")
            if let chevron {
                Image(systemName: chevron).font(.caption2)
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(chevronRotated ? 90 : 0))
                    .animation(SidebarDnD.spring, value: chevronRotated)
            }
            Spacer(minLength: 4)
            // ⋯ sits to the LEFT of the count so hovering never shifts the pill.
            if hovering, let menu {
                menu.foregroundStyle(.secondary)
            }
            if let badge, badge > 0 { countBadge(badge) }
        }
        .padding(.leading, 16 + indent).padding(.trailing, Theme.sidebarCountTrailingInset)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Full-bleed hover wash — no margin to the window edge (matches the
        // list/reader). No selection fill: the active row is marked by the
        // other rows dimming. Content leads at 16 (the chevron slot) to line
        // up with the headers.
        .background(hovering ? Color.secondary.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }

    /// Label + icon strength: `.inactive` rows dim, everything else (and any
    /// hovered row) is full strength. Counts never dim.
    private var contentOpacity: Double {
        SidebarRowState.contentOpacity(state: state, isHovering: hovering)
    }

    /// The trailing count. `.unread` is the accent-filled capsule (no row
    /// ever wears a fill or accent behind it); `.total` is a
    /// plain muted number, so the two meanings never look interchangeable
    /// (0.0.76). Every count gets a `.help()` naming exactly what it counts.
    ///
    /// One count COLUMN on every row type (2026-10-02): both kinds share the
    /// font, the 6pt inner padding and `Theme.sidebarCountMinWidth`, and every
    /// row shares `Theme.sidebarCountTrailingInset`, so a lone digit, a pill
    /// and a muted number all end on the same right edge.
    @ViewBuilder private func countBadge(_ count: Int) -> some View {
        Group {
            switch badgeKind {
            case .unread:
                Text("\(count)").font(.caption2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .frame(minWidth: Theme.sidebarCountMinWidth)
                    .background(Capsule().fill(Theme.accent))
            case .total:
                Text("\(count)").font(.caption2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .frame(minWidth: Theme.sidebarCountMinWidth)
            }
        }
        .help(badgeHelp ?? badgeKind.defaultHelp(count: count))
    }
}


/// Full-width collapsible section header (ACCOUNTS/NESTS): caption caps + a
/// rotating chevron, hover background + hand cursor (DESIGN Rule 0). Collapsed
/// state persists via the view's @AppStorage.
private struct CollapsibleSectionHeader: View {
    let title: String
    let collapsed: Bool
    /// One-line explanation shown on hover (`SidebarSectionCopy`). nil = no
    /// tooltip (an empty `.help` still draws a blank hover bubble, so this is
    /// applied only when there's real text).
    var help: String? = nil
    let toggle: () -> Void

    var body: some View {
        Group {
            if let help {
                SectionHeaderToggle(title: title, collapsed: collapsed, toggle: toggle)
                    .help(help)
            } else {
                SectionHeaderToggle(title: title, collapsed: collapsed, toggle: toggle)
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One crisp sentence per sidebar section — what it actually is and how it
/// differs from its neighbors. Design pass (0.0.76): "Nests" and "Flocks" give
/// the app personality, but a first-time reader can't tell from the names
/// alone that a Nest is YOUR saved search and a Flock is the ASSISTANT's
/// automatic sort — both land in the sidebar looking like siblings. Kept here,
/// not duplicated per call site, so the section headers and any future
/// onboarding copy describe them identically. See ReleaseNotes 0.0.58 ("Your
/// inbox sorts itself into flocks") and 0.0.68 ("A Nest is a saved search,
/// but it doesn't have to look like one") for the features' own introductions.
enum SidebarSectionCopy {
    static let accounts =
        "Accounts — the mail accounts you've connected, each with its own Inbox, Sent, and folders."
    static let nests =
        "Nests — your own saved searches, pinned here so any of them is one click away."
    static let flocks =
        "Flocks — mail the AI assistant automatically sorts by kind (Personal, Receipts, Travel, …), pulled from every account and folder."
}

/// The bare title+chevron toggle — embeddable in composite headers (FOLDERS
/// keeps its ＋ button beside it).
private struct SectionHeaderToggle: View {
    let title: String
    let collapsed: Bool
    let toggle: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 4) {
                Text(title).font(.caption2.weight(.semibold))
                    .foregroundStyle(hovering ? .primary : .secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 7, weight: .bold))
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if inside { if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true } }
            else if pushedCursor { NSCursor.pop(); pushedCursor = false }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

extension MailKind {
    /// The per-kind sidebar tint for a Flock nest row (owner ruling 2026-08-06:
    /// color the Flocks in the sidebar as identity anchors while the
    /// message-list summary glyph stays neutral). Keys into `NestStyle.palette`
    /// — the SAME curated, light/dark-aware vocabulary users pick for their own
    /// nests, so flocks and hand-styled nests can never disagree on what
    /// "blue" is (0.0.59 shipped raw system tints that matched nothing in the
    /// app; owner correction 2026-08-06). Notification stays neutral on
    /// purpose: automated noise shouldn't carry a badge of identity — and it
    /// keeps the eight kinds inside the seven-color palette.
    var nestColorKey: String? {
        switch self {
        case .personal:     return "blue"        // a human writing to you
        case .calendar:     return "amber"       // time & events
        case .security:     return "raspberry"   // the alarm-adjacent hue
        case .receipt:      return "green"       // money & orders
        case .travel:       return "violet"      // trips & reservations
        case .newsletter:   return "teal"        // things you read
        case .promotion:    return "orange"      // sales & offers
        case .notification: return nil           // automated noise — neutral, like an unstyled nest
        case .other:        return nil           // not a Flock; never rendered as a row
        }
    }

    /// Resolved palette color; nil renders SidebarRow's default grey.
    var nestColor: Color? { NestStyle.color(forKey: nestColorKey) }
}
