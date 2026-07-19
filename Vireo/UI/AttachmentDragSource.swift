import AppKit
import SwiftUI

/// AppKit drag source overlaid on an `AttachmentChip`'s click target: begins a
/// dragging session carrying a real `NSFilePromiseProvider` (SwiftUI's
/// `.draggable` can't — see AttachmentDragItem.swift) and forwards plain
/// clicks to the chip's open action.
///
/// It swallows mouse-downs for its whole frame, so overlay it on the click
/// target ONLY — anything with its own mouse handling (the chip's ⋯ menu)
/// must stay outside the overlay. Hover/`.help` on surrounding SwiftUI views
/// keep working (tracking areas are rect-based, not hit-test-based).
struct AttachmentDragSource: NSViewRepresentable {
    let item: AttachmentDragItem
    let onClick: () -> Void

    func makeNSView(context: Context) -> DragSourceView {
        let view = DragSourceView()
        view.item = item
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: DragSourceView, context: Context) {
        view.item = item
        view.onClick = onClick
    }

    final class DragSourceView: NSView, NSDraggingSource {
        var item: AttachmentDragItem?
        var onClick: () -> Void = {}

        /// Movement (pt) before a press becomes a drag instead of a click.
        private static let dragSlop: CGFloat = 4
        private static let dragIconSide: CGFloat = 32

        /// The press being disambiguated: set on mouse-down, cleared when it
        /// resolves into a drag (mouseDragged) or a click (mouseUp).
        private var pendingMouseDown: NSEvent?

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            pendingMouseDown = event
        }

        override func mouseDragged(with event: NSEvent) {
            guard let down = pendingMouseDown, let item else { return }
            let dx = event.locationInWindow.x - down.locationInWindow.x
            let dy = event.locationInWindow.y - down.locationInWindow.y
            guard hypot(dx, dy) > Self.dragSlop else { return }
            pendingMouseDown = nil

            let dragItem = NSDraggingItem(pasteboardWriter: AttachmentFilePromiseProvider(item: item))
            // File-icon drag image centered under the cursor (STYLEGUIDE:
            // never a position-less drag with only the system "+" cursor).
            let icon = NSWorkspace.shared.icon(for: item.contentType)
            icon.size = NSSize(width: Self.dragIconSide, height: Self.dragIconSide)
            let grab = convert(down.locationInWindow, from: nil)
            dragItem.setDraggingFrame(
                NSRect(x: grab.x - Self.dragIconSide / 2, y: grab.y - Self.dragIconSide / 2,
                       width: Self.dragIconSide, height: Self.dragIconSide),
                contents: icon)
            beginDraggingSession(with: [dragItem], event: down, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            if pendingMouseDown != nil { onClick() }
            pendingMouseDown = nil
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }
    }
}
