import AppKit

/// Links: apply to a selection or range, the Gmail-style ⌘K entry field,
/// and closing a link when whitespace is typed at its end (`LinkBoundary`).
/// Split out of RichTextController.swift (#9).
extension RichTextController {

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

    /// Typing a space at the end of a link ends the link (`LinkBoundary`).
    /// Without this, AppKit's carry-forward of `typingAttributes` kept every
    /// following word inside the `<a>` — see LinkBoundary for the why.
    func closeLinkOnWhitespace() {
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
}
