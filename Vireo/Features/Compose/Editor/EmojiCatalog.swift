import Foundation

/// One pickable emoji: the string to insert, its searchable name, and extra
/// search words.
struct EmojiEntry: Equatable {
    let emoji: String
    let name: String          // lowercase, e.g. "face with tears of joy"
    let keywords: [String]    // lowercase aliases, e.g. ["lol", "laugh"]
}

/// The emoji the `/emoji` picker offers, built once from what the OS itself
/// knows: every single-scalar emoji with its Unicode name, plus the country
/// flags named by region. No bundled data file to go stale.
///
/// Ceiling (deliberate, v1): no skin-tone variants and no multi-person
/// sequences (families, couples, professions) — those have no Unicode scalar
/// name to search by. Add a data file if that ever matters.
enum EmojiCatalog {

    static let all: [EmojiEntry] = build()

    /// Scalar blocks in DISPLAY order: faces and people first, then nature,
    /// food and objects, travel, shapes, and the older symbol blocks.
    private static let blocks: [ClosedRange<UInt32>] = [
        0x1F600...0x1F64F,   // smileys
        0x1F900...0x1F9FF,   // more faces, gestures, people, animals, food
        0x1FA70...0x1FAFF,   // newer objects, hands, faces
        0x1F400...0x1F4FF,   // animals, body, hearts, objects
        0x1F300...0x1F3FF,   // weather, plants, food, activities
        0x1F500...0x1F5FF,   // symbols, clocks, misc objects
        0x1F680...0x1F6FF,   // transport
        0x1F7E0...0x1F7EB,   // coloured circles and squares
        0x2600...0x27BF,     // misc symbols, dingbats (sun, hearts, check marks)
        0x2B00...0x2BFF,     // stars, arrows
        0x2190...0x21FF,     // arrows
        0x2300...0x23FF,     // watches, hourglass, media keys
        0x2900...0x297F,     // curved arrows
        0x203C...0x2049,     // double exclamation, exclamation question
    ]

    private static func build() -> [EmojiEntry] {
        var out: [EmojiEntry] = []
        var seen = Set<String>()
        for block in blocks {
            for value in block {
                guard let scalar = Unicode.Scalar(value) else { continue }
                let p = scalar.properties
                guard p.isEmoji, !p.isEmojiModifier, let rawName = p.name else { continue }
                // Text-presentation symbols (the heart, the sun) need the
                // emoji variation selector to draw in colour.
                let emoji = p.isEmojiPresentation ? String(scalar) : String(scalar) + "\u{FE0F}"
                guard seen.insert(emoji).inserted else { continue }
                out.append(EmojiEntry(emoji: emoji, name: rawName.lowercased(),
                                      keywords: aliases[emoji] ?? []))
            }
        }
        out += flags()
        return out
    }

    /// Country flags: two regional-indicator letters per ISO region, named by
    /// the region ("flag france"). English names, like the Unicode ones.
    private static func flags() -> [EmojiEntry] {
        let english = Locale(identifier: "en_US")
        return Locale.Region.isoRegions.compactMap { region -> EmojiEntry? in
            let code = region.identifier
            guard code.count == 2, code.unicodeScalars.allSatisfy({ ("A"..."Z").contains(Character($0)) }),
                  let name = english.localizedString(forRegionCode: code) else { return nil }
            let scalars = code.unicodeScalars.compactMap { Unicode.Scalar(0x1F1E6 + $0.value - 65) }
            guard scalars.count == 2 else { return nil }
            var flag = String.UnicodeScalarView()
            flag.append(contentsOf: scalars)
            return EmojiEntry(emoji: String(flag), name: "flag \(name.lowercased())",
                              keywords: [code.lowercased()])
        }
        .sorted { $0.name < $1.name }
    }

    /// The words people actually type, where the Unicode name is not it.
    static let aliases: [String: [String]] = [
        "😀": ["happy", "smile"], "😃": ["happy", "smile"], "😄": ["happy", "smile"],
        "😁": ["grin", "happy"], "😅": ["phew", "nervous"], "😂": ["lol", "joy", "laugh", "haha"],
        "🤣": ["rofl", "lol", "laugh", "haha"], "😊": ["blush", "happy", "smile"],
        "🙂": ["smile"], "🙃": ["upside", "silly"], "😉": ["wink"], "😍": ["love", "heart eyes"],
        "🥰": ["love", "adore"], "😘": ["kiss"], "😎": ["cool", "sunglasses"],
        "🤔": ["thinking", "hmm"], "😐": ["meh"], "🙄": ["eyeroll", "rolling eyes"],
        "😬": ["grimace", "awkward", "yikes"], "😴": ["sleep", "tired", "zzz"],
        "😢": ["cry", "sad"], "😭": ["sob", "cry", "sad"], "😡": ["angry", "mad"],
        "😱": ["scream", "shock"], "🤗": ["hug"], "🥳": ["party", "celebrate"],
        "🤷": ["shrug", "dunno"], "🤦": ["facepalm"], "🙏": ["pray", "thanks", "thank you", "please"],
        "👍": ["thumbsup", "+1", "yes", "like", "approve", "ok"],
        "👎": ["thumbsdown", "-1", "no", "dislike"], "👌": ["ok", "perfect"],
        "👏": ["clap", "applause", "bravo"], "🙌": ["hooray", "praise", "yay"],
        "👋": ["wave", "hello", "hi", "bye"], "💪": ["muscle", "strong", "flex"],
        "🤝": ["handshake", "deal", "agreed"], "🤞": ["fingers crossed", "luck", "hope"],
        "👀": ["eyes", "look", "see"], "❤️": ["heart", "love", "red heart"],
        "💔": ["heartbreak"], "💯": ["100", "hundred", "perfect"], "🔥": ["fire", "lit", "hot"],
        "✨": ["sparkles", "shiny", "new"], "⭐": ["star"], "🎉": ["tada", "party", "celebrate", "congrats"],
        "🎂": ["cake", "birthday"], "🚀": ["rocket", "launch", "ship"], "💡": ["idea", "bulb"],
        "✅": ["check", "done", "yes", "tick"], "✔️": ["check", "tick"], "❌": ["x", "no", "wrong"],
        "⚠️": ["warning", "caution"], "❓": ["question"], "❗": ["exclamation", "important"],
        "☕": ["coffee"], "🍻": ["beers", "cheers"], "🍕": ["pizza"], "☀️": ["sun", "sunny"],
        "📎": ["paperclip", "attachment"], "📅": ["calendar", "date"], "⏰": ["alarm", "time"],
        "📷": ["camera", "photo"], "📌": ["pin"], "💰": ["money"], "🐦": ["bird"],
    ]
}

/// Pure search over the catalog. `usage` is how often each emoji has been
/// picked: among equally good matches the ones you use come first.
enum EmojiSearch {

    static let maxResults = 96

    /// Matches for `query`, best first. Every word of the query must match the
    /// start of some word in the emoji's name or aliases ("thu up" finds the
    /// thumbs up). An empty query returns nothing — the picker shows its
    /// browse view instead.
    static func results(for query: String, in catalog: [EmojiEntry],
                        usage: [String: Int] = [:]) -> [EmojiEntry] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        let whole = terms.joined(separator: " ")
        var scored: [(entry: EmojiEntry, rank: Int, order: Int)] = []
        for (order, entry) in catalog.enumerated() {
            let words = (entry.name.split(separator: " ") + entry.keywords.flatMap { $0.split(separator: " ") })
            guard terms.allSatisfy({ term in words.contains { $0.hasPrefix(term) } }) else { continue }
            let rank: Int
            if entry.keywords.contains(whole) || entry.name == whole { rank = 0 }
            else if entry.keywords.contains(where: { $0.hasPrefix(whole) }) || entry.name.hasPrefix(whole) { rank = 1 }
            else { rank = 2 }
            scored.append((entry, rank, order))
        }
        return scored.sorted { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            let ua = usage[a.entry.emoji] ?? 0, ub = usage[b.entry.emoji] ?? 0
            if ua != ub { return ua > ub }
            return a.order < b.order
        }
        .prefix(maxResults).map(\.entry)
    }
}

/// How often, and how recently, each emoji was picked. Lives in the app's
/// defaults store (per Mac, not synced).
enum EmojiUsageStore {

    static let key = "emojiUsage"
    static let frequentLimit = 16

    private static func load() -> [String: [String: Double]] {
        (AppDefaults.store.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]
    }

    static func record(_ emoji: String, now: Date = Date()) {
        var all = load()
        let count = (all[emoji]?["count"] ?? 0) + 1
        all[emoji] = ["count": count, "last": now.timeIntervalSince1970]
        AppDefaults.store.set(all, forKey: key)
    }

    static func counts() -> [String: Int] {
        load().compactMapValues { $0["count"].map { Int($0) } }
    }

    /// Most used first; ties go to the more recently used.
    static func frequent(limit: Int = frequentLimit) -> [String] {
        load().sorted { a, b in
            let ca = a.value["count"] ?? 0, cb = b.value["count"] ?? 0
            if ca != cb { return ca > cb }
            let la = a.value["last"] ?? 0, lb = b.value["last"] ?? 0
            if la != lb { return la > lb }
            return a.key < b.key
        }
        .prefix(limit).map(\.key)
    }
}

/// Arrow-key movement over the picker's grid. The grid is a list of sections
/// (Frequently used, then everything; or one section of search results), each
/// wrapped at `columns`, so a section's last row can be short.
enum EmojiGrid {

    static let columns = 8

    /// The flat index reached from `index` by moving `dx` cells sideways or
    /// `dy` rows. Sideways wraps through the whole list; up and down keep the
    /// column, clamp to a short row's last cell, and stop at the first and
    /// last rows.
    static func move(from index: Int, dx: Int, dy: Int, sections: [Int], columns: Int = columns) -> Int {
        let total = sections.reduce(0, +)
        guard total > 0, columns > 0 else { return 0 }
        let current = max(0, min(index, total - 1))
        if dy == 0 { return max(0, min(current + dx, total - 1)) }
        // Rows as (first flat index, length).
        var rows: [(start: Int, count: Int)] = []
        var base = 0
        for size in sections {
            var offset = 0
            while offset < size {
                rows.append((base + offset, min(columns, size - offset)))
                offset += columns
            }
            base += size
        }
        guard let row = rows.firstIndex(where: { current >= $0.start && current < $0.start + $0.count }) else {
            return current
        }
        let target = row + dy
        guard rows.indices.contains(target) else { return current }
        let column = current - rows[row].start
        return rows[target].start + min(column, rows[target].count - 1)
    }
}
