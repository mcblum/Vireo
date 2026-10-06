import AppKit

/// Lists: Return / Backspace inside an item, Tab / Shift-Tab nesting, and
/// the renumber pass every edit funnels through.
/// Split out of RichTextController.swift (#9).
extension RichTextController {

    /// Return inside a list. A non-empty item splits into a new item at the same
    /// level (text after the caret moves down with it). An empty NESTED item backs
    /// out one level (Notion); an empty top-level item leaves the list — its line
    /// becomes the body line you keep typing on, so no blank list row is left.
    func continueOrExitList(block: BlockStyle, para: NSRange, lineText: String,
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

    func isListParagraph(_ ts: NSTextStorage, _ para: NSRange) -> Bool {
        guard para.length > 0,
              let raw = ts.attribute(.pmBlock, at: para.location, effectiveRange: nil) as? String,
              let b = BlockStyle(rawValue: raw) else { return false }
        return b == .bulletList || b == .numberedList
    }

    // MARK: - List renumbering

    /// Renumber the list run(s) touching the paragraph at `location` — the run
    /// containing it plus the one starting just after it (an exit or outdent can
    /// split one run into two).
    func renumberRuns(nearParagraphAt location: Int) {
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
    func applyRenumber(around location: Int) {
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
}
