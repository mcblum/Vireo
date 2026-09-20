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
    /// Someone you actually correspond with still wins — `seenCount` is 100 for
    /// anyone you have emailed, above every boost — but below that, a person
    /// you deliberately typed into your own book should beat a name Vireo only
    /// ever saw in a Cc header, and someone in your address book should beat
    /// one it scraped.
    var rank: Double {
        Double(seenCount) + sourceBoost + lastSeen.timeIntervalSince1970 / 1_000_000_000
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
