import AppKit

/// Keeps a contiguous run of list paragraphs honest after ANY edit: numbered
/// items count 1, 2, 3… per indent level (a sub-list restarts at 1; its parent
/// list resumes counting after it), bullet glyphs match their level, and a list
/// paragraph whose marker was destroyed by a selection-delete gets it back.
///
/// This is what makes "insert an item in the middle" just work — no edit path
/// ever fixes numbers itself; everything funnels through one renumber pass.
enum ListRenumberer {

    /// One marker rewrite: replace `range` with `replacement`.
    struct Edit: Equatable {
        let range: NSRange
        let replacement: String
    }

    /// Marker rewrites needed to make the list run containing `location`
    /// consistent, in document order (apply back-to-front to keep ranges valid).
    /// Returns [] when `location` isn't in or adjacent to a list run.
    static func edits(in attr: NSAttributedString, around location: Int) -> [Edit] {
        let ns = attr.string as NSString
        guard ns.length > 0 else { return [] }
        let anchor = ns.paragraphRange(for: NSRange(location: min(location, ns.length), length: 0))

        // Anchor on the list run: the caret's paragraph, or the one just above
        // (the caret often sits on the body line that used to end the run).
        var start: Int
        if itemInfo(attr, ns, anchor) != nil {
            start = anchor.location
        } else if anchor.location > 0 {
            let prev = ns.paragraphRange(for: NSRange(location: anchor.location - 1, length: 0))
            guard itemInfo(attr, ns, prev) != nil else { return [] }
            start = prev.location
        } else {
            return []
        }

        // Expand to the whole contiguous run of list paragraphs.
        while start > 0 {
            let prev = ns.paragraphRange(for: NSRange(location: start - 1, length: 0))
            guard itemInfo(attr, ns, prev) != nil else { break }
            start = prev.location
        }

        // Walk the run forward, counting per level.
        var edits: [Edit] = []
        var counters: [Int: Int] = [:]        // level → count so far
        var numberedAt: [Int: Bool] = [:]     // level → last item kind at that level
        var prevLevel = -1
        var loc = start
        while loc < ns.length {
            let para = ns.paragraphRange(for: NSRange(location: loc, length: 0))
            guard let item = itemInfo(attr, ns, para) else { break }
            let level = item.level

            // Coming back shallower ends every deeper sub-list — a later Tab-in
            // starts fresh at 1 rather than resuming a dead sub-list's count.
            if level < prevLevel {
                for l in (level + 1)...ListMarker.maxLevel {
                    counters[l] = nil; numberedAt[l] = nil
                }
            }
            let n: Int
            if level > prevLevel || counters[level] == nil || numberedAt[level] != item.isNumbered {
                n = 1                          // new (sub-)list, or the kind changed
            } else {
                n = counters[level]! + 1
            }
            counters[level] = n
            numberedAt[level] = item.isNumbered

            let desired = ListMarker.prefix(isNumbered: item.isNumbered, number: n, level: level)
            if item.markerText != desired {
                edits.append(Edit(range: NSRange(location: para.location, length: item.markerLength),
                                  replacement: desired))
            }
            prevLevel = level
            let next = para.location + para.length
            if next == loc { break }   // final zero-length paragraph — done
            loc = next
        }
        return edits
    }

    /// A list paragraph's shape: kind, level, and its current (possibly missing
    /// or wrong) marker. nil when the paragraph isn't a list item.
    private static func itemInfo(_ attr: NSAttributedString, _ ns: NSString, _ para: NSRange)
        -> (isNumbered: Bool, level: Int, markerText: String, markerLength: Int)? {
        guard para.length > 0,
              let raw = attr.attribute(.pmBlock, at: para.location, effectiveRange: nil) as? String,
              let block = BlockStyle(rawValue: raw),
              block == .bulletList || block == .numberedList else { return nil }
        let level = Self.level(of: attr, at: para.location)
        let text = ns.substring(with: para)
        if let m = ListMarker.parse(text) {
            return (block == .numberedList,
                    level,
                    String(text.prefix(m.length)),
                    m.length)
        }
        // Marker destroyed (selection delete) — report an empty marker so the
        // renumber pass heals it back in.
        return (block == .numberedList, level, "", 0)
    }

    /// A paragraph's indent level: the explicit attribute, else derived from the
    /// paragraph indent (drafts round-tripped through RTF lose custom keys).
    static func level(of attr: NSAttributedString, at location: Int) -> Int {
        if let l = attr.attribute(.pmListLevel, at: location, effectiveRange: nil) as? Int {
            return max(0, min(l, ListMarker.maxLevel))
        }
        if let style = attr.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle {
            let derived = Int((style.firstLineHeadIndent / BlockStyle.listLevelIndent).rounded())
            return max(0, min(derived, ListMarker.maxLevel))
        }
        return 0
    }
}
