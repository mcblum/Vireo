import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// NSTextView-backed editor surface. Native editing, undo, IME, spellcheck —
/// wrapped with Vireo's typography and wired to the RichTextController.
///
/// File/image drops are handled at the AppKit layer (the text view is the drag
/// destination) — SwiftUI's `.onDrop` can't receive drags that land on top of an
/// NSViewRepresentable, so we own the dragging-destination protocol directly and
/// route the result back to SwiftUI via closures.
struct RichTextView: NSViewRepresentable {
    @ObservedObject var controller: RichTextController

    /// Height of the bottom "drop to attach" band, measured from the editor's
    /// bottom edge. Above it = the message body (image → inline).
    var attachBandHeight: CGFloat = 96
    /// (dragActive, overBody, isImage) while a file is dragged over the editor.
    var onDragChange: (Bool, Bool, Bool) -> Void = { _, _, _ in }
    /// An image dropped on the body → insert inline at the drop point.
    var onInlineImage: (Data, String) -> Void = { _, _ in }
    /// Anything dropped on the attach band (or a non-image) → attach.
    var onAttach: (ComposeAttachment) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // Build an explicit TextKit 1 stack with our layout manager so we can paint
        // code-block backgrounds. (The controller already touches `.layoutManager`,
        // which forces TextKit 1 compatibility anyway.)
        let storage = NSTextStorage()
        let layout = EditorLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)

        let tv = PMDropTextView(frame: .zero, textContainer: container)
        tv.dropHandler = context.coordinator
        tv.delegate = context.coordinator
        tv.isRichText = true
        // Spell check: red underlines + right-click suggestions while typing.
        // Automatic CORRECTION stays off — surprise rewrites in an email are
        // worse than typos; the underline points, the human decides.
        tv.isContinuousSpellCheckingEnabled = true
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 20, height: 18)
        tv.insertionPointColor = .controlAccentColor
        tv.isAutomaticQuoteSubstitutionEnabled = true
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        // The zero-frame init leaves maxSize at .zero, and the scroll view's
        // first layout then pins it at exactly the clip height (setFrameSize
        // grows maxSize to match). sizeToFit clamps growth there, so a long
        // body (e.g. a reply's quoted text) laid out past the visible area
        // never grew the document view — the scroller believed everything fit
        // and the tail was unreachable. Unbound the height (same recipe as
        // NSTextView.scrollableTextView()).
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                            height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.typingAttributes = [
            .font: EditorFont.body,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: BlockStyle.body.paragraphStyle(),
        ]
        // Own the drag types ourselves so we route drops to inline/attach instead
        // of NSTextView's default "insert file as attachment" behavior.
        tv.unregisterDraggedTypes()
        tv.registerForDraggedTypes(
            [.fileURL] + NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) })

        // ⌘K → Gmail-style link entry over the selection. Returns true to swallow.
        tv.linkHandler = { [weak controller] in controller?.beginLinkEntry() ?? false }

        // Load initial content (e.g. a reply's quoted text).
        let initial = controller.initialBody
        if initial.length > 0 { tv.textStorage?.setAttributedString(initial) }

        controller.textView = tv
        DispatchQueue.main.async { controller.refresh() }

        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self   // refresh closures
    }

    final class Coordinator: NSObject, NSTextViewDelegate, PMTextDropHandling {
        var parent: RichTextView
        init(_ parent: RichTextView) { self.parent = parent }

        // MARK: NSTextViewDelegate
        func textDidChange(_ notification: Notification) { parent.controller.handleTextChange() }
        func textViewDidChangeSelection(_ notification: Notification) {
            parent.controller.refresh()
            parent.controller.updateSlashState()   // moving the caret away closes the menu
        }
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            let c = parent.controller
            // While the slash menu is open it owns the arrow / Return / Tab / Esc keys.
            if c.slashVisible {
                switch commandSelector {
                case #selector(NSResponder.moveUp(_:)):       c.moveSlashSelection(-1); return true
                case #selector(NSResponder.moveDown(_:)):     c.moveSlashSelection(1);  return true
                case #selector(NSResponder.insertNewline(_:)),
                     #selector(NSResponder.insertTab(_:)):    c.commitSlashSelected();  return true
                case #selector(NSResponder.cancelOperation(_:)): c.dismissSlash();      return true
                default: break
                }
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                // Shift+Return → soft line break that keeps the current block style.
                let soft = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                return c.handleNewline(soft: soft)
            }
            // Some key-binding setups route Shift/Ctrl+Return here instead.
            if commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
                return c.handleNewline(soft: true)
            }
            if commandSelector == #selector(NSResponder.deleteBackward(_:)) {
                return c.handleDeleteBackward()
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                return c.handleMoveDown()
            }
            // Tab / Shift-Tab nest and un-nest list items. Outside a list these
            // return false, so Tab keeps its normal insert behavior.
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                return c.handleTab()
            }
            if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                return c.handleBacktab()
            }
            return false
        }

        // MARK: PMTextDropHandling
        func dragEntered(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> NSDragOperation {
            parent.onDragChange(true, isBody(tv, sender), isImage(sender))
            return .copy
        }
        func dragUpdated(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> NSDragOperation {
            parent.onDragChange(true, isBody(tv, sender), isImage(sender))
            return .copy
        }
        func dragExited(_ tv: PMDropTextView, _ sender: NSDraggingInfo?) {
            parent.onDragChange(false, true, false)
        }

        /// Whether the dragged item is an image (so the inline zone is offered).
        private func isImage(_ sender: NSDraggingInfo) -> Bool {
            let pb = sender.draggingPasteboard
            if let urls = pb.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL],
               let url = urls.first {
                return (try? url.resourceValues(forKeys: [.contentTypeKey]))?
                    .contentType?.conforms(to: .image) ?? false
            }
            return NSImage(pasteboard: pb) != nil
        }

        func performDrop(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> Bool {
            let toBody = isBody(tv, sender)
            let pb = sender.draggingPasteboard
            var handled = false

            if let urls = pb.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) as? [URL],
               !urls.isEmpty {
                for url in urls {
                    guard let data = try? Data(contentsOf: url) else { continue }
                    let mime = (try? url.resourceValues(forKeys: [.contentTypeKey]))?
                        .contentType?.preferredMIMEType ?? "application/octet-stream"
                    deliver(tv, sender, data: data, filename: url.lastPathComponent,
                            mime: mime, toBody: toBody)
                    handled = true
                }
            } else if let img = NSImage(pasteboard: pb),
                      let tiff = img.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) {
                deliver(tv, sender, data: png, filename: "image.png",
                        mime: "image/png", toBody: toBody)
                handled = true
            }

            parent.onDragChange(false, true, false)
            return handled
        }

        private func deliver(_ tv: PMDropTextView, _ sender: NSDraggingInfo,
                             data: Data, filename: String, mime: String, toBody: Bool) {
            if toBody, mime.hasPrefix("image/") {
                // Insert at the character nearest the drop point.
                let p = tv.convert(sender.draggingLocation, from: nil)
                let idx = tv.characterIndexForInsertion(at: p)
                tv.setSelectedRange(NSRange(location: idx, length: 0))
                parent.onInlineImage(data, mime)
            } else {
                parent.onAttach(ComposeAttachment(filename: filename, mimeType: mime, data: data))
            }
        }

        /// Above the bottom attach band = body zone. The text view is flipped
        /// (y grows downward), so the band is the lower `attachBandHeight` points
        /// of the visible area.
        private func isBody(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> Bool {
            let p = tv.convert(sender.draggingLocation, from: nil)
            return p.y < tv.visibleRect.maxY - parent.attachBandHeight
        }
    }
}

/// Bridges NSTextView's dragging-destination callbacks to the SwiftUI coordinator.
protocol PMTextDropHandling: AnyObject {
    func dragEntered(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> NSDragOperation
    func dragUpdated(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> NSDragOperation
    func dragExited(_ tv: PMDropTextView, _ sender: NSDraggingInfo?)
    func performDrop(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> Bool
}

/// NSTextView that forwards file/image drops to a handler instead of inserting
/// them as default text attachments.
final class PMDropTextView: NSTextView {
    weak var dropHandler: PMTextDropHandling?
    /// ⌘K handler (link entry). Returns true when it consumed the key.
    var linkHandler: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "k",
           linkHandler?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropHandler?.dragEntered(self, sender) ?? []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropHandler?.dragUpdated(self, sender) ?? []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropHandler?.dragExited(self, sender)
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropHandler?.performDrop(self, sender) ?? false
    }
}
