import AppKit
import Combine

/// Bridges SwiftUI (format bar, markdown shortcuts) to the live NSTextView.
/// Owns formatting commands and publishes the active format at the caret so the
/// toolbar can highlight what's on.
@MainActor
final class RichTextController: ObservableObject {
    weak var textView: NSTextView?
    private weak var draft: ComposeDraft?
    private var isMutating = false

    @Published var activeInline: Set<InlineStyle> = []
    @Published var activeBlock: BlockStyle = .body

    // MARK: Slash-command menu state (driven by SlashCommands.swift; rendered by
    // SlashCommandMenu over the editor). The caret rect is in the editor scroll
    // view's content coordinates, which line up with the SwiftUI editor overlay.
    @Published var slashVisible = false
    @Published var slashQuery = ""
    @Published var slashSelection = 0
    @Published var slashCaretRect: CGRect?
    /// Height of the editor's VISIBLE area when the menu opened. Drives the
    /// palette's below/above placement — see SlashCommandMenu.
    @Published var slashViewportHeight: CGFloat = 0
    /// Character index of the "/" that opened the menu (what we delete on commit).
    var slashLocation = 0
    /// Dynamic insert-content commands for the slash menu — compose templates
    /// (0.0.55). Injected by the surface that owns the controller: ComposeView
    /// sets it (the controller stays AppState-free); the Signature/Template
    /// editors leave it nil, so a template can't insert into a template
    /// (recursion) or a signature. See DESIGN.md → Compose → slash commands.
    var slashTemplateProvider: (() -> [SlashCommand])?
    /// The footer fill flow's current highlight (temporary attributes — never
    /// dirties the text storage). Tracked so clearing can't leave paint behind.
    var highlightedTokenRanges: [NSRange] = []
    /// Template-EDITOR only (nil in the composer): a mouse click landing
    /// inside a {{token}} calls this with the token's range — the pane opens
    /// the builder widget there (clicking a clunky string beats editing one).
    var tokenEditHandler: ((NSRange) -> Void)?

    // MARK: ⌘K link-entry state (Gmail-style). Rendered by LinkEntryField over the
    // editor; the target range is captured when ⌘K is pressed so it survives the
    // editor losing first responder to the entry field.
    @Published var linkEntryVisible = false
    @Published var linkEntryRect: CGRect?
    private var linkTargetRange = NSRange(location: 0, length: 0)

    init(draft: ComposeDraft? = nil) { self.draft = draft }

    /// Initial content to load when the text view is first created.
    var initialBody: NSAttributedString { draft?.body ?? NSAttributedString() }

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

    /// Append a melted reply quote to the end of the body (0.0.55 "Edit as
    /// text"): the carried original's attribution + plain flattening as an
    /// editable quote block, landing where the band visually sat — below
    /// everything the user has. Programmatic mutation via `withEdit`, like
    /// every other editor command; the caller clears `draft.forwardedOriginal`.
    func appendMeltedQuote(_ quote: NSAttributedString) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let separator = NSAttributedString(string: "\n\n", attributes: DraftBody.bodyAttributes)
        withEdit(ts, tv) {
            let end = NSRange(location: ts.length, length: 0)
            let addition = NSMutableAttributedString(attributedString: separator)
            addition.append(quote)
            ts.replaceCharacters(in: end, with: addition)
        }
        syncToDraft()
    }

    /// Replace `range` with compose-assist output as body text, in one
    /// undoable step. Unlike the style commands, this DESTROYS user text the
    /// user may want back, so it goes through `shouldChangeText` — that call
    /// is what registers the replacement with the text view's undo manager.
    /// The range was captured when the verb was invoked; the user may have
    /// edited since, so it's clamped to the current length rather than
    /// trusted (worst case the proposal lands slightly off and ⌘Z fixes it).
    func applyAssistText(_ text: String, in range: NSRange) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let r = Self.clamped(range, toLength: ts.length)
        let run = NSAttributedString(string: text, attributes: DraftBody.bodyAttributes)
        guard tv.shouldChangeText(in: r, replacementString: run.string) else { return }
        withEdit(ts, tv) {
            ts.replaceCharacters(in: r, with: run)
        }
        tv.setSelectedRange(NSRange(location: r.location + run.length, length: 0))
        syncToDraft()
    }

    /// What rewrite verbs operate on: the selection, or the WHOLE draft body
    /// when nothing is selected. (Owner ruling 2026-08-15 — replaced the
    /// caret-paragraph Writing-Tools convention: "if no text is selected, the
    /// model should look at the whole draft text.")
    func rewriteTargetRange() -> NSRange {
        guard let tv = textView, let ts = tv.textStorage else { return NSRange(location: 0, length: 0) }
        let sel = tv.selectedRange()
        guard sel.length == 0 else { return sel }
        return NSRange(location: 0, length: (ts.string as NSString).length)
    }

    /// `range` pinned inside a storage of `length` — pure, test-pinned.
    nonisolated static func clamped(_ range: NSRange, toLength length: Int) -> NSRange {
        let location = min(max(0, range.location), length)
        let maxLen = length - location
        return NSRange(location: location, length: min(max(0, range.length), maxLen))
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

    /// Redraw selection chrome when the selection moves on or off an image.
    /// NSTextView only repaints the glyphs whose SELECTION highlighting changed
    /// — the ring and corner grabs are our own paint on top, so without this
    /// the old chrome lingers as partial stale lines around a deselected image.
    private var lastSelectedImageIndex: Int?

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

    // MARK: - Inline formatting

    func toggle(_ style: InlineStyle) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let range = tv.selectedRange()
        let turnOn = !isActive(style, at: range, in: ts)

        if range.length == 0 {
            applyToTyping(style, on: turnOn, tv: tv)
            refresh(); return
        }
        withEdit(ts, tv) {
            switch style {
            case .bold:          setTrait(.boldFontMask, on: turnOn, range: range, ts: ts)
            case .italic:        setTrait(.italicFontMask, on: turnOn, range: range, ts: ts)
            case .underline:     setLine(.underlineStyle, on: turnOn, range: range, ts: ts)
            case .strikethrough: setLine(.strikethroughStyle, on: turnOn, range: range, ts: ts)
            case .code:          setCode(on: turnOn, range: range, ts: ts)
            case .link:          break   // via applyLink(_:)
            }
        }
        refresh()
    }

    /// Link the current selection (FormatBar path). No-op with no selection.
    func applyLink(_ urlString: String) {
        guard let tv = textView, tv.selectedRange().length > 0 else { return }
        applyLink(urlString, range: tv.selectedRange())
    }

    /// Link an explicit range. With an empty range we insert the URL itself as the
    /// linked text (Gmail's behavior when ⌘K is pressed with nothing selected).
    func applyLink(_ urlString: String, range: NSRange) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized) else { return }
        let linkAttrs: [NSAttributedString.Key: Any] = [
            .link: url,
            .foregroundColor: Theme.accentNSColor,   // brand violet/raspberry, not system blue
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        withEdit(ts, tv) {
            if range.length == 0 {
                let run = NSMutableAttributedString(string: trimmed, attributes: linkAttrs)
                run.addAttribute(.font, value: EditorFont.body, range: NSRange(location: 0, length: run.length))
                ts.replaceCharacters(in: range, with: run)
                tv.setSelectedRange(NSRange(location: range.location + run.length, length: 0))
            } else {
                for (key, value) in linkAttrs { ts.addAttribute(key, value: value, range: range) }
            }
        }
        refresh(); syncToDraft()
    }

    // MARK: - ⌘K link entry

    /// ⌘K in the editor: capture the target range and surface the link field at the
    /// caret. Returns true when handled (so the key event is swallowed).
    @discardableResult
    func beginLinkEntry() -> Bool {
        guard let tv = textView else { return false }
        dismissSlash()
        linkTargetRange = tv.selectedRange()
        linkEntryRect = caretRect(at: linkTargetRange.location)
        linkEntryVisible = true
        return true
    }

    /// Commit the link field against the range captured at ⌘K time.
    func commitLinkEntry(_ urlString: String) {
        let range = linkTargetRange
        dismissLinkEntry()
        applyLink(urlString, range: range)
        textView?.window?.makeFirstResponder(textView)
    }

    func dismissLinkEntry() {
        guard linkEntryVisible else { return }
        linkEntryVisible = false
        linkEntryRect = nil
        // The entry field held keyboard focus — hand it back so Esc returns you
        // to typing instead of leaving focus wherever the responder chain lands.
        textView?.window?.makeFirstResponder(textView)
    }

    // MARK: - Plain text (0.0.86 — PlainFormatting)

    /// Paste the pasteboard's text with none of its own formatting, in the
    /// caret's block. Through `insertText` so it's one undoable edit.
    /// `pasteboard` is a seam: tests pass a private one, never the user's.
    func pasteWithoutFormatting(from pasteboard: NSPasteboard = .general) {
        guard let tv = textView, tv.isEditable,
              let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        dismissSlash()
        let plain = NSAttributedString(string: PlainFormatting.normalizedLineEndings(text),
                                       attributes: PlainFormatting.pasteAttributes(from: tv.typingAttributes))
        tv.insertText(plain, replacementRange: tv.selectedRange())
        tv.scrollRangeToVisible(tv.selectedRange())
    }

    /// Turn the selection back into plain body text. One replacement of the
    /// touched paragraphs, so a single ⌘Z restores every style and marker.
    func removeFormatting() {
        guard let tv = textView, tv.isEditable, let ts = tv.textStorage else { return }
        let range = tv.selectedRange()
        guard range.length > 0 else { return }
        let edit = PlainFormatting.removingFormatting(from: ts, in: range)
        guard tv.shouldChangeText(in: edit.span, replacementString: edit.replacement.string) else { return }
        withEdit(ts, tv) { ts.replaceCharacters(in: edit.span, with: edit.replacement) }
        tv.setSelectedRange(edit.selection)
        // Removing an item can split a numbered run — renumber what's left.
        renumberRuns(nearParagraphAt: edit.span.location)
        renumberRuns(nearParagraphAt: min(NSMaxRange(edit.selection), ts.length))
        refresh(); syncToDraft()
    }

    // MARK: - Block formatting

    func setBlock(_ block: BlockStyle) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let targetIsList = (block == .bulletList || block == .numberedList)
        var level = 0
        withEdit(ts, tv) {
            var para = (tv.string as NSString).paragraphRange(for: tv.selectedRange())
            let s = (tv.string as NSString).substring(with: para)
            let existing = ListMarker.parse(s)
            // Converting bullet↔numbered keeps the item's indent level; entering a
            // list from any other block starts at the top level.
            if targetIsList, existing != nil, isListParagraph(ts, para) {
                level = ListRenumberer.level(of: ts, at: para.location)
            }
            // Make the literal marker match the target block. The number/glyph is a
            // placeholder — the renumber pass below assigns the real one.
            let wanted = targetIsList
                ? ListMarker.prefix(isNumbered: block == .numberedList,
                                    number: existing?.number ?? 1, level: level)
                : ""
            if let existing, String(s.prefix(existing.length)) != wanted {
                ts.replaceCharacters(in: NSRange(location: para.location, length: existing.length), with: wanted)
            } else if existing == nil, !wanted.isEmpty {
                ts.replaceCharacters(in: NSRange(location: para.location, length: 0), with: wanted)
            }
            para = (tv.string as NSString).paragraphRange(for: NSRange(location: para.location, length: 0))
            ts.addAttribute(.paragraphStyle, value: block.paragraphStyle(level: level), range: para)
            ts.addAttribute(.pmBlock, value: block.rawValue, range: para)
            if targetIsList { ts.addAttribute(.pmListLevel, value: level, range: para) }
            else { ts.removeAttribute(.pmListLevel, range: para) }
            ts.addAttribute(.foregroundColor, value: block.textColor, range: para)
            // Re-base the font but keep any inline bold/italic.
            ts.enumerateAttribute(.font, in: para) { value, sub, _ in
                let cur = (value as? NSFont) ?? EditorFont.body
                let traits = NSFontManager.shared.traits(of: cur)
                var f = block.baseFont
                if traits.contains(.boldFontMask)   { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
                if traits.contains(.italicFontMask) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
                ts.addAttribute(.font, value: f, range: sub)
            }
        }
        // Carry the block into the caret's typing attributes too. On an empty line
        // there are no characters to attribute, so without this the heading/quote
        // style would silently do nothing until the user typed under it.
        let fm = NSFontManager.shared
        let curFont = (tv.typingAttributes[.font] as? NSFont) ?? EditorFont.body
        let traits = fm.traits(of: curFont)
        var typedFont = block.baseFont
        if traits.contains(.boldFontMask)   { typedFont = fm.convert(typedFont, toHaveTrait: .boldFontMask) }
        if traits.contains(.italicFontMask) { typedFont = fm.convert(typedFont, toHaveTrait: .italicFontMask) }
        var typing = tv.typingAttributes
        typing[.font] = typedFont
        typing[.paragraphStyle] = block.paragraphStyle(level: level)
        typing[.pmBlock] = block.rawValue
        typing[.pmListLevel] = targetIsList ? level : nil
        typing[.foregroundColor] = block.textColor
        typing[.pmCode] = nil
        typing[.backgroundColor] = nil
        tv.typingAttributes = typing
        refresh()
        // Entering OR leaving a list changes the run's shape — fix the numbering.
        renumberRuns(nearParagraphAt: tv.selectedRange().location)
    }

    // MARK: - Markdown shortcuts (block-start), run on each text change

    func handleTextChange() {
        closeLinkOnWhitespace()
        applyInlineShortcut()
        applyBlockShortcut()
        // Every edit funnels through one renumber pass, so deleting/pasting whole
        // items (which no key handler sees) still leaves the numbering correct.
        if !isMutating, let tv = textView { applyRenumber(around: tv.selectedRange().location) }
        updateSlashState()
        syncToDraft()
    }

    /// Typing a space at the end of a link ends the link (`LinkBoundary`).
    /// Without this, AppKit's carry-forward of `typingAttributes` kept every
    /// following word inside the `<a>` — see LinkBoundary for the why.
    private func closeLinkOnWhitespace() {
        guard !isMutating, let tv = textView, let ts = tv.textStorage else { return }
        let sel = tv.selectedRange()
        guard sel.length == 0, let range = LinkBoundary.runToClose(in: ts, caret: sel.location) else { return }
        let block = currentBlock(at: range, in: ts)
        withEdit(ts, tv) {
            for key in LinkBoundary.linkAttributes { ts.removeAttribute(key, range: range) }
            // Put the block's own ink back: removing `.foregroundColor` outright
            // would fall through to the default, which is wrong in dark mode and
            // wrong for a quote. Same restore `setBlock` performs.
            ts.addAttribute(.foregroundColor, value: block.textColor, range: range)
        }
        var typing = tv.typingAttributes
        for key in LinkBoundary.linkAttributes { typing.removeValue(forKey: key) }
        typing[.foregroundColor] = block.textColor
        tv.typingAttributes = typing
    }

    /// Inline markdown: when a closing delimiter is typed, wrap the run and
    /// drop the delimiters. Inner content can't contain the delimiter char,
    /// which avoids firing mid-typing (e.g. while building "**bold**").
    private func applyInlineShortcut() {
        guard !isMutating, let tv = textView, let ts = tv.textStorage else { return }
        let sel = tv.selectedRange()
        guard sel.length == 0, sel.location > 0 else { return }
        let ns = tv.string as NSString
        let para = ns.paragraphRange(for: NSRange(location: sel.location - 1, length: 0))
        let prefixLen = sel.location - para.location
        guard prefixLen > 1 else { return }
        let line = ns.substring(with: NSRange(location: para.location, length: prefixLen))

        let rules: [(String, InlineStyle)] = [
            ("\\*\\*([^*]+)\\*\\*$", .bold),
            ("~~([^~]+)~~$", .strikethrough),
            ("(?<!\\*)\\*([^*]+)\\*$", .italic),
            ("`([^`]+)`$", .code),
        ]
        for (pattern, style) in rules {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let lineNS = line as NSString
            guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: lineNS.length)),
                  m.range(at: 1).location != NSNotFound else { continue }
            let inner = lineNS.substring(with: m.range(at: 1))
            let startAbs = para.location + m.range.location
            withEdit(ts, tv) {
                ts.replaceCharacters(in: NSRange(location: startAbs, length: m.range.length), with: inner)
                applyStyle(style, on: true, range: NSRange(location: startAbs, length: (inner as NSString).length), ts: ts)
            }
            tv.setSelectedRange(NSRange(location: startAbs + (inner as NSString).length, length: 0))
            clearTypingStyles(tv)   // so following text isn't styled
            return
        }
    }

    private func applyStyle(_ style: InlineStyle, on: Bool, range: NSRange, ts: NSTextStorage) {
        switch style {
        case .bold:          setTrait(.boldFontMask, on: on, range: range, ts: ts)
        case .italic:        setTrait(.italicFontMask, on: on, range: range, ts: ts)
        case .underline:     setLine(.underlineStyle, on: on, range: range, ts: ts)
        case .strikethrough: setLine(.strikethroughStyle, on: on, range: range, ts: ts)
        case .code:          setCode(on: on, range: range, ts: ts)
        case .link:          break
        }
    }

    private func clearTypingStyles(_ tv: NSTextView) {
        var attrs = tv.typingAttributes
        let fm = NSFontManager.shared
        if (attrs[.pmCode] as? Bool) == true {
            attrs[.font] = EditorFont.body
        } else if let f = attrs[.font] as? NSFont {
            attrs[.font] = fm.convert(fm.convert(f, toNotHaveTrait: .boldFontMask), toNotHaveTrait: .italicFontMask)
        }
        attrs[.underlineStyle] = nil
        attrs[.strikethroughStyle] = nil
        attrs[.pmCode] = nil
        attrs[.backgroundColor] = nil
        tv.typingAttributes = attrs
    }

    private func applyBlockShortcut() {
        guard !isMutating, let tv = textView, let ts = tv.textStorage, ts.length > 0 else { return }
        let sel = tv.selectedRange()
        let nsText = tv.string as NSString
        let para = nsText.paragraphRange(for: NSRange(location: max(0, sel.location - 1), length: 0))
        let line = nsText.substring(with: para)
        for (prefix, block) in MarkdownShortcut.blockPrefixes where line.hasPrefix(prefix) {
            withEdit(ts, tv) {
                ts.replaceCharacters(in: NSRange(location: para.location, length: prefix.count), with: "")
            }
            tv.setSelectedRange(NSRange(location: para.location, length: 0))
            setBlock(block)
            break
        }
    }

    func syncToDraft() {
        guard let tv = textView else { return }
        draft?.body = tv.attributedString()
    }

    /// Handle Return in the editor. A plain Return escapes a heading/quote back to
    /// body, continues or exits a list, or falls through for body. `soft` (Shift+
    /// Return) always inserts a line break that keeps the current block's
    /// formatting. Returns true if handled.
    func handleNewline(soft: Bool = false) -> Bool {
        guard let tv = textView, let ts = tv.textStorage, tv.selectedRange().length == 0 else { return false }
        let ns = tv.string as NSString
        let caret = min(tv.selectedRange().location, ns.length)
        // Paragraph at the caret. Using the caret directly (not caret-1) keeps this
        // correct when the caret sits at the start of an empty line after a newline.
        let para = ns.paragraphRange(for: NSRange(location: caret, length: 0))
        let lineText = ns.substring(with: para).trimmingCharacters(in: .newlines)

        // Current block: from the paragraph's text when it has any, else from the
        // caret's typing attributes (an empty styled line carries the style only there).
        let block: BlockStyle = {
            if para.length > 0,
               let raw = ts.attribute(.pmBlock, at: para.location, effectiveRange: nil) as? String,
               let b = BlockStyle(rawValue: raw) { return b }
            if let raw = tv.typingAttributes[.pmBlock] as? String, let b = BlockStyle(rawValue: raw) { return b }
            return .body
        }()

        // A code block is one paragraph with U+2028 line separators, so both plain
        // and soft Return add a line *within* the block. Plain Return on an empty
        // line exits to body; soft Return always stays (lets you keep blank lines).
        if block == .codeBlock {
            return newlineInCodeBlock(soft: soft, caret: caret, para: para, ns: ns, ts: ts, tv: tv)
        }

        // Shift+Return → soft line break (U+2028): a tight new line *within* the
        // current paragraph, so it keeps the block style and skips the paragraph
        // spacing. This is the "Thank you,⏎Matt" sign-off line, vs. a full Return
        // which starts a new, clearly-spaced paragraph.
        if soft {
            withEdit(ts, tv) {
                ts.replaceCharacters(in: NSRange(location: caret, length: 0), with: Self.lineSeparator)
            }
            tv.setSelectedRange(NSRange(location: caret + 1, length: 0))
            syncToDraft()
            return true
        }

        switch block {
        case .body, .small:
            return false   // default newline; body and fine print continue

        case .heading1, .heading2, .quote:
            // Always drop back to body. An empty styled line resets in place; a line
            // with text opens a body line below it. The new "\n" is given body
            // attributes so the empty line below renders (and types) as body — without
            // it, the text view re-derives the heading style from the preceding char.
            if lineText.isEmpty {
                setBlock(.body)
            } else {
                withEdit(ts, tv) {
                    ts.replaceCharacters(in: NSRange(location: caret, length: 0),
                                         with: NSAttributedString(string: "\n", attributes: bodyAttributes()))
                }
                tv.setSelectedRange(NSRange(location: caret + 1, length: 0))
                setBlock(.body)
            }
            syncToDraft()
            return true

        case .bulletList, .numberedList:
            return continueOrExitList(block: block, para: para, lineText: lineText, caret: caret, ts: ts, tv: tv)

        case .codeBlock:
            return false   // handled above
        }
    }

    /// The line separator used between visual lines inside a code block, so the
    /// whole block stays one paragraph (one chip, one set of outer margins).
    static let lineSeparator = "\u{2028}"

    /// Return inside a code block. Continues the block with a U+2028 line break;
    /// plain Return on an empty visual line exits to body.
    private func newlineInCodeBlock(soft: Bool, caret: Int, para: NSRange,
                                    ns: NSString, ts: NSTextStorage, tv: NSTextView) -> Bool {
        let sep = unichar(0x2028)
        let nl = unichar(0x0A)
        // Bounds of the current visual line within the paragraph.
        var lineStart = caret
        while lineStart > para.location, ns.character(at: lineStart - 1) != sep { lineStart -= 1 }
        var lineEnd = caret
        let limit = para.location + para.length
        while lineEnd < limit, ns.character(at: lineEnd) != sep, ns.character(at: lineEnd) != nl { lineEnd += 1 }
        let lineEmpty = (lineStart == lineEnd)

        // Plain Return on an empty line → leave the block.
        if !soft && lineEmpty {
            if lineStart > para.location, ns.character(at: lineStart - 1) == sep {
                // Drop the trailing separator and open a body line after the block.
                withEdit(ts, tv) {
                    ts.replaceCharacters(in: NSRange(location: lineStart - 1, length: 1), with: "")
                    ts.replaceCharacters(in: NSRange(location: lineStart - 1, length: 0),
                                         with: NSAttributedString(string: "\n", attributes: bodyAttributes()))
                }
                tv.setSelectedRange(NSRange(location: lineStart, length: 0))
                setBlock(.body)
            } else {
                setBlock(.body)   // a one-line empty code block → just convert in place
            }
            syncToDraft()
            return true
        }

        // Otherwise continue the block on a new visual line.
        withEdit(ts, tv) {
            ts.replaceCharacters(in: NSRange(location: caret, length: 0),
                                 with: NSAttributedString(string: Self.lineSeparator, attributes: codeBlockAttributes()))
        }
        tv.setSelectedRange(NSRange(location: caret + 1, length: 0))
        syncToDraft()
        return true
    }

    /// Down arrow at the very end of a code/list/quote block that is the last content
    /// in the message → drop out into a fresh body line below. Otherwise let the
    /// normal caret movement happen (which exits the block on its own).
    func handleMoveDown() -> Bool {
        guard let tv = textView, let ts = tv.textStorage, tv.selectedRange().length == 0 else { return false }
        let ns = tv.string as NSString
        let caret = tv.selectedRange().location
        guard ns.length > 0, caret == ns.length else { return false }   // only at the very end
        let para = ns.paragraphRange(for: NSRange(location: caret - 1, length: 0))
        let raw = ts.attribute(.pmBlock, at: para.location, effectiveRange: nil) as? String
        guard let block = raw.flatMap(BlockStyle.init),
              block == .codeBlock || block == .quote || block == .bulletList || block == .numberedList
        else { return false }
        withEdit(ts, tv) {
            ts.replaceCharacters(in: NSRange(location: ns.length, length: 0),
                                 with: NSAttributedString(string: "\n", attributes: bodyAttributes()))
        }
        tv.setSelectedRange(NSRange(location: ts.length, length: 0))
        setBlock(.body)
        syncToDraft()
        return true
    }

    /// Code-block attributes for a freshly inserted line, so it joins the block.
    private func codeBlockAttributes() -> [NSAttributedString.Key: Any] {
        [.font: EditorFont.mono,
         .foregroundColor: NSColor.labelColor,
         .paragraphStyle: BlockStyle.codeBlock.paragraphStyle(),
         .pmBlock: BlockStyle.codeBlock.rawValue]
    }

    /// Body block attributes — used to give an escaped line a clean body baseline.
    private func bodyAttributes() -> [NSAttributedString.Key: Any] {
        [.font: EditorFont.body,
         .foregroundColor: NSColor.labelColor,
         .paragraphStyle: BlockStyle.body.paragraphStyle(),
         .pmBlock: BlockStyle.body.rawValue]
    }

    /// Return inside a list. A non-empty item splits into a new item at the same
    /// level (text after the caret moves down with it). An empty NESTED item backs
    /// out one level (Notion); an empty top-level item leaves the list — its line
    /// becomes the body line you keep typing on, so no blank list row is left.
    private func continueOrExitList(block: BlockStyle, para: NSRange, lineText: String,
                                    caret: Int, ts: NSTextStorage, tv: NSTextView) -> Bool {
        guard let marker = ListMarker.parse(lineText) else { return false }
        let level = ListRenumberer.level(of: ts, at: para.location)

        if lineText.count == marker.length {                 // empty item
            if level > 0 {
                changeItemLevel(to: level - 1, paragraphAt: para.location)
            } else {
                withEdit(ts, tv) {
                    ts.replaceCharacters(in: NSRange(location: para.location, length: marker.length), with: "")
                }
                tv.setSelectedRange(NSRange(location: para.location, length: 0))
                setBlock(.body)   // also renumbers the (now shorter) run
            }
        } else {                                             // continue with a new item
            let insertion = "\n" + ListMarker.prefix(isNumbered: marker.isNumbered,
                                                     number: marker.number + 1, level: level)
            withEdit(ts, tv) {
                ts.replaceCharacters(in: NSRange(location: caret, length: 0), with: insertion)
            }
            let newCaret = caret + (insertion as NSString).length
            tv.setSelectedRange(NSRange(location: newCaret, length: 0))
            applyListStyle(block, level: level, toParagraphAt: newCaret)
            renumberRuns(nearParagraphAt: newCaret)   // an item split mid-list shifts everything below
        }
        syncToDraft()
        return true
    }

    /// Backspace with the caret at the start of a list item's TEXT (right after
    /// the marker): a nested item backs out one level; a top-level item becomes a
    /// plain paragraph with its text intact — Notion's model. A second Backspace
    /// then merges into the previous line via normal deletion.
    func handleDeleteBackward() -> Bool {
        guard let tv = textView, tv.selectedRange().length == 0,
              let ctx = caretListContext(),
              tv.selectedRange().location == ctx.para.location + ctx.marker.length else { return false }
        if ctx.level > 0 {
            changeItemLevel(to: ctx.level - 1, paragraphAt: ctx.para.location)
        } else {
            guard let ts = tv.textStorage else { return false }
            withEdit(ts, tv) {
                ts.replaceCharacters(in: NSRange(location: ctx.para.location, length: ctx.marker.length), with: "")
            }
            tv.setSelectedRange(NSRange(location: ctx.para.location, length: 0))
            setBlock(.body)   // also renumbers the remaining run
        }
        syncToDraft()
        return true
    }

    // MARK: - List nesting (Tab / Shift-Tab)

    /// Tab in a list item → one level deeper, capped one past the previous item's
    /// level (Notion: the first item of a list can't nest). Swallows the Tab even
    /// when nothing changes, so a literal \t never lands inside an item.
    func handleTab() -> Bool {
        guard let ctx = caretListContext() else { return false }
        guard let tv = textView, let ts = tv.textStorage, ctx.para.location > 0 else { return true }
        let ns = tv.string as NSString
        let prevPara = ns.paragraphRange(for: NSRange(location: ctx.para.location - 1, length: 0))
        guard isListParagraph(ts, prevPara) else { return true }
        let prevLevel = ListRenumberer.level(of: ts, at: prevPara.location)
        let target = min(ctx.level + 1, prevLevel + 1, ListMarker.maxLevel)
        if target > ctx.level { changeItemLevel(to: target, paragraphAt: ctx.para.location) }
        return true
    }

    /// Shift-Tab in a list item → back one level. A top-level item stays put —
    /// Backspace at its start is the way out of the list.
    func handleBacktab() -> Bool {
        guard let ctx = caretListContext() else { return false }
        if ctx.level > 0 { changeItemLevel(to: ctx.level - 1, paragraphAt: ctx.para.location) }
        return true
    }

    /// Re-level one list item: rewrite its marker for the new depth, restyle the
    /// paragraph, and let the renumber pass fix the numbering all around it.
    private func changeItemLevel(to newLevel: Int, paragraphAt location: Int) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let ns = tv.string as NSString
        let para = ns.paragraphRange(for: NSRange(location: min(location, ns.length), length: 0))
        guard para.length > 0,
              let marker = ListMarker.parse(ns.substring(with: para)),
              let raw = ts.attribute(.pmBlock, at: para.location, effectiveRange: nil) as? String,
              let block = BlockStyle(rawValue: raw) else { return }
        let level = max(0, min(newLevel, ListMarker.maxLevel))
        let newMarker = ListMarker.prefix(isNumbered: marker.isNumbered, number: 1, level: level)
        var caret = tv.selectedRange().location
        withEdit(ts, tv) {
            ts.replaceCharacters(in: NSRange(location: para.location, length: marker.length), with: newMarker)
        }
        // Keep the caret at the same spot in the item's text across the marker swap.
        let delta = (newMarker as NSString).length - marker.length
        if caret >= para.location + marker.length { caret += delta }
        else if caret > para.location { caret = para.location + (newMarker as NSString).length }
        tv.setSelectedRange(NSRange(location: min(caret, ts.length), length: 0))
        applyListStyle(block, level: level, toParagraphAt: para.location)
        renumberRuns(nearParagraphAt: para.location)
        syncToDraft()
    }

    /// Style one paragraph (and the caret's typing attributes) as a list item at
    /// `level` — the paragraph-shape half of what the literal marker carries.
    private func applyListStyle(_ block: BlockStyle, level: Int, toParagraphAt location: Int) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let ns = tv.string as NSString
        let para = ns.paragraphRange(for: NSRange(location: min(location, ns.length), length: 0))
        if para.length > 0 {
            withEdit(ts, tv) {
                ts.addAttribute(.paragraphStyle, value: block.paragraphStyle(level: level), range: para)
                ts.addAttribute(.pmBlock, value: block.rawValue, range: para)
                ts.addAttribute(.pmListLevel, value: level, range: para)
            }
        }
        var typing = tv.typingAttributes
        typing[.paragraphStyle] = block.paragraphStyle(level: level)
        typing[.pmBlock] = block.rawValue
        typing[.pmListLevel] = level
        tv.typingAttributes = typing
        refresh()
    }

    /// The caret's paragraph when it's a list item, with its parsed marker.
    private func caretListContext() -> (para: NSRange, level: Int,
                                        marker: (length: Int, isNumbered: Bool, number: Int))? {
        guard let tv = textView, let ts = tv.textStorage else { return nil }
        let ns = tv.string as NSString
        guard ns.length > 0 else { return nil }
        let caret = min(tv.selectedRange().location, ns.length)
        let para = ns.paragraphRange(for: NSRange(location: caret, length: 0))
        guard isListParagraph(ts, para),
              let marker = ListMarker.parse(ns.substring(with: para)) else { return nil }
        return (para, ListRenumberer.level(of: ts, at: para.location), marker)
    }

    private func isListParagraph(_ ts: NSTextStorage, _ para: NSRange) -> Bool {
        guard para.length > 0,
              let raw = ts.attribute(.pmBlock, at: para.location, effectiveRange: nil) as? String,
              let b = BlockStyle(rawValue: raw) else { return false }
        return b == .bulletList || b == .numberedList
    }

    // MARK: - List renumbering

    /// Renumber the list run(s) touching the paragraph at `location` — the run
    /// containing it plus the one starting just after it (an exit or outdent can
    /// split one run into two).
    private func renumberRuns(nearParagraphAt location: Int) {
        guard let tv = textView else { return }
        applyRenumber(around: location)
        let ns = tv.string as NSString
        guard location < ns.length else { return }
        let para = ns.paragraphRange(for: NSRange(location: location, length: 0))
        let next = para.location + para.length
        if next < ns.length, next != location { applyRenumber(around: next) }
    }

    /// Apply the renumber pass around `location`, preserving the caret's position
    /// relative to its item text while markers change length above it.
    private func applyRenumber(around location: Int) {
        guard !isMutating, let tv = textView, let ts = tv.textStorage else { return }
        let edits = ListRenumberer.edits(in: ts, around: location)
        guard !edits.isEmpty else { return }
        var sel = tv.selectedRange()
        withEdit(ts, tv) {
            for e in edits.reversed() {
                ts.replaceCharacters(in: e.range, with: e.replacement)
                let newLen = (e.replacement as NSString).length
                if sel.location >= e.range.location + e.range.length {
                    sel.location += newLen - e.range.length
                } else if sel.location > e.range.location {
                    sel.location = e.range.location + newLen
                }
            }
        }
        sel.location = min(sel.location, ts.length)
        sel.length = min(sel.length, ts.length - sel.location)
        tv.setSelectedRange(sel)
        syncToDraft()
    }

    /// Make the editor first responder (e.g. cursor into the body on Reply).
    /// Focus the editor with the caret at the very top — for replies/forwards we
    /// top-post: the user types above the quoted message.
    func focus() {
        guard let tv = textView else { return }
        tv.window?.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    // MARK: - Active-state reflection

    func refresh() {
        guard let tv = textView, let ts = tv.textStorage else { return }
        // AppKit rebuilds typingAttributes from the character BEFORE the caret
        // and strips `.attachment` (it knows that key) — but not our custom
        // payload key. Left in place, everything typed after an image carried
        // .pmInlineImage and the serializer emitted a SECOND <img> for it:
        // the doubled-image bug in every sent message (field report 2026-07-29,
        // present since the original insertImage).
        if tv.typingAttributes[.pmInlineImage] != nil {
            tv.typingAttributes.removeValue(forKey: .pmInlineImage)
        }
        // Same class of bug for live auto-variable runs (0.0.55): typing after
        // a resolved {{to.first}} must not extend its LIVE payload — the text
        // would look normal but silently rewrite on the next recipient change.
        if tv.typingAttributes[.pmAutoVar] != nil {
            tv.typingAttributes.removeValue(forKey: .pmAutoVar)
        }
        let range = tv.selectedRange()
        activeInline = Set(InlineStyle.allCases.filter { isActive($0, at: range, in: ts) })
        // On an empty line there's no character carrying pmBlock, so trust the
        // caret's typing attributes (set by setBlock) for the toolbar label.
        if range.length == 0, caretParagraphIsEmpty(tv),
           let raw = tv.typingAttributes[.pmBlock] as? String, let block = BlockStyle(rawValue: raw) {
            activeBlock = block
        } else {
            activeBlock = currentBlock(at: range, in: ts)
        }
    }

    private func caretParagraphIsEmpty(_ tv: NSTextView) -> Bool {
        let ns = tv.string as NSString
        guard ns.length > 0 else { return true }
        let caret = min(tv.selectedRange().location, ns.length)
        let probe = caret == ns.length ? caret - 1 : caret
        let para = ns.paragraphRange(for: NSRange(location: max(0, probe), length: 0))
        return ns.substring(with: para).trimmingCharacters(in: .newlines).isEmpty
    }

    // MARK: - Helpers

    func withEdit(_ ts: NSTextStorage, _ tv: NSTextView, _ body: () -> Void) {
        isMutating = true
        ts.beginEditing(); body(); ts.endEditing()
        tv.didChangeText()
        isMutating = false
    }

    private func setTrait(_ trait: NSFontTraitMask, on: Bool, range: NSRange, ts: NSTextStorage) {
        let fm = NSFontManager.shared
        ts.enumerateAttribute(.font, in: range) { value, sub, _ in
            let font = (value as? NSFont) ?? EditorFont.body
            let newFont = on ? fm.convert(font, toHaveTrait: trait) : fm.convert(font, toNotHaveTrait: trait)
            ts.addAttribute(.font, value: newFont, range: sub)
        }
    }

    private func setLine(_ key: NSAttributedString.Key, on: Bool, range: NSRange, ts: NSTextStorage) {
        if on { ts.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range) }
        else  { ts.removeAttribute(key, range: range) }
    }

    private func setCode(on: Bool, range: NSRange, ts: NSTextStorage) {
        if on {
            ts.addAttribute(.pmCode, value: true, range: range)
            ts.addAttribute(.font, value: EditorFont.mono, range: range)
            ts.addAttribute(.backgroundColor, value: EditorColor.codeBackground, range: range)
        } else {
            ts.removeAttribute(.pmCode, range: range)
            ts.addAttribute(.font, value: EditorFont.body, range: range)
            ts.removeAttribute(.backgroundColor, range: range)
        }
    }

    private func applyToTyping(_ style: InlineStyle, on: Bool, tv: NSTextView) {
        var attrs = tv.typingAttributes
        let fm = NSFontManager.shared
        let font = (attrs[.font] as? NSFont) ?? EditorFont.body
        switch style {
        case .bold:   attrs[.font] = on ? fm.convert(font, toHaveTrait: .boldFontMask)  : fm.convert(font, toNotHaveTrait: .boldFontMask)
        case .italic: attrs[.font] = on ? fm.convert(font, toHaveTrait: .italicFontMask): fm.convert(font, toNotHaveTrait: .italicFontMask)
        case .underline:     if on { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue } else { attrs[.underlineStyle] = nil }
        case .strikethrough: if on { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue } else { attrs[.strikethroughStyle] = nil }
        case .code:   attrs[.font] = on ? EditorFont.mono : EditorFont.body; attrs[.pmCode] = on ? true : nil; attrs[.backgroundColor] = on ? EditorColor.codeBackground : nil
        case .link:   break
        }
        tv.typingAttributes = attrs
    }

    private func isActive(_ style: InlineStyle, at range: NSRange, in ts: NSTextStorage) -> Bool {
        let attrs: [NSAttributedString.Key: Any]
        if ts.length == 0 {
            attrs = textView?.typingAttributes ?? [:]
        } else {
            let idx = min(range.length == 0 ? max(0, range.location - 1) : range.location, ts.length - 1)
            attrs = ts.attributes(at: idx, effectiveRange: nil)
        }
        switch style {
        case .bold:          return (attrs[.font] as? NSFont).map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } ?? false
        case .italic:        return (attrs[.font] as? NSFont).map { NSFontManager.shared.traits(of: $0).contains(.italicFontMask) } ?? false
        case .underline:     return (attrs[.underlineStyle] as? Int ?? 0) != 0
        case .strikethrough: return (attrs[.strikethroughStyle] as? Int ?? 0) != 0
        case .code:          return (attrs[.pmCode] as? Bool) ?? false
        case .link:          return attrs[.link] != nil
        }
    }

    private func currentBlock(at range: NSRange, in ts: NSTextStorage) -> BlockStyle {
        guard ts.length > 0 else { return .body }
        let idx = min(range.location, ts.length - 1)
        let raw = ts.attribute(.pmBlock, at: idx, effectiveRange: nil) as? String
        return raw.flatMap(BlockStyle.init) ?? .body
    }
}
