import AppKit
import Combine

/// Bridges SwiftUI (format bar, markdown shortcuts) to the live NSTextView.
/// Owns formatting commands and publishes the active format at the caret so the
/// toolbar can highlight what's on.
///
/// Split by concern (#9, the 800-line rule): inline images live in
/// `RichTextController+Images.swift`, links and ⌘K entry in `+Links`, lists
/// (Return/Backspace/Tab in an item, renumbering) in `+Lists`, the inline and
/// block markdown shortcuts in `+Markdown`, and the slash menu in
/// `SlashCommands.swift`. Stored state stays here (extensions can't hold it).
@MainActor
final class RichTextController: ObservableObject {
    weak var textView: NSTextView?
    private weak var draft: ComposeDraft?
    /// Set while a programmatic edit (`withEdit`) runs, so the text-change
    /// funnel skips its shortcut/renumber passes. Read by the sibling
    /// extension files (+Images, +Lists, +Markdown, +Links).
    private(set) var isMutating = false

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
    /// Width of the editor's visible area, so a caret-anchored popup opened
    /// mid-line can stay inside it.
    @Published var slashViewportWidth: CGFloat = 0
    /// Character index of the "/" that opened the menu (what we delete on commit).
    var slashLocation = 0
    /// The menu was opened mid-sentence by "/em…" — only insert-at-caret
    /// commands (the emoji picker) are offered there. See SlashTrigger.
    var slashInlineOnly = false

    // MARK: Emoji picker state (driven by EmojiPicker.swift; rendered by
    // EmojiPickerMenu). Its search field holds focus while it is open; the
    // editor's caret stays where the emoji will land.
    @Published var emojiVisible = false
    @Published var emojiQuery = ""
    @Published var emojiSelection = 0
    @Published var emojiCaretRect: CGRect?
    /// Caret index the picker was opened at (where the emoji is inserted).
    var emojiLocation = 0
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
    var linkTargetRange = NSRange(location: 0, length: 0)

    /// Redraw selection chrome when the selection moves on or off an image.
    /// NSTextView only repaints the glyphs whose SELECTION highlighting changed
    /// — the ring and corner grabs are our own paint on top, so without this
    /// the old chrome lingers as partial stale lines around a deselected image.
    var lastSelectedImageIndex: Int?

    init(draft: ComposeDraft? = nil) { self.draft = draft }

    /// Initial content to load when the text view is first created.
    var initialBody: NSAttributedString { draft?.body ?? NSAttributedString() }

    // MARK: - Compose assist (melted quote, rewrite target)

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

    func setTrait(_ trait: NSFontTraitMask, on: Bool, range: NSRange, ts: NSTextStorage) {
        let fm = NSFontManager.shared
        ts.enumerateAttribute(.font, in: range) { value, sub, _ in
            let font = (value as? NSFont) ?? EditorFont.body
            let newFont = on ? fm.convert(font, toHaveTrait: trait) : fm.convert(font, toNotHaveTrait: trait)
            ts.addAttribute(.font, value: newFont, range: sub)
        }
    }

    func setLine(_ key: NSAttributedString.Key, on: Bool, range: NSRange, ts: NSTextStorage) {
        if on { ts.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range) }
        else  { ts.removeAttribute(key, range: range) }
    }

    func setCode(on: Bool, range: NSRange, ts: NSTextStorage) {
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

    func currentBlock(at range: NSRange, in ts: NSTextStorage) -> BlockStyle {
        guard ts.length > 0 else { return .body }
        let idx = min(range.location, ts.length - 1)
        let raw = ts.attribute(.pmBlock, at: idx, effectiveRange: nil) as? String
        return raw.flatMap(BlockStyle.init) ?? .body
    }
}
