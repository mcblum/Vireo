import Foundation

/// Someone the autocomplete can offer. Three sources feed one list (0.0.81):
/// people harvested from mail headers (`notmuch address`), people in the macOS
/// address book, and people you typed in yourself. They merge by address, so a
/// person who is all three appears once.
struct Contact: Identifiable, Hashable, Codable {
    /// Where this person came from. Drives which name wins on a merge, how the
    /// row ranks, and whether Vireo may edit them (only `.userCreated` lives in
    /// Vireo's own book — the other two are read-only reflections of mail and
    /// the address book).
    enum Source: String, Codable, Hashable {
        case harvested
        case addressBook
        case userCreated
    }

    var id: String { address }       // normalized lowercase email
    let address: String
    var name: String?
    var seenCount: Int
    var lastSeen: Date
    /// Tolerant default: every cached contact written before 0.0.81 is harvested.
    var source: Source = .harvested

    /// Rank score for autocomplete ordering (frequency, tie-broken by recency).
    ///
    /// The source boost settles ties between people you know differently.
    /// Someone you actually correspond with still wins — `seenCount` is 100
    /// plus the number of your messages they were on, above every boost, so
    /// the people you write to most lead — but below that, a person
    /// you deliberately typed into your own book should beat a name Vireo only
    /// ever saw in a Cc header, and someone in your address book should beat
    /// one it scraped.
    var rank: Double {
        Double(seenCount) + sourceBoost + lastSeen.timeIntervalSince1970 / 1_000_000_000
    }

    /// Someone you have sent mail to (the line derived trust reads too).
    var isCorrespondent: Bool { seenCount >= 100 }

    /// The published order: higher rank first, then by address. Rank ties are
    /// the norm (everyone you have emailed scores the same), and without a
    /// tiebreak their order came from a Dictionary — so which six people
    /// autocomplete offered changed from one launch to the next.
    static func outranks(_ a: Contact, _ b: Contact) -> Bool {
        a.rank != b.rank ? a.rank > b.rank : a.address.lowercased() < b.address.lowercased()
    }

    /// A name worth showing and matching: not blank, and not just the address
    /// repeated (mail clients write `"a@b.c" <a@b.c>` when they have nothing better).
    static func isRealName(_ name: String?, for address: String) -> Bool {
        guard let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return false }
        return name.lowercased() != address.lowercased()
    }

    private var sourceBoost: Double {
        switch source {
        case .userCreated: return 50
        case .addressBook: return 10
        case .harvested:   return 0
        }
    }

    /// Merge the same person seen from two sources. Correspondence history is
    /// whichever side actually has it; the NAME follows source precedence —
    /// what you typed beats your address book, which beats a mail header,
    /// because that is the order of how deliberate each one is.
    func merged(with other: Contact) -> Contact {
        let (preferred, fallback) = Self.precedence(self) >= Self.precedence(other)
            ? (self, other) : (other, self)
        return Contact(address: preferred.address,
                       name: preferred.name ?? fallback.name,
                       seenCount: max(seenCount, other.seenCount),
                       lastSeen: max(lastSeen, other.lastSeen),
                       source: preferred.source)
    }

    private static func precedence(_ c: Contact) -> Int {
        switch c.source {
        case .userCreated: return 2
        case .addressBook: return 1
        case .harvested:   return 0
        }
    }
}

extension Contact {
    // Hand-written so `source` decodes TOLERANTLY. Swift's synthesized
    // `init(from:)` ignores property defaults and throws on a missing key, and
    // every contacts-cache.json written before 0.0.81 lacks this one — the
    // synthesized version failed the whole decode, which silently wipes the
    // warm-start cache and leaves autocomplete dead for the first minute of
    // every launch (the exact failure that cache exists to prevent).
    enum CodingKeys: String, CodingKey { case address, name, seenCount, lastSeen, source }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        address = try c.decode(String.self, forKey: .address)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        seenCount = try c.decode(Int.self, forKey: .seenCount)
        lastSeen = try c.decode(Date.self, forKey: .lastSeen)
        source = try c.decodeIfPresent(Source.self, forKey: .source) ?? .harvested
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(address, forKey: .address)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(seenCount, forKey: .seenCount)
        try c.encode(lastSeen, forKey: .lastSeen)
        try c.encode(source, forKey: .source)
    }
}
