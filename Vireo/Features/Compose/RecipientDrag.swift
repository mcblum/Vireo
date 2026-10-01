import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension UTType {
    /// Declared in project.yml (UTExportedTypeDeclarations).
    static let vireoRecipientChip = UTType(exportedAs: "io.nationalmachine.vireo.recipient-chip")
}

extension NSPasteboard {
    /// A composer recipient-chip drag. SwiftUI hands an `onDrag` item to
    /// AppKit as a FILE PROMISE, so every file-accepting target (the body
    /// editor, the panel's attach target) sees it as a file unless it checks
    /// for this first — field report: dropping a pill on the body attached it.
    var carriesRecipientChip: Bool {
        types?.contains(NSPasteboard.PasteboardType(UTType.vireoRecipientChip.identifier)) ?? false
    }
}

/// The chip being dragged between the composer's To / Cc / Bcc rows. One per
/// draft. The drop reads the chip from HERE; the pasteboard carries only a
/// private marker type.
///
/// Drops are resolved by FRAME, not by per-row `.onDrop`s: the slide-in
/// composer lives in an overlay, where an embedded NSViewRepresentable breaks
/// SwiftUI drop hit-testing (the reason file drops route through
/// ComposePanelDropDelegate) — per-row targets fired for Cc and Bcc and never
/// for To. Each row reports its frame in `coordinateSpace`; ONE surface-level
/// target maps the pointer to a row, so the three rows can't behave
/// differently.
final class RecipientDragState: ObservableObject {
    static let coordinateSpace = "recipientDrop"

    @Published private(set) var item: RecipientItem?
    @Published private(set) var source: RecipientSlot?
    /// The row the pointer is over, for the drop highlight.
    @Published private(set) var hoverRow: RecipientSlot?
    /// Row frames in `coordinateSpace`, written by the rows' GeometryReaders.
    var rowFrames: [RecipientSlot: CGRect] = [:]

    var isActive: Bool { item != nil }

    private var cancelWatch: Task<Void, Never>?

    /// Called from `onDrag`. SwiftUI has no callback for a drag that ends
    /// without a drop (Esc, released outside a row), so watch the mouse button
    /// and clean up on release — same approach as SidebarDragState. A real
    /// drop calls `end()` first; the grace delay lets `performDrop` win.
    @MainActor func begin(_ item: RecipientItem, from row: RecipientSlot) {
        self.item = item
        source = row
        cancelWatch?.cancel()
        cancelWatch = Task { @MainActor [weak self] in
            while NSEvent.pressedMouseButtons & 1 == 1 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled { return }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !Task.isCancelled { self?.end() }
        }
    }

    @MainActor func end() {
        cancelWatch?.cancel()
        cancelWatch = nil
        item = nil
        source = nil
        hoverRow = nil
    }

    func isDragging(_ candidate: RecipientItem) -> Bool {
        item.map { $0.matches(candidate) } ?? false
    }

    /// The row a drop at `location` would land in — nil over anything that
    /// isn't a row, and over the row the chip came from.
    func target(at location: CGPoint) -> RecipientSlot? {
        guard isActive else { return nil }
        return Self.row(at: location, frames: rowFrames, excluding: source)
    }

    static func row(at location: CGPoint, frames: [RecipientSlot: CGRect],
                    excluding source: RecipientSlot?) -> RecipientSlot? {
        RecipientSlot.allCases.first { $0 != source && (frames[$0]?.contains(location) ?? false) }
    }

    @MainActor func hover(_ row: RecipientSlot?) {
        if hoverRow != row { hoverRow = row }
    }

    /// What a dragged pill puts on the pasteboard: a marker of the private
    /// type, nothing a text field or another app would accept.
    static func itemProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.vireoRecipientChip.identifier,
                                            visibility: .ownProcess) { done in
            done(Data(), nil)
            return nil
        }
        return provider
    }
}

/// The surface-level chip drop. The slide-in panel's ComposePanelDropDelegate
/// forwards chip drags here; the pop-out window attaches it directly.
struct RecipientChipDropDelegate: DropDelegate {
    let draft: ComposeDraft
    private var drag: RecipientDragState { draft.recipientDrag }

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.vireoRecipientChip]) && drag.isActive
    }

    func dropEntered(info: DropInfo) { drag.hover(drag.target(at: info.location)) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let row = drag.target(at: info.location)
        drag.hover(row)
        return DropProposal(operation: row == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) { drag.hover(nil) }

    func performDrop(info: DropInfo) -> Bool {
        let item = drag.item
        let row = drag.target(at: info.location)
        drag.end()
        guard let item, let row else { return false }
        draft.move(item, to: row)
        return true
    }
}

private struct RecipientDropTarget: ViewModifier {
    let row: RecipientSlot
    @ObservedObject var drag: RecipientDragState

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { g in
                let frame = g.frame(in: .named(RecipientDragState.coordinateSpace))
                Theme.accent.opacity(drag.hoverRow == row ? 0.10 : 0)
                    .allowsHitTesting(false)
                    .onAppear { drag.rowFrames[row] = frame }
                    .onChange(of: frame) { drag.rowFrames[row] = $0 }
            })
            .onDisappear { drag.rowFrames[row] = nil }
            .animation(.easeOut(duration: 0.12), value: drag.hoverRow == row)
    }
}

extension View {
    /// Register a composer recipient row as a chip drop zone (its frame feeds
    /// RecipientChipDropDelegate) and tint the band while a chip hovers it.
    func recipientDropTarget(_ row: RecipientSlot, drag: RecipientDragState) -> some View {
        modifier(RecipientDropTarget(row: row, drag: drag))
    }
}
