import AppKit

/// The two sections the slash menu groups its rows into (design review,
/// 0.0.76: "Separate Formatting and Templates... small group labels would
/// make this easier to predict"). Order here is display order.
enum SlashCommandGroup: String, CaseIterable {
    case formatting
    case insert
    case templates

    var label: String {
        switch self {
        case .formatting: return "Formatting"
        case .insert: return "Insert"
        case .templates: return "Templates"
        }
    }
}

/// One entry in the slash menu. The action runs against the controller after the
/// typed "/query" has been removed, so block transforms land on a clean line.
/// `subtitle` is nil when the title already says everything — a row shouldn't
/// carry a description that just repeats the label (design review, 0.0.76:
/// "several subtitles merely restate the label").
struct SlashCommand: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let icon: String            // SF Symbol
    let group: SlashCommandGroup
    let keywords: [String]      // lowercase; matched against the typed query
    let run: (RichTextController) -> Void
}

extension RichTextController {

    /// The v1 command set — block formatting only (plus inline code), each mapping
    /// to an existing controller command. Order is display order (design review,
    /// 0.0.76: frequent email actions — lists, block quote — lead; Small, the
    /// least-used row, moves last).
    static let slashCommands: [SlashCommand] = [
        SlashCommand(id: "bullet", title: "Bulleted List", subtitle: nil,
                     icon: "list.bullet", group: .formatting,
                     keywords: ["bullet", "bullets", "list", "unordered", "ul", "dash"],
                     run: { $0.setBlock(.bulletList) }),
        SlashCommand(id: "numbered", title: "Numbered List", subtitle: nil,
                     icon: "list.number", group: .formatting,
                     keywords: ["numbered", "number", "ordered", "ol", "list", "steps"],
                     run: { $0.setBlock(.numberedList) }),
        // "Block quote", not "Quote" — the reader shows the original message
        // under a "Quoting the original message" label; matching the noun here
        // avoids two names for the same idea (design review, 0.0.76).
        SlashCommand(id: "quote", title: "Block quote", subtitle: nil,
                     icon: "text.quote", group: .formatting,
                     keywords: ["quote", "blockquote", "citation", "cite"],
                     run: { $0.setBlock(.quote) }),
        SlashCommand(id: "h1", title: "Heading 1", subtitle: "Large section heading",
                     icon: "textformat.size.larger", group: .formatting,
                     keywords: ["h1", "heading 1", "heading", "title", "large"],
                     run: { $0.setBlock(.heading1) }),
        SlashCommand(id: "h2", title: "Heading 2", subtitle: "Smaller heading",
                     icon: "textformat.size", group: .formatting,
                     keywords: ["h2", "heading 2", "heading", "subtitle", "sub"],
                     run: { $0.setBlock(.heading2) }),
        SlashCommand(id: "code", title: "Code Block", subtitle: nil,
                     icon: "chevron.left.forwardslash.chevron.right", group: .formatting,
                     keywords: ["code", "block", "mono", "monospace", "pre"],
                     run: { $0.setBlock(.codeBlock) }),
        SlashCommand(id: "text", title: "Text", subtitle: "Plain paragraph",
                     icon: "text.alignleft", group: .formatting,
                     keywords: ["text", "body", "paragraph", "plain"],
                     run: { $0.setBlock(.body) }),
        SlashCommand(id: "small", title: "Small", subtitle: "Fine print",
                     icon: "textformat.size.smaller", group: .formatting,
                     keywords: ["small", "fine", "print", "tiny", "disclaimer"],
                     run: { $0.setBlock(.small) }),
    ]

    /// The full menu: the static block commands plus any injected
    /// insert-content commands (compose templates — composer-only, via
    /// `slashTemplateProvider`), templates ordered after formatting.
    var allSlashCommands: [SlashCommand] {
        if slashInlineOnly { return [Self.emojiSlashCommand] }
        return Self.slashCommands + [Self.emojiSlashCommand] + (slashTemplateProvider?() ?? [])
    }

    /// Commands matching the current query (prefix/substring on any keyword,
    /// or a substring of the title) — delegates to the pure, tested
    /// `SlashCommandFilter` so the matching rule has one home.
    var filteredSlashCommands: [SlashCommand] {
        SlashCommandFilter.filter(allSlashCommands, query: slashQuery)
    }

    /// Insert a template body at the caret (0.0.55). Called from a template
    /// slash command's `run`, so the typed "/query" is already gone and the
    /// caret is parked where it was. The body was authored in this same
    /// editor, so its attributes ride verbatim (the signature-insertion rule);
    /// typing attributes are sanitized afterwards — the tail of a template
    /// must not leak an attachment payload (the 0.0.54 doubled-image lesson)
    /// or colorless ink into what the user types next.
    func insertTemplate(_ body: NSAttributedString) {
        guard let tv = textView, let ts = tv.textStorage, body.length > 0 else { return }
        let sel = tv.selectedRange()
        withEdit(ts, tv) {
            ts.replaceCharacters(in: sel, with: body)
        }
        tv.setSelectedRange(NSRange(location: sel.location + body.length, length: 0))
        sanitizeTypingAttributes()
        syncToDraft()
    }

    // MARK: - Footer fill flow (template {{variables}}, 0.0.55)

    /// Paint the fill flow's CURRENT field: every token with this name gets a
    /// highlight (temporary attributes via the layout manager — display-only,
    /// the storage never dirties) and the first one scrolls into view.
    func highlightToken(named name: String) {
        guard let tv = textView, let lm = tv.layoutManager else { return }
        clearTokenHighlight()
        let ranges = TemplateVariables.tokenRanges(named: name, in: tv.string)
        guard let first = ranges.first else { return }
        for r in ranges {
            lm.addTemporaryAttribute(.backgroundColor,
                                     value: NSColor(Theme.accent).withAlphaComponent(0.22),
                                     forCharacterRange: r)
        }
        tv.scrollRangeToVisible(first)
        highlightedTokenRanges = ranges
    }

    /// Paint ONE specific token range (the builder panel's "this is the one
    /// you're editing" tie — the panel is a sibling, not an anchored popup,
    /// so the body needs to show which token it's about).
    func highlightTokenRange(_ range: NSRange) {
        guard let tv = textView, let lm = tv.layoutManager,
              NSMaxRange(range) <= (tv.string as NSString).length else { return }
        clearTokenHighlight()
        lm.addTemporaryAttribute(.backgroundColor,
                                 value: NSColor(Theme.accent).withAlphaComponent(0.22),
                                 forCharacterRange: range)
        tv.scrollRangeToVisible(range)
        highlightedTokenRanges = [range]
    }

    func clearTokenHighlight() {
        guard let tv = textView, let lm = tv.layoutManager else { return }
        let length = (tv.string as NSString).length
        for r in highlightedTokenRanges where NSMaxRange(r) <= length {
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: r)
        }
        highlightedTokenRanges = []
    }

    /// The builder widget's Apply: one specific token rewritten in place
    /// (never by name — renaming an instance must not touch its siblings),
    /// wearing the attributes at its own site.
    func rewriteToken(in range: NSRange, with tokenString: String) {
        guard let tv = textView, let ts = tv.textStorage, NSMaxRange(range) <= ts.length else { return }
        let attrs = ts.attributes(at: range.location, effectiveRange: nil)
            .filter { $0.key != .attachment && $0.key != .pmInlineImage }
        withEdit(ts, tv) {
            ts.replaceCharacters(in: range,
                                 with: NSAttributedString(string: tokenString, attributes: attrs))
        }
        tv.setSelectedRange(NSRange(location: range.location + (tokenString as NSString).length, length: 0))
        syncToDraft()
    }

    /// Commit one fill value: every token with this name is replaced in place,
    /// each wearing the attributes at its own site (a token inside a quote
    /// block renders as quote text). Reverse order keeps earlier ranges valid.
    /// `liveAs` non-nil tags the runs as LIVE auto variables (PMAutoVar) that
    /// re-resolve on recipient change until the user edits them.
    func replaceToken(named name: String, with value: String, liveAs autoVarName: String? = nil) {
        guard let tv = textView, let ts = tv.textStorage, !value.isEmpty else { return }
        clearTokenHighlight()
        let ranges = TemplateVariables.tokenRanges(named: name, in: tv.string)
        guard !ranges.isEmpty else { return }
        withEdit(ts, tv) {
            for r in ranges.reversed() where NSMaxRange(r) <= ts.length {
                var attrs = ts.attributes(at: r.location, effectiveRange: nil)
                    .filter { $0.key != .attachment && $0.key != .pmInlineImage }
                if let autoVarName {
                    attrs[.pmAutoVar] = PMAutoVar(name: autoVarName, expected: value)
                }
                ts.replaceCharacters(in: r, with: NSAttributedString(string: value, attributes: attrs))
            }
        }
        sanitizeTypingAttributes()
        syncToDraft()
    }

    /// Recipient (or account) changed: re-resolve every LIVE auto-variable run
    /// the fresh values can improve; user-edited runs demote to prose. Whole-
    /// storage swap only when something actually changed (the pure seam
    /// returns nil otherwise), caret clamped.
    /// The fill flow's rebuild (0.0.55 v2, the Back ruling): the whole body is
    /// re-rendered from the session's base snapshot + committed values, so
    /// stepping Back or re-answering an earlier field is a pure recompute —
    /// no range bookkeeping. Only ever called while the pane is LOCKED (no
    /// user edits can interleave), so wholesale replacement is safe.
    func setFillBody(_ body: NSAttributedString) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        clearTokenHighlight()
        withEdit(ts, tv) { ts.setAttributedString(body) }
        tv.setSelectedRange(NSRange(location: min(tv.selectedRange().location, ts.length), length: 0))
        syncToDraft()
    }

    func refreshAutoVars(_ values: [String: String]) {
        guard let tv = textView, let ts = tv.textStorage,
              let refreshed = TemplateVariables.refreshedAutoVars(in: ts, values: values)
        else { return }
        let caret = tv.selectedRange().location
        withEdit(ts, tv) { ts.setAttributedString(refreshed) }
        tv.setSelectedRange(NSRange(location: min(caret, ts.length), length: 0))
        sanitizeTypingAttributes()
        syncToDraft()
    }

    /// Typing after a live-token or image run must not inherit its payload
    /// (the 0.0.54 doubled-image class of bug).
    func sanitizeTypingAttributes() {
        guard let tv = textView else { return }
        var typing = tv.typingAttributes
        typing[.attachment] = nil
        typing[.pmInlineImage] = nil
        typing[.pmAutoVar] = nil
        if typing[.foregroundColor] == nil { typing[.foregroundColor] = NSColor.labelColor }
        tv.typingAttributes = typing
    }

    // MARK: - Detection

    /// Recompute whether a slash menu should be open at the caret. Triggered on
    /// every text change and selection change. The trigger is a "/" at the
    /// start of a block — line start, or after only whitespace so far on the
    /// line — followed only by word characters up to the caret. Tightened
    /// 0.0.76 (design review: "protect ordinary typing... URLs and paths
    /// don't summon it") from "after any single space" to the whole line
    /// prefix, via the pure `SlashTrigger.shouldOpen`.
    func updateSlashState() {
        guard let tv = textView else { dismissSlash(); return }
        let sel = tv.selectedRange()
        guard sel.length == 0 else { dismissSlash(); return }
        let ns = tv.string as NSString
        let caret = sel.location
        let slash = unichar(UInt8(ascii: "/"))

        func isWordChar(_ u: unichar) -> Bool {
            Unicode.Scalar(u).map { CharacterSet.alphanumerics.contains($0) } ?? false
        }
        func isLineBreak(_ u: unichar) -> Bool {
            u == unichar(UInt8(ascii: "\n")) || u == unichar(0x2028)   // hard + soft (Shift+Return) breaks
        }

        // Walk back from the caret over word characters; the token must begin "/".
        var i = caret
        while i > 0, ns.character(at: i - 1) != slash {
            guard isWordChar(ns.character(at: i - 1)) else { dismissSlash(); return }
            i -= 1
            if caret - i > 24 { dismissSlash(); return }   // runaway guard
        }
        let slashIdx = i - 1
        guard slashIdx >= 0, ns.character(at: slashIdx) == slash else { dismissSlash(); return }
        // Walk back further to the start of the current line (a hard or soft
        // break, or the start of the document) and hand everything between
        // there and the "/" to the pure boundary rule.
        var lineStart = slashIdx
        while lineStart > 0, !isLineBreak(ns.character(at: lineStart - 1)) {
            lineStart -= 1
        }
        let textBeforeSlash = ns.substring(with: NSRange(location: lineStart, length: slashIdx - lineStart))
        let query = ns.substring(with: NSRange(location: i, length: caret - i))
        let atBlockStart = SlashTrigger.shouldOpen(textBefore: textBeforeSlash)
        guard atBlockStart || SlashTrigger.shouldOpenInline(textBefore: textBeforeSlash, query: query) else {
            dismissSlash(); return
        }
        slashInlineOnly = !atBlockStart
        let wasVisible = slashVisible
        slashLocation = slashIdx
        if slashQuery != query || !wasVisible { slashSelection = 0 }   // reset highlight as query narrows
        slashQuery = query
        slashCaretRect = caretRect(at: slashIdx)
        // The VISIBLE editor height, not the text view's — the body can be far
        // taller than the viewport once a quoted original is in it. The menu
        // needs this to decide whether it fits below the caret.
        let viewport = textView?.enclosingScrollView?.contentView.bounds.size ?? .zero
        slashViewportHeight = viewport.height
        slashViewportWidth = viewport.width
        slashVisible = true
    }

    // MARK: - Menu navigation & commit

    func moveSlashSelection(_ delta: Int) {
        let count = filteredSlashCommands.count
        guard count > 0 else { return }
        slashSelection = (slashSelection + delta + count) % count
    }

    /// Run the highlighted command (Return/Tab). No-op when nothing matches.
    func commitSlashSelected() {
        let cmds = filteredSlashCommands
        guard slashSelection >= 0, slashSelection < cmds.count else { return }
        commitSlash(cmds[slashSelection])
    }

    /// Delete the typed "/query", then run the command on the now-clean line.
    func commitSlash(_ cmd: SlashCommand) {
        guard let tv = textView, let ts = tv.textStorage else { return }
        let start = slashLocation
        let end = tv.selectedRange().location
        let length = max(0, min(end, ts.length) - start)
        dismissSlash()
        withEdit(ts, tv) {
            ts.replaceCharacters(in: NSRange(location: start, length: length), with: "")
        }
        tv.setSelectedRange(NSRange(location: start, length: 0))
        cmd.run(self)
        tv.window?.makeFirstResponder(tv)
        syncToDraft()
    }

    func dismissSlash() {
        guard slashVisible || slashCaretRect != nil else { return }
        slashVisible = false
        slashQuery = ""
        slashCaretRect = nil
    }

    // MARK: - Geometry

    /// Caret rectangle for a character index, in the editor scroll view's content
    /// coordinates — which align with the SwiftUI overlay drawn over the editor.
    /// Both the text view and the clip view are flipped, so y grows downward to
    /// match SwiftUI.
    func caretRect(at location: Int) -> CGRect? {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer,
              let scroll = tv.enclosingScrollView else { return nil }
        let clamped = max(0, min(location, (tv.string as NSString).length))
        let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: clamped, length: 0),
                                       actualCharacterRange: nil)
        var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        let origin = tv.textContainerOrigin
        rect.origin.x += origin.x
        rect.origin.y += origin.y
        return scroll.contentView.convert(rect, from: tv)
    }
}
