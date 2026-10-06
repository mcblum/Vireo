import SwiftUI

/// The FLOCKS section (#29 split out of `SidebarView`): the assistant's
/// mail-kind nests. Observes AppState (`llm`, the selection) and
/// `UnreadCounter` itself; the hidden-flock set and the Appearance toggle
/// are this section's own `@AppStorage` (nothing else in the sidebar reads
/// them).
struct SidebarFlocksSection: SidebarSectionView {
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
    @Binding var dropContainerActive: DropContainer?
    /// Hidden Flock slugs (comma-joined), persisted. View-level UI state: hiding a
    /// flock only hides its sidebar row — the `kind/*` tags and counts are untouched.
    @AppStorage("hiddenFlocks") private var hiddenFlocksCSV = ""
    /// Reveal the hidden flocks in place (the Folders "Show hidden" pattern).
    @State private var showHiddenFlocks = false
    /// Settings ▸ Appearance master toggle: off hides the whole FLOCKS section
    /// (and, with it, the summary-line glyph). Default on.
    @AppStorage(MailKind.showFlocksKey) private var showFlocks = true

    var body: some View {
        flocksSection(index: index)
    }

    private func isFlockHidden(_ kind: MailKind) -> Bool {
        hiddenFlocksCSV.split(separator: ",").map(String.init).contains(kind.rawValue)
    }
    private func setFlockHidden(_ kind: MailKind, _ hidden: Bool) {
        var set = Set(hiddenFlocksCSV.split(separator: ",").map(String.init))
        if hidden { set.insert(kind.rawValue) } else { set.remove(kind.rawValue) }
        hiddenFlocksCSV = set.sorted().joined(separator: ",")
    }

    // MARK: - Flocks section (AI mail-kind nests)

    /// The AI "Flocks": the built-in mail-kind nests (Personal, Receipt, …), present
    /// only when the assistant is configured (no kinds exist otherwise). Each row is a
    /// `kind:<slug>` selection backed by a `kind/<slug>` notmuch tag; individually
    /// hideable, with a Folders-style "Show N hidden" reveal to bring them back.
    @ViewBuilder private func flocksSection(index: Int) -> some View {
        if state.llm.isConfigured && showFlocks {
            CollapsibleSectionHeader(title: "FLOCKS", collapsed: collapsed,
                                     help: SidebarSectionCopy.flocks) { onToggleSection() }
                .modifier(ReorderGapVisuals(id: "section:flocks", container: .sections,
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
                    ForEach(MailKind.flocks, id: \.self) { kind in
                        if showHiddenFlocks || !isFlockHidden(kind)
                            || state.sidebarSelection == .kind(kind) {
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
        let route = SidebarRoute.kind(kind)
        let hidden = isFlockHidden(kind)
        return SidebarRow(title: kind.title, icon: kind.icon,
                          iconColor: kind.nestColor,
                          state: destinationMarking(route: route),
                          badge: unreadCounter.kindUnread[kind.rawValue]) {
            state.sidebarSelection = route
        }
        .opacity(hidden ? 0.45 : 1)
        .contextMenu {
            Button("Mark All as Read") { state.markAllRead(route: route) }
            Divider()
            Button(hidden ? "Show Flock" : "Hide Flock") { setFlockHidden(kind, !hidden) }
        }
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
