import AppKit

/// Bridges NSTextView's dragging-destination callbacks to the SwiftUI coordinator.
protocol PMTextDropHandling: AnyObject {
    func dragEntered(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> NSDragOperation
    func dragUpdated(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> NSDragOperation
    func dragExited(_ tv: PMDropTextView, _ sender: NSDraggingInfo?)
    func performDrop(_ tv: PMDropTextView, _ sender: NSDraggingInfo) -> Bool
}

/// The compose body's text view. Owns three things AppKit doesn't give us:
///
/// 1. **Drops** — file/image drags route to inline-insert or attach, instead of
///    NSTextView's default "insert the file as an opaque attachment".
/// 2. **Inline image direct manipulation** — click to select, drag a corner to
///    resize, right-click for size presets. A stock `NSTextAttachment` is an
///    invisible one-character glyph: clicking it just parks the caret somewhere
///    nearby, which is why images used to feel unselectable.
/// 3. **Pasteboard adoption** — anything read from a pasteboard gets swept for
///    orphan attachments (see `InlineImageAdoption`).
final class PMDropTextView: NSTextView {
    weak var dropHandler: PMTextDropHandling?
    /// ⌘K handler (link entry). Returns true when it consumed the key.
    var linkHandler: (() -> Bool)?
    /// Inline-image geometry and commits. Weak: the controller outlives us.
    weak var imageController: RichTextController?

    // MARK: - Drop zones

    /// What to paint while a file is dragged over the editor. nil = nothing.
    struct DropZonePresentation: Equatable {
        var isImage: Bool
        var overBody: Bool
        var attachBandHeight: CGFloat
    }

    /// Drawn by the text view rather than by a SwiftUI overlay in the same
    /// ZStack. A SwiftUI sibling composites BENEATH the hosted text view's
    /// glyphs, so even a fully opaque zone fill left the message legible
    /// straight through the labels — the zones have to be painted after the
    /// glyphs, which only the text view itself can do.
    var dropZones: DropZonePresentation? {
        didSet {
            guard dropZones != oldValue else { return }
            setNeedsDisplay(visibleRect)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let zones = dropZones else { return }
        drawDropZones(zones)
    }

    private func drawDropZones(_ zones: DropZonePresentation) {
        let area = visibleRect.insetBy(dx: 8, dy: 8)
        guard area.width > 80, area.height > 60 else { return }
        guard zones.isImage else {
            drawZone(area, label: "Drop to attach", symbol: "paperclip", active: true)
            return
        }
        // Flipped coordinates: the attach band is the BOTTOM of the visible
        // area, i.e. the maxY side.
        let gap: CGFloat = 8
        let band = min(zones.attachBandHeight, area.height / 2)
        drawZone(NSRect(x: area.minX, y: area.minY,
                        width: area.width, height: area.height - band - gap),
                 label: "Drop image into the message", symbol: "photo", active: zones.overBody)
        drawZone(NSRect(x: area.minX, y: area.maxY - band, width: area.width, height: band),
                 label: "Drop to attach", symbol: "paperclip", active: !zones.overBody)
    }

    private func drawZone(_ rect: NSRect, label: String, symbol: String, active: Bool) {
        let path = NSBezierPath(roundedRect: rect, xRadius: Theme.radius, yRadius: Theme.radius)
        // Opaque base first — this is what hides the message underneath.
        NSColor.windowBackgroundColor.setFill()
        path.fill()
        Theme.accentNSColor.withAlphaComponent(active ? 0.16 : 0.06).setFill()
        path.fill()

        let border = path.copy() as! NSBezierPath
        border.lineWidth = 2
        border.setLineDash([6, 6], count: 2, phase: 0)
        Theme.accentNSColor.withAlphaComponent(active ? 1 : 0.35).setStroke()
        border.stroke()

        drawZoneLabel(label, symbol: symbol, in: rect, active: active)
    }

    private func drawZoneLabel(_ label: String, symbol: String, in rect: NSRect, active: Bool) {
        let tint = active ? Theme.accentNSColor : NSColor.secondaryLabelColor
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: tint,
        ]
        let text = label as NSString
        let textSize = text.size(withAttributes: attrs)

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        let iconSize = icon?.size ?? .zero
        let gap: CGFloat = iconSize.width > 0 ? 6 : 0

        var x = rect.midX - (iconSize.width + gap + textSize.width) / 2
        if let icon {
            let box = NSRect(x: x, y: rect.midY - iconSize.height / 2,
                             width: iconSize.width, height: iconSize.height)
            tinted(icon, tint).draw(in: box, from: .zero, operation: .sourceOver,
                                    fraction: 1, respectFlipped: true, hints: nil)
            x += iconSize.width + gap
        }
        text.draw(at: NSPoint(x: x, y: rect.midY - textSize.height / 2), withAttributes: attrs)
    }

    /// SF Symbols draw as template images; `NSImage.draw` ignores the current
    /// fill colour, so bake the tint into a copy.
    private func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    // MARK: - Keys

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "k",
           linkHandler?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Dragging destination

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

    // MARK: - Pasteboard

    /// Every paste, Paste and Match Style, Service, and RTF drag funnels through
    /// `readSelection`. Adopting here catches all of them at once.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let didRead = super.readSelection(from: pboard, type: type)
        guard didRead else { return false }
        // Next turn of the run loop: NSTextView is still inside its own read
        // here, and mutating the storage mid-read re-enters layout.
        DispatchQueue.main.async { [weak self] in
            self?.imageController?.adoptPastedAttachments()
            self?.refreshImageCursorRects()
        }
        return true
    }

    // MARK: - Plain text (0.0.86)

    /// Responder-chain actions: the context menu items below target them, and
    /// Edit ▸ Paste without Formatting / Remove Formatting send them to nil so
    /// they reach whichever composer has focus.
    @objc func pasteWithoutFormatting(_ sender: Any?) { imageController?.pasteWithoutFormatting() }
    @objc func removeFormatting(_ sender: Any?) { imageController?.removeFormatting() }

    /// Keep Edit ▸ Paste without Formatting / Remove Formatting in step with
    /// focus — they're enabled exactly while one of us is the key window's
    /// first responder (PlainTextFocus), in the composer AND in Settings.
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        PlainTextFocus.shared.refreshSoon()
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        PlainTextFocus.shared.refreshSoon()
        return resigned
    }

    /// A focused editor torn out of its window (compose closed, Settings pane
    /// switched) doesn't always resign first.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        PlainTextFocus.shared.refreshSoon()
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(pasteWithoutFormatting(_:)):
            return isEditable && NSPasteboard.general.string(forType: .string) != nil
        case #selector(removeFormatting(_:)):
            return isEditable && selectedRange().length > 0
        default:
            return super.validateMenuItem(item)
        }
    }

    /// The two items, right after the stock Paste (or at the end, if a future
    /// AppKit drops it).
    private func insertingPlainTextItems(into menu: NSMenu?) -> NSMenu? {
        guard let menu, imageController != nil else { return menu }
        let items = [
            NSMenuItem(title: "Paste without Formatting",
                       action: #selector(pasteWithoutFormatting(_:)), keyEquivalent: ""),
            NSMenuItem(title: "Remove Formatting",
                       action: #selector(removeFormatting(_:)), keyEquivalent: ""),
        ]
        var index = (menu.items.firstIndex { $0.action == #selector(paste(_:)) } ?? menu.items.count - 1) + 1
        for item in items {
            item.target = self
            menu.insertItem(item, at: index)
            index += 1
        }
        return menu
    }

    // MARK: - Insert Template context menu (0.0.55)

    /// The commands backing the open context menu's Insert Template items
    /// (NSMenuItem actions can't carry closures; tag = index into this).
    private var contextTemplateCommands: [SlashCommand] = []

    /// Append the submenu to the standard text menu (called from the ONE
    /// `menu(for:)` override's fall-through — the image-resize branch keeps
    /// its own dedicated menu).
    private func appendingTemplateMenu(to menu: NSMenu?) -> NSMenu? {
        // Composer-only: the template editors leave the provider nil.
        guard let commands = imageController?.slashTemplateProvider?(),
              !commands.isEmpty else { return menu }
        let m = menu ?? NSMenu()
        m.addItem(.separator())
        let parent = NSMenuItem(title: "Insert Template", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        contextTemplateCommands = commands
        for (i, command) in commands.enumerated() {
            let item = NSMenuItem(title: command.title,
                                  action: #selector(insertTemplateFromMenu(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.tag = i
            submenu.addItem(item)
        }
        parent.submenu = submenu
        m.addItem(parent)
        return m
    }

    @objc private func insertTemplateFromMenu(_ sender: NSMenuItem) {
        guard let controller = imageController,
              sender.tag < contextTemplateCommands.count else { return }
        contextTemplateCommands[sender.tag].run(controller)
    }

    // MARK: - Inline image selection + resize

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = inlineImageHit(at: point) else {
            super.mouseDown(with: event)
            notifyTokenClickIfNeeded()
            return
        }
        // A corner grab on the already-selected image starts a resize; anything
        // else on the image selects it, which is what makes the grabs appear.
        if selectedRange() == NSRange(location: hit.index, length: 1),
           let corner = InlineImageSizing.corner(at: point, in: hit.frame) {
            runResizeLoop(from: event, index: hit.index, corner: corner, startWidth: hit.frame.width)
            return
        }
        window?.makeFirstResponder(self)
        setSelectedRange(NSRange(location: hit.index, length: 1))
        refreshImageCursorRects()
    }

    /// Template-editor only (the handler is nil elsewhere): a plain click
    /// whose caret lands strictly INSIDE a {{token}} opens the builder widget.
    /// After super's tracking, so drags/selections behave normally — only a
    /// clean caret placement triggers it. Strict interior on purpose: a click
    /// at the boundary is just text editing next to the token.
    private func notifyTokenClickIfNeeded() {
        guard let handler = imageController?.tokenEditHandler else { return }
        let sel = selectedRange()
        guard sel.length == 0 else { return }
        for r in TemplateVariables.allTokenRanges(in: string)
        where sel.location > r.location && sel.location < NSMaxRange(r) {
            handler(r)
            return
        }
    }

    /// Modal drag loop. Runs the resize to completion rather than interleaving
    /// with NSTextView's own mouse tracking, which would otherwise try to extend
    /// a text selection underneath us.
    private func runResizeLoop(from event: NSEvent, index: Int,
                               corner: InlineImageSizing.Corner, startWidth: CGFloat) {
        guard let controller = imageController,
              let (_, cell) = controller.inlineImage(at: index) else { return }
        let anchorX = event.locationInWindow.x
        let containerWidth = controller.editorContentWidth
        var width = startWidth

        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            width = InlineImageSizing.draggedWidth(anchorWidth: startWidth,
                                                   dx: next.locationInWindow.x - anchorX,
                                                   corner: corner,
                                                   naturalWidth: cell.naturalSize.width,
                                                   containerWidth: containerWidth)
            controller.previewInlineImageWidth(at: index, width: width)
        }
        controller.commitInlineImageWidth(at: index, width: width)
        refreshImageCursorRects()
    }

    // MARK: - Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = inlineImageHit(at: point),
              let controller = imageController,
              let (payload, cell) = controller.inlineImage(at: hit.index) else {
            return appendingTemplateMenu(to: insertingPlainTextItems(into: super.menu(for: event)))
        }
        setSelectedRange(NSRange(location: hit.index, length: 1))

        let menu = NSMenu()
        for preset in InlineImageSizing.Preset.allCases {
            let item = NSMenuItem(title: preset.title,
                                  action: #selector(applyInlineImagePreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            let width = InlineImageSizing.width(for: preset,
                                                naturalWidth: cell.naturalSize.width,
                                                containerWidth: controller.editorContentWidth)
            item.state = Int(width.rounded()) == payload.displayWidth ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let remove = NSMenuItem(title: "Remove Image",
                                action: #selector(removeInlineImage(_:)), keyEquivalent: "")
        remove.target = self
        menu.addItem(remove)
        return menu
    }

    @objc private func applyInlineImagePreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = InlineImageSizing.Preset(rawValue: raw),
              let controller = imageController,
              let index = controller.selectedInlineImageIndex else { return }
        controller.applyInlineImagePreset(preset, at: index)
        refreshImageCursorRects()
    }

    @objc private func removeInlineImage(_ sender: NSMenuItem) {
        guard let controller = imageController,
              let index = controller.selectedInlineImageIndex else { return }
        controller.removeInlineImage(at: index)
        refreshImageCursorRects()
    }

    // MARK: - Cursors

    /// Pointing hand over every inline image (STYLEGUIDE Rule #0 — it's a
    /// grabbable object, not text), plus frame-resize cursors on the selected
    /// image's corners.
    override func resetCursorRects() {
        super.resetCursorRects()
        let images = visibleInlineImageFrames()
        for (_, frame) in images {
            addCursorRect(frame, cursor: .pointingHand)
        }
        guard let index = imageController?.selectedInlineImageIndex,
              let frame = images.first(where: { $0.index == index })?.frame else { return }
        for corner in InlineImageSizing.Corner.allCases {
            addCursorRect(InlineImageSizing.handleRect(corner, in: frame),
                          cursor: Self.resizeCursor(for: corner))
        }
    }

    func refreshImageCursorRects() {
        discardCursorRects()
        window?.invalidateCursorRects(for: self)
    }

    private static func resizeCursor(for corner: InlineImageSizing.Corner) -> NSCursor {
        if #available(macOS 15.0, *) {
            let position: NSCursor.FrameResizePosition
            switch corner {
            case .topLeft:     position = .topLeft
            case .topRight:    position = .topRight
            case .bottomLeft:  position = .bottomLeft
            case .bottomRight: position = .bottomRight
            }
            return .frameResize(position: position, directions: .all)
        }
        return .crosshair
    }

    // MARK: - Geometry

    struct InlineImageHit {
        let index: Int
        let frame: NSRect
    }

    /// The inline image under `point`, if any. Slop equal to a grab square so
    /// the corner handles — which straddle the image edge — stay catchable.
    func inlineImageHit(at point: NSPoint) -> InlineImageHit? {
        let slop = InlineImageSizing.handleSide
        return visibleInlineImageFrames()
            .first { $0.frame.insetBy(dx: -slop, dy: -slop).contains(point) }
            .map { InlineImageHit(index: $0.index, frame: $0.frame) }
    }

    /// Draw frames of the inline images currently laid out in the visible rect,
    /// in view coordinates. Scoped to what's visible so a long reply doesn't
    /// force layout of the whole body on every click.
    private func visibleInlineImageFrames() -> [(index: Int, frame: NSRect)] {
        guard let lm = layoutManager, let tc = textContainer, let ts = textStorage,
              ts.length > 0 else { return [] }
        let visibleGlyphs = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
        let visibleChars = lm.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        guard visibleChars.length > 0 else { return [] }

        var out: [(index: Int, frame: NSRect)] = []
        ts.enumerateAttribute(.pmInlineImage, in: visibleChars) { value, range, _ in
            guard value != nil else { return }
            for index in range.location..<NSMaxRange(range) {
                guard let frame = inlineImageFrame(at: index) else { continue }
                out.append((index, frame))
            }
        }
        return out
    }

    /// The exact rect the layout manager hands the cell as `cellFrame`, so hit
    /// tests line up with the grabs the cell painted. Derived the same way the
    /// layout manager derives it: line fragment origin + glyph location, with
    /// the cell sitting bottom-on-baseline.
    func inlineImageFrame(at index: Int) -> NSRect? {
        guard let lm = layoutManager, let ts = textStorage, index < ts.length,
              let attachment = ts.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment,
              let cell = attachment.attachmentCell as? InlineImageCell else { return nil }
        let glyph = lm.glyphIndexForCharacter(at: index)
        let line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let location = lm.location(forGlyphAt: glyph)
        let size = cell.cellSize()
        let offset = cell.cellBaselineOffset()
        let origin = textContainerOrigin
        return NSRect(x: line.minX + location.x + offset.x + origin.x,
                      y: line.minY + location.y + offset.y - size.height + origin.y,
                      width: size.width, height: size.height)
    }
}
