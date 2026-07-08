import Foundation

/// Harvests correspondents from notmuch and feeds them into ContactsStore.
/// Runs after each sync so the To: autocomplete is always current.
actor ContactsIndexer {
    private let notmuch: NotmuchClient
    private let store: ContactsStore

    init(notmuch: NotmuchClient, store: ContactsStore) {
        self.notmuch = notmuch
        self.store = store
    }

    /// Full reindex: pull every address notmuch knows, upsert in one transaction.
    func reindex() async throws {
        let addresses = try await notmuch.addresses()
        try await store.upsert(addresses, seenAt: Date())
    }
}

/// In-memory fuzzy matcher for the To: field. Operates on the (small) loaded
/// contact set — sub-millisecond, no DB round-trip per keystroke.
struct ContactMatcher {
    let contacts: [Contact]   // pre-sorted by rank

    /// Subsequence fuzzy match against name + address, rank-weighted.
    func match(_ needle: String, limit: Int = 8) -> [Contact] {
        guard !needle.isEmpty else { return Array(contacts.prefix(limit)) }
        let q = needle.lowercased()
        return contacts
            .filter { Self.fuzzy(q, in: $0.address.lowercased())
                   || Self.fuzzy(q, in: ($0.name ?? "").lowercased()) }
            .prefix(limit)
            .map { $0 }
    }

    /// True if `needle` chars appear in order within `haystack`.
    private static func fuzzy(_ needle: String, in haystack: String) -> Bool {
        var i = needle.startIndex
        for c in haystack where i < needle.endIndex && c == needle[i] {
            i = needle.index(after: i)
        }
        return i == needle.endIndex
    }
}
