import SwiftUI

/// The ACCOUNTS section (#29 split out of `SidebarView`): the header (also
/// the drop-to-top-level target and section drag handle), All Accounts, the
/// loose accounts and the account groups. Observes AppState (accounts,
/// groups, the selection) and `UnreadCounter` (the badges) itself, plus the
/// live drag. The alert state lives on `SidebarView`'s body (one presenter
/// chain), so it arrives as bindings; the icon pickers are local.
struct SidebarAccountsSection: SidebarSectionView {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var unreadCounter: UnreadCounter
    @ObservedObject var dragState: SidebarDragState
    /// The section's position in the user's order (its reorder gap slot).
    let index: Int
    let collapsed: Bool
    let onToggleSection: () -> Void
    /// `SidebarView.moveSection(id:toIndex:)`.
    let moveSection: (_ id: String, _ toIndex: Int) -> Void
    /// `SidebarView.handleMoveInto` — append a dragged account to a container.
    let handleMoveInto: (String, DropContainer) -> Void
    @Binding var expanded: Set<String>
    @Binding var dropContainerActive: DropContainer?
    @Binding var renamingAccount: String?
    @Binding var renameText: String
    @Binding var pendingNewGroupAccount: String?
    @Binding var deleteStep1: String?
    @Binding var renamingGroup: String?
    @Binding var renameGroupText: String
    @Binding var deletingGroup: String?
    @State private var iconPickingAccount: String?  // account id, same pattern
    @State private var iconPickingGroup: String?    // group name, same pattern
    /// Appearance ▸ "Show icons for accounts in groups" — grouped rows can drop
    /// their icon so the member list reads tighter (the group header carries
    /// the visual identity). Loose top-level accounts always keep theirs.
    @AppStorage("pmShowGroupedAccountIcons") private var showGroupedAccountIcons = true

    var body: some View {
        accountsSection(index: index)
    }

    /// ACCOUNTS: header doubles as the "drop an account back to top level"
    /// target (ring) AND the section drag handle; content dims while the
    /// section itself is being dragged.
    @ViewBuilder private func accountsSection(index: Int) -> some View {
        let ungrouped = state.ungroupedAccounts
        CollapsibleSectionHeader(title: "ACCOUNTS", collapsed: collapsed,
                                 help: SidebarSectionCopy.accounts) { onToggleSection() }
            .overlay { containerRing(.topLevel) }
            .modifier(ReorderGapVisuals(id: "section:accounts", container: .sections,
                                        index: index, drag: dragState))
            .onDrop(of: [.text], delegate: SectionHeaderDropDelegate(
                index: index, drag: dragState, accountDropContainer: .topLevel,
                containerActive: $dropContainerActive,
                onMoveAccountIn: handleMoveInto,
                onMoveSection: { id, _, idx in
                    moveSection(String(id.dropFirst("section:".count)), idx)
                }))

        if !collapsed {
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
                                accepts: { SidebarRoute(rawString: $0)?.groupName != nil },
                                onMove: { id, _, idx in
                                    guard let name = SidebarRoute(rawString: id)?.groupName else { return }
                                    state.moveGroup(named: name, toIndex: idx)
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
                   state: scopeMarking(route: .account(account.id), rowScope: .account(account.id)),
                   badge: unreadCounter.accountUnread[account.id], indent: indent,
                   menu: AnyView(accountMenu(account))) {
            state.sidebarSelection = .account(account.id)   // show all the account's mail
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
            state: scopeMarking(route: group.route, rowScope: .group(AppState.allAccountsName)),
            badge: unreadCounter.groupUnread[AppState.allAccountsName]
        ) {
            state.sidebarSelection = .groupFolder(.inbox, group: AppState.allAccountsName)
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
    private func scopeMarking(route: SidebarRoute, rowScope: SidebarScope,
                              collapsedMemberIDs: [String] = []) -> SidebarRowState {
        SidebarRowState.resolve(
            isSelected: state.sidebarSelection == route,
            holdsSelection: SidebarRowState.holds(rowScope: rowScope,
                                                  currentScope: SidebarScope.current(in: state),
                                                  collapsedMemberIDs: collapsedMemberIDs),
            hasSelection: state.sidebarSelection != nil)
    }

    private func groupRow(_ group: MailGroup, index: Int) -> some View {
        let isOpen = expanded.contains(group.name)
        return SidebarRow(
            title: group.name, icon: group.icon ?? "rectangle.3.group",
            iconColor: NestStyle.color(forKey: group.color),
            state: scopeMarking(route: group.route, rowScope: .group(group.name),
                                collapsedMemberIDs: isOpen ? [] : group.accounts),
            badge: unreadCounter.groupUnread[group.name],
            chevron: "chevron.right", chevronRotated: isOpen,
            menu: AnyView(groupMenu(group))
        ) {
            // Default a group to its INBOX (not all of its mail), and highlight that
            // Inbox row in the Folders section. The group's gfolder selection still
            // resolves the Folders section to this group (folderContext == .group).
            state.sidebarSelection = .groupFolder(.inbox, group: group.name)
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
        .modifier(ReorderGapVisuals(id: group.id, container: .groups,
                                    index: index, drag: dragState))
        .onDrop(of: [.text], delegate: GroupRowDropDelegate(
            groupName: group.name, index: index, drag: dragState,
            containerActive: $dropContainerActive,
            onMoveAccountIn: handleMoveInto,
            onMoveGroup: { id, _, idx in
                guard let name = SidebarRoute(rawString: id)?.groupName else { return }
                state.moveGroup(named: name, toIndex: idx)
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

    private func toggle(_ name: String) {
        if expanded.contains(name) { expanded.remove(name) } else { expanded.insert(name) }
    }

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

    /// A container's "insert at the end" zone, drawn just below its last account row.
    private func tailZone(_ container: DropContainer, index: Int) -> some View {
        ReorderTail(container: container, count: index, drag: dragState,
                    accepts: { isAccountDragID($0) },
                    onMove: handleReorder)
    }
}
