import SwiftUI

/// The NESTS section (#29 split out of `SidebarView`): Snoozed / Reminders /
/// Scheduled / Fallen and the unified nest + nest-group order. Observes
/// AppState (saved searches, nest groups, counts, the selection) and
/// `UnreadCounter` itself. The rename/delete/group state that only this
/// section presents lives here; the two values the column's empty-space
/// menu also sets ("New Nest Group") and Clear Fallen's flag (presented on
/// `SidebarView`'s body) arrive as bindings.
struct SidebarNestsSection: SidebarSectionView {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var unreadCounter: UnreadCounter
    @Environment(\.openWindow) private var openWindow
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
    @Binding var clearingFallen: Bool
    @Binding var showNewNestGroupPrompt: Bool
    @Binding var newNestGroupName: String
    @State private var renamingSearch: String?
    @State private var searchRenameText = ""
    @State private var deletingSearch: String?
    /// Nest-group state (the account-group pattern, name-keyed). `nestExpanded`
    /// is its own set so a nest group and an account group sharing a name
    /// never toggle together.
    @State private var nestExpanded: Set<String> = []
    @State private var renamingNestGroup: String?
    @State private var nestGroupRenameText = ""
    @State private var deletingNestGroup: String?
    @State private var iconPickingNestGroup: String?
    @State private var pendingNewNestGroupNest: String?   // nest awaiting a new group name
    @State private var iconPickingSearch: String?   // nest whose icon popover is up

    var body: some View {
        searchesSection(index: index)
    }

    /// "NESTS" — saved searches pinned from the search bar (a vireo keeps its
    /// mail in nests). Hidden until the first one exists; rows badge unread like
    /// any mailbox. Snoozed lives here too while anything sleeps — this section
    /// is ALWAYS visible, unlike the smart-mailbox list (which is the contextual
    /// bottom area and vanishes whenever an account/group is selected).
    @ViewBuilder private func searchesSection(index: Int) -> some View {
        if !state.savedSearches.isEmpty || !state.nestGroups.isEmpty
            || unreadCounter.snoozedCount > 0 || state.reminderCount > 0
            || state.scheduledSendCount > 0 || state.sidebarSelection == .scheduled
            || unreadCounter.fallenCount > 0 || state.sidebarSelection == .fallen {
            CollapsibleSectionHeader(title: "NESTS", collapsed: collapsed,
                                     help: SidebarSectionCopy.nests) { onToggleSection() }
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
                        moveSection(String(id.dropFirst("section:".count)), idx)
                    }))
            if !collapsed {
            Group {
                if unreadCounter.snoozedCount > 0 || state.sidebarSelection == .snoozed {
                    SidebarRow(title: "Snoozed", icon: "clock",
                               state: destinationMarking(route: .snoozed),
                               badge: unreadCounter.snoozedCount, badgeKind: .total) {
                        state.sidebarSelection = .snoozed
                    }
                }
                // Messages with a pending "Remind Me" — appears only while any
                // exist (the Snoozed pattern). Backed by an id-list query from
                // ReminderStore, since plain reminders touch no tags.
                if state.reminderCount > 0 || state.sidebarSelection == .reminders {
                    SidebarRow(title: "Reminders", icon: "bell",
                               state: destinationMarking(route: .reminders),
                               badge: state.reminderCount, badgeKind: .total) {
                        state.sidebarSelection = .reminders
                    }
                }
                // Send Later drafts waiting to fire (0.0.55) — the Snoozed
                // pattern again, but backed by ScheduledSendEngine's draft
                // records, not notmuch: MessageListView swaps in
                // ScheduledListView for this selection.
                if state.scheduledSendCount > 0 || state.sidebarSelection == .scheduled {
                    SidebarRow(title: "Scheduled", icon: "paperplane",
                               state: destinationMarking(route: .scheduled),
                               badge: state.scheduledSendCount, badgeKind: .total) {
                        state.sidebarSelection = .scheduled
                    }
                }
                // Fallen (BACKUPS.md §2.2): a built-in, undeletable/
                // unrenamable nest — like Snoozed/Reminders, not a SavedSearch —
                // shown only while non-empty (or currently open, so restoring
                // the last message doesn't yank the row out from under you).
                if unreadCounter.fallenCount > 0 || state.sidebarSelection == .fallen {
                    SidebarRow(title: "Fallen", icon: "questionmark.folder",
                               state: destinationMarking(route: .fallen),
                               badge: unreadCounter.fallenCount, badgeKind: .total) {
                        state.sidebarSelection = .fallen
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
                        Button("Mark All as Read") { state.markAllRead(route: .fallen) }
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

    /// One entry of the unified NESTS order: a Nest-group id renders the
    /// group header (+ expanded members and their tail); anything else is a
    /// loose nest's row. `index` is the entry's merged-list position — the
    /// gap/drop slot for BOTH drag kinds.
    @ViewBuilder private func nestOrderEntry(_ id: String, index i: Int) -> some View {
        if SidebarRoute(rawString: id)?.nestGroupName != nil {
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
        id.hasPrefix("nest:") && SidebarRoute(rawString: id)?.nestGroupName == nil
    }

    /// What the unified top-level container accepts: nests AND group headers —
    /// they interleave in one sequence.
    private func isTopLevelNestDragID(_ id: String) -> Bool {
        isNestDragID(id) || SidebarRoute(rawString: id)?.nestGroupName != nil
    }

    /// Slot-aware move within the NESTS section. `.nests` slots are positions
    /// in the UNIFIED sequence and take both drag kinds; `.nestGroup` slots
    /// are member positions and take nests only (the accepts filters).
    private func handleNestReorder(_ id: String, _ container: DropContainer, _ index: Int) {
        switch container {
        case .nests:
            if let name = SidebarRoute(rawString: id)?.nestGroupName {
                state.moveNestGroup(named: name, toIndex: index)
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
                route: group.route,
                holdsSelection: !isOpen && state.savedSearches(inNestGroup: group.name)
                    .contains { $0.route == state.sidebarSelection }),
            badge: unread,
            chevron: "chevron.right", chevronRotated: isOpen,
            menu: AnyView(nestGroupMenu(group))
        ) {
            state.sidebarSelection = group.route   // the members' union view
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
        .modifier(ReorderGapVisuals(id: group.id, container: .nests,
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
                guard let name = SidebarRoute(rawString: id)?.nestGroupName else { return }
                state.moveNestGroup(named: name, toIndex: idx)
            }))
        .contextMenu { nestGroupMenuItems(group) }   // most-specific menu wins
    }

    @ViewBuilder private func nestGroupMenuItems(_ group: NestGroup) -> some View {
        Button("Mark All as Read") { state.markAllRead(route: group.route) }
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
                   state: destinationMarking(route: saved.route),
                   badge: unreadCounter.savedSearchUnread[saved.name],
                   indent: indent) {
            state.sidebarSelection = saved.route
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
            Button("Mark All as Read") { state.markAllRead(route: saved.route) }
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
}
