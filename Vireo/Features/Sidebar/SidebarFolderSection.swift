import SwiftUI

/// The MAILBOXES section (#29 split out of `SidebarView`): contextual to
/// the selection — an account's folder tree, a group's common folders, or
/// the smart mailboxes. Observes AppState and `FolderStore` itself (the
/// folder scans no longer re-render the whole column). Folder alert state is
/// presented on `SidebarView`'s body, so it arrives as bindings, as do the
/// persisted expansion sets (seeded from defaults once, in `SidebarView`).
struct SidebarFoldersSection: SidebarSectionView {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var folderStore: FolderStore
    @ObservedObject var dragState: SidebarDragState
    /// The section's position in the user's order (its reorder gap slot).
    let index: Int
    let collapsed: Bool
    let onToggleSection: () -> Void
    /// `SidebarView.moveSection(id:toIndex:)`.
    let moveSection: (_ id: String, _ toIndex: Int) -> Void
    /// `SidebarView.handleMoveInto` — append a dragged account to a container.
    let handleMoveInto: (String, DropContainer) -> Void
    @Binding var dropContainerActive: DropContainer?
    @Binding var folderExpanded: Set<String>
    @Binding var myFoldersExpanded: Bool
    @Binding var newFolderAccount: Account?
    @Binding var newFolderName: String
    @Binding var renamingFolder: MailFolder?
    @Binding var folderRenameText: String
    @Binding var emptyTarget: FolderConfirm?
    @Binding var deleteTarget: FolderConfirm?
    /// Smart-mailbox row order (drag to rearrange), persisted.
    @AppStorage("smartMailboxOrder") private var smartOrderCSV = ""

    var body: some View {
        foldersSection(index: index)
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

    private var folderContext: SidebarFolderContext { .current(in: state) }

    @ViewBuilder private func foldersSection(index: Int) -> some View {
        foldersHeader
            .modifier(ReorderGapVisuals(id: "section:folders", container: .sections,
                                        index: index, drag: dragState))
            .onDrop(of: [.text], delegate: SectionHeaderDropDelegate(
                index: index, drag: dragState, accountDropContainer: nil,
                containerActive: $dropContainerActive,
                onMoveAccountIn: handleMoveInto,
                onMoveSection: { id, _, idx in
                    moveSection(String(id.dropFirst("section:".count)), idx)
                }))
        if !collapsed {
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
                        AppDefaults.store.set(myFoldersExpanded, forKey: SidebarView.myFoldersKey)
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
                            accepts: { SidebarRoute(rawString: $0)?.isFolder == true },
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
                let route = SidebarRoute.groupFolder(common, group: group.name)
                SidebarRow(title: common.rawValue, icon: common.icon,
                           state: destinationMarking(route: route)) {
                    state.sidebarSelection = route
                }
            }
        case .none:
            let smart = orderedSmartMailboxes
            ForEach(Array(smart.enumerated()), id: \.element.id) { i, box in
                SidebarRow(title: box.title, icon: box.icon,
                           state: destinationMarking(route: box.route)) {
                    state.sidebarSelection = box.route
                }
                .reorderable(id: "smart:\(box.id)", container: .smart, index: i,
                             drag: dragState,
                             accepts: { $0.hasPrefix("smart:") },
                             onMove: { id, _, idx in
                                 moveSmartMailbox(id: String(id.dropFirst("smart:".count)), toIndex: idx)
                             })
                .contextMenu {
                    Button("Mark All as Read") { state.markAllRead(route: box.route) }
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
                       route: node.route,
                       holdsSelection: !isOpen && state.sidebarSelection
                           .map { node.descendantsContain(id: $0.rawString) } == true),
                   indent: CGFloat(node.depth) * Theme.sidebarMemberIndent,
                   chevron: hasChildren ? "chevron.right" : nil,
                   chevronRotated: isOpen) {
            state.sidebarSelection = node.route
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
        AppDefaults.store.set(Array(folderExpanded), forKey: SidebarView.folderExpansionKey)
    }

    /// "FOLDERS" header — with a right-justified ＋ to add a folder when a single
    /// account is in context.
    private var foldersHeader: some View {
        HStack(spacing: 4) {
            SectionHeaderToggle(title: "MAILBOXES", collapsed: collapsed) {
                onToggleSection()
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
}

/// What the bottom Folders section shows: a selected account's own folders,
/// a selected group's common folders, or (otherwise) the smart mailboxes.
/// The scope is read out of the selection by `SidebarScope` — the same
/// rule the ACCOUNTS rows use for their scope marking, so the row marked
/// as the scope and the folders listed here can never disagree. (A folder
/// or synthetic container keeps its account in context, or the tree would
/// collapse back to the smart mailboxes the moment a parent row was clicked.)
/// Shared by the section and `SidebarView.ensureContextFoldersLoaded`.
enum SidebarFolderContext: Equatable {
    case account(Account), group(MailGroup), none

    @MainActor static func current(in state: AppState) -> SidebarFolderContext {
        switch SidebarScope.current(in: state) {
        case .account(let id):
            return state.accounts.first(where: { $0.id == id }).map { .account($0) } ?? .none
        case .group(let name):
            return state.resolvedGroup(named: name).map { .group($0) } ?? .none
        case nil:
            return .none
        }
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
                                accepts: { SidebarRoute(rawString: $0)?.isFolder == true },
                                onMove: { id, _, idx in
                                    state.moveFolder(accountID: accountID, folderID: id, toIndex: idx)
                                })
        }
    }
}

private struct SmartMailbox {
    let route: SidebarRoute, title: String, icon: String
    /// The route's wire form — also the persisted smart-mailbox order key.
    var id: String { route.rawString }
    static let all = [
        SmartMailbox(route: .inbox, title: "Inbox", icon: "tray"),
        SmartMailbox(route: .unread, title: "Unread", icon: "envelope.badge"),
        SmartMailbox(route: .flagged, title: "Flagged", icon: "flag"),
        SmartMailbox(route: .spam, title: "Spam", icon: "xmark.bin"),
        SmartMailbox(route: .all, title: "All Mail", icon: "archivebox"),
    ]
}
