import AppKit

/// Inline images in the editor: insert at the caret, select, resize
/// (preview while dragging, commit on mouse-up), remove, and adopt pasted
/// attachments. Split out of RichTextController.swift (#9).
extension RichTextController {

    // MARK: - Inline images

    /// Width available to lay an image out in — the text container minus its
    /// line-fragment padding. An image wider than this can't be reached by the
    /// caret, so it's the ceiling for both insert and resize.
    var editorContentWidth: CGFloat {
        guard let tc = textView?.textContainer else { return InlineImageSizing.insertMaxWidth }
        let usable = tc.size.width - tc.lineFragmentPadding * 2
        return usable > 0 ? usable : InlineImageSizing.insertMaxWidth
    }

    /// Insert an image inline at the caret (shown in the body, sent as a `cid:`
    /// related part).
    func insertImage(data: Data, mimeType: String) {
        guard let tv = textView, let ts = tv.textStorage,
              let image = NSImage(data: data) else { return }
        // NSImage.size, not pixels: it's dpi-aware, so a @2x screenshot lays
        // out at its intended point size. The send-path scaler reasons in
        // pixels separately (it decodes the rep itself).
        let natural = image.size
        let width = InlineImageSizing.insertWidth(naturalWidth: natural.width,
                                                 containerWidth: editorContentWidth)
        let attachment = NSTextAttachment()
        attachment.attachmentCell = InlineImageCell(
            image: image,
            displaySize: InlineImageSizing.displaySize(forWidth: width, naturalSize: natural),
            naturalSize: natural)

        let run = NSMutableAttributedString(attachment: attachment)
        let full = NSRange(location: 0, length: run.length)
        // The run must carry the editor's text attributes: typing after an
        // attachment inherits ITS attributes, and a run with no foregroundColor
        // makes everything typed after the image default to black.
        run.addAttributes(tv.typingAttributes.filter { $0.key != .attachment }, range: full)
        let payload = PMInlineImage(cid: InlineImageAdoption.newCID(), mimeType: mimeType,
                                    data: data, displayWidth: Int(width.rounded()))
        run.addAttribute(.pmInlineImage, value: payload, range: full)
        let sel = tv.selectedRange()
        ts.replaceCharacters(in: sel, with: run)
        tv.setSelectedRange(NSRange(location: sel.location + run.length, length: 0))
        syncToDraft()
    }

    // MARK: - Inline image selection, resize, removal

    /// The payload + drawing cell of the inline image at `index`, if there is one.
    func inlineImage(at index: Int) -> (payload: PMInlineImage, cell: InlineImageCell)? {
        guard let ts = textView?.textStorage, index >= 0, index < ts.length,
              let payload = ts.attribute(.pmInlineImage, at: index, effectiveRange: nil) as? PMInlineImage,
              let attachment = ts.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment,
              let cell = attachment.attachmentCell as? InlineImageCell else { return nil }
        return (payload, cell)
    }

    /// Character index of the selected inline image — the selection is exactly
    /// its one character. Drives the format-bar and context-menu image commands.
    var selectedInlineImageIndex: Int? {
        guard let sel = textView?.selectedRange(), sel.length == 1,
              inlineImage(at: sel.location) != nil else { return nil }
        return sel.location
    }

    /// Relayout at a new width mid-drag. Deliberately does NOT touch the payload
    /// or the draft — a drag is one undoable edit, committed on mouse-up.
    func previewInlineImageWidth(at index: Int, width: CGFloat) {
        guard let tv = textView, let (_, cell) = inlineImage(at: index) else { return }
        cell.displaySize = InlineImageSizing.displaySize(forWidth: width, naturalSize: cell.naturalSize)
        cell.liveSizeLabel = "\(Int(width.rounded())) × \(Int(cell.displaySize.height))"
        relayoutInlineImage(at: index, in: tv)
    }

    /// Commit a width to the payload so it survives save, reopen, and send.
    func commitInlineImageWidth(at index: Int, width: CGFloat) {
        guard let tv = textView, let ts = tv.textStorage,
              let (payload, cell) = inlineImage(at: index) else { return }
        cell.liveSizeLabel = nil
        cell.displaySize = InlineImageSizing.displaySize(forWidth: width, naturalSize: cell.naturalSize)
        withEdit(ts, tv) {
            ts.addAttribute(.pmInlineImage, value: payload.withDisplayWidth(Int(width.rounded())),
                            range: NSRange(location: index, length: 1))
        }
        relayoutInlineImage(at: index, in: tv)
        syncToDraft()
    }

    func applyInlineImagePreset(_ preset: InlineImageSizing.Preset, at index: Int) {
        guard let (_, cell) = inlineImage(at: index) else { return }
        commitInlineImageWidth(at: index,
                               width: InlineImageSizing.width(for: preset,
                                                              naturalWidth: cell.naturalSize.width,
                                                              containerWidth: editorContentWidth))
    }

    func removeInlineImage(at index: Int) {
        guard let tv = textView, let ts = tv.textStorage, index < ts.length else { return }
        let range = NSRange(location: index, length: 1)
        guard tv.shouldChangeText(in: range, replacementString: "") else { return }
        withEdit(ts, tv) { ts.replaceCharacters(in: range, with: "") }
        tv.setSelectedRange(NSRange(location: index, length: 0))
        syncToDraft()
    }

    /// Redraw selection chrome when the selection moves on or off an image —
    /// see `lastSelectedImageIndex` for why AppKit won't do it for us.
    func imageSelectionChanged() {
        let current = selectedInlineImageIndex
        guard current != lastSelectedImageIndex, let tv = textView else { return }
        let length = tv.textStorage?.length ?? 0
        for index in [lastSelectedImageIndex, current].compactMap({ $0 }) where index < length {
            relayoutInlineImage(at: index, in: tv)
        }
        lastSelectedImageIndex = current
        (tv as? PMDropTextView)?.refreshImageCursorRects()
    }

    /// Convert attachments that arrived by ⌘V / Services / an RTF drag into real
    /// inline images. Called after any pasteboard read — see InlineImageAdoption
    /// for why this is a funnel rather than a per-entry-point interception.
    func adoptPastedAttachments() {
        guard !isMutating, let tv = textView, let ts = tv.textStorage else { return }
        let containerWidth = editorContentWidth
        var adopted = 0
        withEdit(ts, tv) { adopted = InlineImageAdoption.adopt(in: ts, containerWidth: containerWidth) }
        guard adopted > 0 else { return }
        tv.layoutManager?.invalidateLayout(forCharacterRange: NSRange(location: 0, length: ts.length),
                                           actualCharacterRange: nil)
        syncToDraft()
    }

    private func relayoutInlineImage(at index: Int, in tv: NSTextView) {
        let range = NSRange(location: index, length: 1)
        tv.layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
        tv.layoutManager?.invalidateDisplay(forCharacterRange: range)
        // The character-range invalidation covers the image's NEW rect only.
        // Chrome drawn at the previous size — and any text that reflowed —
        // lies outside it, and pixels where no glyph lives anymore are never
        // repainted, which left a staircase of stale ring fragments tracing
        // the drag path. Repaint the whole visible rect; it's user-gesture
        // frequency, not a hot path.
        tv.setNeedsDisplay(tv.visibleRect)
    }
}
