import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Sidebar drag-and-drop, placeholder-gap style (the Claude-Desktop feel):
/// while you drag, the rows animate APART to open a slot-sized gap where the
/// item would land — a dashed placeholder marks it — and the dragged row dims.
/// No insertion lines. One shared `SidebarDragState` per sidebar carries the
/// live drag; `reorderable(...)` bolts the whole behavior onto a row.

enum SidebarDnD {
    /// One sidebar row's rendered height (SidebarRow: body text + 5pt vertical
    /// padding). The gap opens to exactly this so the list reads as "your row
    /// will sit here", not "something squeezed in".
    static let rowHeight: CGFloat = 27
    static let gapHeight: CGFloat = 29
    static let spring = Animation.spring(response: 0.28, dampingFraction: 0.85)
}

/// A drop container in the sidebar: the top level (ungrouped accounts), a
/// named account group's members, the group STRIP itself (groups reordering
/// among each other), one account's folder list, the smart-mailbox list, the
/// Nests section — or the SECTION strip (whole sections reordering).
enum DropContainer: Equatable, Hashable {
    case topLevel
    case group(String)
    case groups
    case folders(String)   // account id
    case smart
    /// The NESTS section's ONE unified top-level sequence — loose nests and
    /// group headers interleave, so both nest and nestgroup drags target it
    /// (indexes are merged-list positions).
    case nests
    /// A named Nest group's members (indented under its header row).
    case nestGroup(String)
    case sections
    /// The token builder's choice-option list (TokenBuilderCard) — its own
    /// SidebarDragState instance, so its drags never touch the sidebar's.
    case tokenOptions
    /// The Templates pane's lists (own drag-state instance): items within a
    /// folder section (nil = top level), and the folder strip itself.
    case templates(String?)
    case templateFolders
    /// The Mailing Lists pane (0.0.69) — the Templates pane's shape exactly:
    /// lists within a folder section (nil = top level) + the folder strip.
    case mailingLists(String?)
    case mailingListFolders
}

/// An insertion point within a container — `index` is where the dragged item
/// would land (0 = before the first row, count = after the last). Drives the
/// placeholder gap.
struct DropSlot: Equatable {
    let container: DropContainer
    let index: Int
}

/// The one live drag (there's never more than one): what's dragged, where it
/// came from, and where it would land. Rows observe it to open their gap /
/// dim themselves.
@MainActor
final class SidebarDragState: ObservableObject {
    @Published var draggedID: String?
    @Published var slot: DropSlot?
    /// Where the dragged row currently sits — used to recognize NO-OP
    /// proposals (dropping an item right back where it is) so no gap opens.
    private(set) var origin: DropSlot?

    private var cancelWatch: Task<Void, Never>?

    /// A proposal that wouldn't move anything: the slot directly above or
    /// directly below the dragged row's own position.
    func isNoOp(_ slot: DropSlot) -> Bool {
        guard let origin else { return false }
        return slot.container == origin.container
            && (slot.index == origin.index || slot.index == origin.index + 1)
    }

    /// Whether the gap is VISUALLY open above `slot` — the single source of
    /// truth shared by rendering AND the delegates' pointer math (they must
    /// agree, or midpoint targeting skews by a gap height). No-op proposals
    /// render nothing.
    func gapOpen(at slot: DropSlot) -> Bool {
        draggedID != nil && self.slot == slot && !isNoOp(slot)
    }

    /// Called from `onDrag`. SwiftUI has NO callback for a drag that ends
    /// without a drop (Esc, released outside a target) — so watch the physical
    /// mouse button and clean up on release; a real drop cancels the watch via
    /// `end()` first (with a grace delay so `performDrop` always wins the race).
    func begin(_ id: String, origin: DropSlot) {
        draggedID = id
        self.origin = origin
        cancelWatch?.cancel()
        cancelWatch = Task { [weak self] in
            while NSEvent.pressedMouseButtons & 1 == 1 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled { return }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !Task.isCancelled { self?.end() }
        }
    }

    func end() {
        cancelWatch?.cancel()
        cancelWatch = nil
        withAnimation(SidebarDnD.spring) {
            draggedID = nil
            slot = nil
            origin = nil
        }
    }
}

/// The dashed slot marker drawn inside an open gap.
struct ReorderPlaceholder: View {
    var body: some View {
        RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(Theme.accent.opacity(0.10))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .strokeBorder(Theme.accent.opacity(0.45),
                                  style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
            .padding(.horizontal, 8)
            .allowsHitTesting(false)
    }
}

/// Shared pointer math for row targets: MIDPOINT insertion (top half of a row
/// proposes "before me", bottom half "after me") with compensation for the
/// row's own open gap, so any slot is reachable from either neighbor.
@MainActor
private func proposeRowSlot(container: DropContainer, index: Int,
                            location: CGPoint, drag: SidebarDragState) {
    let mySlot = DropSlot(container: container, index: index)
    // Our bounds include our own open gap (the drop target wraps the padded
    // row so the gap stays live) — subtract the RENDERED gap so the midpoint
    // test runs against the ROW. y < 0 = cursor in the gap itself → keep
    // proposing this slot (that's the landing zone).
    let gap: CGFloat = drag.gapOpen(at: mySlot) ? SidebarDnD.gapHeight : 0
    let y = location.y - gap
    let proposed = DropSlot(container: container,
                            index: y > SidebarDnD.rowHeight / 2 ? index + 1 : index)
    if drag.slot != proposed {
        withAnimation(SidebarDnD.spring) { drag.slot = proposed }
    }
}

/// Shared drop commit: run the move for a non-no-op target, then end the drag.
@MainActor
private func commitDrop(_ provider: NSItemProvider, target: DropSlot,
                        drag: SidebarDragState,
                        accepts: @escaping (String) -> Bool,
                        onMove: @escaping (String, DropContainer, Int) -> Void) {
    provider.loadObject(ofClass: NSString.self) { obj, _ in
        guard let s = obj as? String else { return }
        Task { @MainActor in
            if accepts(s), !drag.isNoOp(target) {
                withAnimation(SidebarDnD.spring) { onMove(s, target.container, target.index) }
            }
            drag.end()
        }
    }
}

/// Row drop target for the standard single-role case (accounts, folders,
/// nests). Deliberately does NOT clear the proposal in `dropExited`: exit
/// fires before the neighboring row's `dropUpdated`, and clearing there makes
/// the gap slam shut and reopen on every row crossing. The proposal only
/// moves (or dies with the drag via `SidebarDragState.end()`).
struct GapReorderDelegate: DropDelegate {
    let container: DropContainer
    let index: Int
    let drag: SidebarDragState
    let accepts: (String) -> Bool
    let onMove: (String, DropContainer, Int) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard let id = drag.draggedID else { return false }   // foreign drag (plain text, etc.)
        return accepts(id) && info.hasItemsConforming(to: [.text])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let id = drag.draggedID, accepts(id) else { return DropProposal(operation: .forbidden) }
        proposeRowSlot(container: container, index: index, location: info.location, drag: drag)
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let target = drag.slot ?? DropSlot(container: container, index: index)
        commitDrop(provider, target: target, drag: drag, accepts: accepts, onMove: onMove)
        return true
    }
}

/// The zone after a container's last row: proposes the end slot and IS the
/// gap when active (it grows to slot height with the placeholder inside).
struct ReorderTail: View {
    let container: DropContainer
    let count: Int
    @ObservedObject var drag: SidebarDragState
    let accepts: (String) -> Bool
    let onMove: (String, DropContainer, Int) -> Void

    private var active: Bool {
        drag.gapOpen(at: DropSlot(container: container, index: count))
    }

    var body: some View {
        Color.clear
            // At rest the tail is visually silent (2pt) — a standing 10pt strip
            // read as uneven row spacing between loose items and groups (owner
            // find 2026-08-02). It fattens to a catchable target only while a
            // drag is actually live.
            .frame(height: active ? SidebarDnD.gapHeight : (drag.draggedID != nil ? 10 : 2))
            .overlay { if active { ReorderPlaceholder().frame(height: SidebarDnD.gapHeight - 4) } }
            .contentShape(Rectangle())
            .onDrop(of: [.text], delegate: TailDropDelegate(
                slot: DropSlot(container: container, index: count),
                drag: drag, accepts: accepts, onMove: onMove))
            .animation(SidebarDnD.spring, value: active)
    }
}

private struct TailDropDelegate: DropDelegate {
    let slot: DropSlot
    let drag: SidebarDragState
    let accepts: (String) -> Bool
    let onMove: (String, DropContainer, Int) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard let id = drag.draggedID else { return false }
        return accepts(id) && info.hasItemsConforming(to: [.text])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let id = drag.draggedID, accepts(id) else { return DropProposal(operation: .forbidden) }
        if drag.slot != slot {
            withAnimation(SidebarDnD.spring) { drag.slot = slot }
        }
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        commitDrop(provider, target: slot, drag: drag, accepts: accepts, onMove: onMove)
        return true
    }
}

/// The gap VISUALS alone (dim while dragged, gap + placeholder above when
/// targeted, drag source) — no drop target, so rows with a custom delegate
/// (group rows serve two drag roles) can reuse the exact same look.
struct ReorderGapVisuals: ViewModifier {
    let id: String
    let container: DropContainer
    let index: Int
    @ObservedObject var drag: SidebarDragState

    private var gapAbove: CGFloat {
        drag.gapOpen(at: DropSlot(container: container, index: index)) ? SidebarDnD.gapHeight : 0
    }

    func body(content: Content) -> some View {
        content
            .opacity(drag.draggedID == id ? 0.35 : 1)
            .onDrag {
                drag.begin(id, origin: DropSlot(container: container, index: index))
                return NSItemProvider(object: id as NSString)
            }
            .padding(.top, gapAbove)
            .overlay(alignment: .top) {
                if gapAbove > 0 {
                    ReorderPlaceholder().frame(height: SidebarDnD.gapHeight - 4).padding(.top, 2)
                }
            }
            .animation(SidebarDnD.spring, value: gapAbove)
            .animation(.easeOut(duration: 0.12), value: drag.draggedID == id)
    }
}

extension View {
    /// Make a sidebar row draggable + a placeholder-gap reorder target.
    /// `accepts` filters by dragged id (e.g. only `folder:` ids in the folder
    /// list), so foreign drags never open gaps here.
    func reorderable(id: String, container: DropContainer, index: Int,
                     drag: SidebarDragState,
                     accepts: @escaping (String) -> Bool,
                     onMove: @escaping (String, DropContainer, Int) -> Void) -> some View {
        modifier(ReorderGapVisuals(id: id, container: container, index: index, drag: drag))
            .onDrop(of: [.text], delegate: GapReorderDelegate(
                container: container, index: index, drag: drag,
                accepts: accepts, onMove: onMove))
    }

    /// A TAIL reorder target: gap visuals + drop handling for the slot AFTER
    /// the last row, WITHOUT becoming a drag source itself (ReorderGapVisuals
    /// attaches onDrag — wrong for a trailing "Add …" control). The gap
    /// renders above this view exactly like a row's, so dragging past the end
    /// of a list shows where the item will land (2026-07-30 field find: the
    /// bottom slot accepted drops but showed nothing).
    func reorderTailTarget(container: DropContainer, index: Int,
                           drag: SidebarDragState,
                           accepts: @escaping (String) -> Bool,
                           onMove: @escaping (String, DropContainer, Int) -> Void) -> some View {
        modifier(ReorderTailGapVisuals(container: container, index: index, drag: drag))
            .onDrop(of: [.text], delegate: GapReorderDelegate(
                container: container, index: index, drag: drag,
                accepts: accepts, onMove: onMove))
    }
}

/// The drag-source-free half of ReorderGapVisuals — gap + placeholder only.
struct ReorderTailGapVisuals: ViewModifier {
    let container: DropContainer
    let index: Int
    @ObservedObject var drag: SidebarDragState

    private var gapAbove: CGFloat {
        drag.gapOpen(at: DropSlot(container: container, index: index)) ? SidebarDnD.gapHeight : 0
    }

    func body(content: Content) -> some View {
        content
            .padding(.top, gapAbove)
            .overlay(alignment: .top) {
                if gapAbove > 0 {
                    ReorderPlaceholder().frame(height: SidebarDnD.gapHeight - 4).padding(.top, 2)
                }
            }
            .animation(SidebarDnD.spring, value: gapAbove)
    }
}

/// True when the live drag is an ACCOUNT (bare address id — no known prefix).
/// Pure string check, callable from anywhere.
func isAccountDragID(_ id: String?) -> Bool {
    guard let id else { return false }
    // Folder, account-group and Nest-group rows drag their ROUTE id
    // (`MailFolder.id`, `MailGroup.id`, `NestGroup.id`) — decoded by the route
    // codec. NOTE: a Nest-group id does NOT match the "nest:" prefix
    // ("nestg…") — it needs its own exclusion or a dragged Nest-group header
    // reads as an account drag.
    let route = SidebarRoute(rawString: id)
    if route?.isFolder == true || route?.groupName != nil || route?.nestGroupName != nil { return false }
    return !id.hasPrefix("nest:")
        && !id.hasPrefix("section:") && !id.hasPrefix("smart:") && !id.hasPrefix("option:")
        && !id.hasPrefix("template:") && !id.hasPrefix("tfolder:")
        && !id.hasPrefix("mlist:") && !id.hasPrefix("mlfolder:")
}

/// Section headers serve TWO drags, like group rows: a SECTION drag reorders
/// the section strip (gap UX), and — on the ACCOUNTS header only
/// (`accountDropContainer = .topLevel`) — an ACCOUNT drag moves the account to
/// the top level (highlight ring), the long-standing behavior.
struct SectionHeaderDropDelegate: DropDelegate {
    let index: Int                              // this section's slot in the strip
    let drag: SidebarDragState
    let accountDropContainer: DropContainer?    // nil = the header takes no account drops
    @Binding var containerActive: DropContainer?
    let onMoveAccountIn: (String, DropContainer) -> Void
    let onMoveSection: (String, DropContainer, Int) -> Void

    private var isSectionDrag: Bool { drag.draggedID?.hasPrefix("section:") == true }

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.text]) else { return false }
        if isSectionDrag { return true }
        return accountDropContainer != nil && isAccountDragID(drag.draggedID)
    }

    func dropEntered(info: DropInfo) {
        if let c = accountDropContainer, isAccountDragID(drag.draggedID) { containerActive = c }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isSectionDrag {
            proposeRowSlot(container: .sections, index: index, location: info.location, drag: drag)
            return DropProposal(operation: .move)
        }
        if accountDropContainer != nil, isAccountDragID(drag.draggedID) {
            return DropProposal(operation: .move)
        }
        return DropProposal(operation: .forbidden)
    }

    func dropExited(info: DropInfo) {
        if let c = accountDropContainer, containerActive == c { containerActive = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let target = drag.slot ?? DropSlot(container: .sections, index: index)
        let accountDropContainer = self.accountDropContainer
        let onMoveAccountIn = self.onMoveAccountIn
        let onMoveSection = self.onMoveSection
        let drag = self.drag
        let clear = { self.containerActive = nil }
        provider.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String else { return }
            Task { @MainActor in
                if s.hasPrefix("section:") {
                    if !drag.isNoOp(target) {
                        withAnimation(SidebarDnD.spring) { onMoveSection(s, target.container, target.index) }
                    }
                } else if let c = accountDropContainer, isAccountDragID(s) {
                    onMoveAccountIn(s, c)
                }
                clear()
                drag.end()
            }
        }
        return true
    }
}

/// Group rows serve TWO drags at once, so they need one routing delegate
/// (stacked `.onDrop`s shadow each other): a GROUP drag reorders the group
/// strip (gap UX, `.groups` container), while an ACCOUNT drag drops INTO the
/// group (highlight ring + append — the long-standing behavior).
struct GroupRowDropDelegate: DropDelegate {
    let groupName: String
    let index: Int                       // this group's index in the strip
    let drag: SidebarDragState
    @Binding var containerActive: DropContainer?
    let onMoveAccountIn: (String, DropContainer) -> Void
    let onMoveGroup: (String, DropContainer, Int) -> Void

    private var isGroupDrag: Bool { drag.draggedID.flatMap(SidebarRoute.init(rawString:))?.groupName != nil }

    func validateDrop(info: DropInfo) -> Bool {
        (isGroupDrag || isAccountDragID(drag.draggedID)) && info.hasItemsConforming(to: [.text])
    }

    func dropEntered(info: DropInfo) {
        if isAccountDragID(drag.draggedID) { containerActive = .group(groupName) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isGroupDrag {
            proposeRowSlot(container: .groups, index: index, location: info.location, drag: drag)
            return DropProposal(operation: .move)
        }
        if isAccountDragID(drag.draggedID) { return DropProposal(operation: .move) }
        return DropProposal(operation: .forbidden)
    }

    func dropExited(info: DropInfo) {
        if containerActive == .group(groupName) { containerActive = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let target = drag.slot ?? DropSlot(container: .groups, index: index)
        let groupName = self.groupName
        let onMoveAccountIn = self.onMoveAccountIn
        let onMoveGroup = self.onMoveGroup
        let drag = self.drag
        let clear = { self.containerActive = nil }
        provider.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String else { return }
            Task { @MainActor in
                if SidebarRoute(rawString: s)?.groupName != nil {
                    if !drag.isNoOp(target) {
                        withAnimation(SidebarDnD.spring) { onMoveGroup(s, target.container, target.index) }
                    }
                } else if isAccountDragID(s) {
                    onMoveAccountIn(s, .group(groupName))
                }
                clear()
                drag.end()
            }
        }
        return true
    }
}

/// Nest-group rows serve TWO drags at once, exactly like account-group rows
/// (one routing delegate — stacked `.onDrop`s shadow each other): a
/// NESTGROUP drag reorders within the UNIFIED top-level sequence (gap UX,
/// `.nests` container — groups interleave among loose nests), while a NEST
/// drag drops INTO the group (highlight ring + append — the
/// TemplateFolderHeaderDelegate shape).
struct NestGroupRowDropDelegate: DropDelegate {
    let groupName: String
    let index: Int                       // this row's index in the MERGED top-level list
    let drag: SidebarDragState
    @Binding var containerActive: DropContainer?
    let onMoveNestIn: (String, String) -> Void          // (nest drag id, group name)
    let onMoveGroup: (String, DropContainer, Int) -> Void

    private var isGroupDrag: Bool { drag.draggedID.flatMap(SidebarRoute.init(rawString:))?.nestGroupName != nil }
    private var isNestDrag: Bool {
        guard let id = drag.draggedID else { return false }
        return id.hasPrefix("nest:") && SidebarRoute(rawString: id)?.nestGroupName == nil
    }

    func validateDrop(info: DropInfo) -> Bool {
        (isGroupDrag || isNestDrag) && info.hasItemsConforming(to: [.text])
    }

    func dropEntered(info: DropInfo) {
        if isNestDrag { containerActive = .nestGroup(groupName) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isGroupDrag {
            proposeRowSlot(container: .nests, index: index, location: info.location, drag: drag)
            return DropProposal(operation: .move)
        }
        if isNestDrag { return DropProposal(operation: .move) }
        return DropProposal(operation: .forbidden)
    }

    func dropExited(info: DropInfo) {
        if containerActive == .nestGroup(groupName) { containerActive = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let target = drag.slot ?? DropSlot(container: .nests, index: index)
        let groupName = self.groupName
        let onMoveNestIn = self.onMoveNestIn
        let onMoveGroup = self.onMoveGroup
        let drag = self.drag
        let clear = { self.containerActive = nil }
        provider.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String else { return }
            Task { @MainActor in
                if SidebarRoute(rawString: s)?.nestGroupName != nil {
                    if !drag.isNoOp(target) {
                        withAnimation(SidebarDnD.spring) { onMoveGroup(s, target.container, target.index) }
                    }
                } else if s.hasPrefix("nest:") {
                    withAnimation(SidebarDnD.spring) { onMoveNestIn(s, groupName) }
                }
                clear()
                drag.end()
            }
        }
        return true
    }
}

/// Drop target for a whole container (the ACCOUNTS header): moves the dragged
/// account into the container (appended) and highlights it. Only ACCOUNT
/// drags light it up — folder/nest/group drags are someone else's.
struct ContainerDropDelegate: DropDelegate {
    let container: DropContainer
    let drag: SidebarDragState
    @Binding var active: DropContainer?
    let onMoveInto: (String, DropContainer) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        isAccountDragID(drag.draggedID) && info.hasItemsConforming(to: [.text])
    }
    func dropEntered(info: DropInfo) { if isAccountDragID(drag.draggedID) { active = container } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func dropExited(info: DropInfo) { if active == container { active = nil } }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let container = self.container
        let onMoveInto = self.onMoveInto
        let drag = self.drag
        let clear = { self.active = nil }
        provider.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String, isAccountDragID(s) else { return }
            Task { @MainActor in onMoveInto(s, container); clear(); drag.end() }
        }
        return true
    }
}
