import SwiftUI
import AppKit

/// Claude-Desktop-style source list: accounts and expandable groups on top,
/// then the Folders section (smart mailboxes). Account rows have a hover ⋯ menu
/// (Move to Group / New Group / Top Level) and are drag-and-droppable into
/// groups or back to top.
struct SidebarView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var mailTicker: MailTicker   // per-sync bump → folder rescan + recount (#13)
    @Environment(\.openWindow) private var openWindow
    @State private var expanded: Set<String> = []
    /// Collapsed section ids ("accounts"/"folders"/"nests"), persisted across
    /// relaunches as a comma-joined string.
    @AppStorage("collapsedSidebarSections") private var collapsedSectionsCSV = ""
    /// The sections' display order (drag a header to rearrange), persisted.
    @AppStorage("sidebarSectionOrder") private var sectionOrderCSV = ""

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
    /// Expanded folder/label nodes, keyed by node id so a real folder and a
    /// synthetic container never toggle together. Persisted so a label tree
    /// doesn't re-collapse on every relaunch.
    @State private var folderExpanded: Set<String> = SidebarView.loadFolderExpansion()
    /// The user's own folders group — collapsible, persisted, defaults open.
    @State private var myFoldersExpanded: Bool =
        AppDefaults.store.object(forKey: "myFoldersExpanded") as? Bool ?? true
    @State private var newNestGroupName = ""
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

    var body: some View {
        core
            // The compose slab covers this column — no hover/clicks from under it
            // (gated inside the column, not on the split view — see ComposeCoveredGate).
            .modifier(ComposeCoveredGate())
            // Empty the window toolbar while a draft is up, so Refresh/Compose
            // stop floating above the panel. Mounted here rather than on the
            // root chain: it must outlive the panel to put the items back, and
            // VireoApp's chain is at the type-checker's limit.
            // (SidebarComposeToolbarHider observes ComposeModel itself — #29.)
            .background(SidebarComposeToolbarHider())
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
            // (SidebarUpdateSlot observes AppUpdater itself — #29.)
            SidebarUpdateSlot()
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
        .onChange(of: mailTicker.inboxVersion) { state.refreshLoadedFolders(); state.refreshUnreadCounts() }   // sync may add folders + change unread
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
    //
    // Each section is its own view (#29) observing what it reads — AppState
    // plus `UnreadCounter` (accounts/nests/flocks) or `FolderStore`
    // (mailboxes) — so a badge recount or folder scan re-renders the
    // section that shows it, not this column. Constructed in their own
    // functions so `core`'s chain type-checks exactly as before.

    private func accountsSection(index: Int) -> some View {
        SidebarAccountsSection(
            dragState: dragState, index: index, collapsed: sectionCollapsed("accounts"),
            onToggleSection: { toggleSection("accounts") },
            moveSection: { moveSection(id: $0, toIndex: $1) }, handleMoveInto: handleMoveInto,
            expanded: $expanded, dropContainerActive: $dropContainerActive,
            renamingAccount: $renamingAccount, renameText: $renameText,
            pendingNewGroupAccount: $pendingNewGroupAccount, deleteStep1: $deleteStep1,
            renamingGroup: $renamingGroup, renameGroupText: $renameGroupText,
            deletingGroup: $deletingGroup)
    }

    private func searchesSection(index: Int) -> some View {
        SidebarNestsSection(
            dragState: dragState, index: index, collapsed: sectionCollapsed("nests"),
            onToggleSection: { toggleSection("nests") },
            moveSection: { moveSection(id: $0, toIndex: $1) }, handleMoveInto: handleMoveInto,
            dropContainerActive: $dropContainerActive, clearingFallen: $clearingFallen,
            showNewNestGroupPrompt: $showNewNestGroupPrompt, newNestGroupName: $newNestGroupName)
    }

    private func flocksSection(index: Int) -> some View {
        SidebarFlocksSection(
            dragState: dragState, index: index, collapsed: sectionCollapsed("flocks"),
            onToggleSection: { toggleSection("flocks") },
            moveSection: { moveSection(id: $0, toIndex: $1) }, handleMoveInto: handleMoveInto,
            dropContainerActive: $dropContainerActive)
    }

    private func foldersSection(index: Int) -> some View {
        SidebarFoldersSection(
            dragState: dragState, index: index, collapsed: sectionCollapsed("folders"),
            onToggleSection: { toggleSection("folders") },
            moveSection: { moveSection(id: $0, toIndex: $1) }, handleMoveInto: handleMoveInto,
            dropContainerActive: $dropContainerActive,
            folderExpanded: $folderExpanded, myFoldersExpanded: $myFoldersExpanded,
            newFolderAccount: $newFolderAccount, newFolderName: $newFolderName,
            renamingFolder: $renamingFolder, folderRenameText: $folderRenameText,
            emptyTarget: $emptyTarget, deleteTarget: $deleteTarget)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionCollapsed(_ id: String) -> Bool {
        collapsedSectionsCSV.split(separator: ",").map(String.init).contains(id)
    }

    private func toggleSection(_ id: String) {
        var set = Set(collapsedSectionsCSV.split(separator: ",").map(String.init))
        if !set.insert(id).inserted { set.remove(id) }
        collapsedSectionsCSV = set.sorted().joined(separator: ",")
    }

    static let folderExpansionKey = "folderExpanded"
    static let myFoldersKey = "myFoldersExpanded"

    private static func loadFolderExpansion() -> Set<String> {
        Set(AppDefaults.store.stringArray(forKey: folderExpansionKey) ?? [])
    }

    /// Load the in-context account's folders if we haven't yet (called off-body).
    private func ensureContextFoldersLoaded() {
        if case .account(let account) = SidebarFolderContext.current(in: state),
           state.folderStore.accountFolders[account.id] == nil {
            state.loadFolders(for: account)
        }
    }

    // MARK: - Drag & drop

    /// Move the dragged account into a container (appended) — group/header drops.
    private func handleMoveInto(_ address: String, _ container: DropContainer) {
        switch container {
        case .topLevel: state.moveAccount(address, toGroup: nil)
        case .group(let name): state.moveAccount(address, toGroup: name); expanded.insert(name)
        case .folders, .nests, .nestGroup, .groups, .sections, .smart, .tokenOptions, .templates, .templateFolders, .mailingLists, .mailingListFolders:
            break   // never a move-into target
        }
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
