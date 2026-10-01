import Foundation

/// The composer's three recipient rows. `field` maps back to the focus enum
/// (which also carries Subject, so it can't be this type).
enum RecipientSlot: CaseIterable, Equatable {
    case to, cc, bcc

    var label: String {
        switch self {
        case .to: "To"
        case .cc: "Cc"
        case .bcc: "Bcc"
        }
    }

    var field: ComposeView.Field {
        switch self {
        case .to: .to
        case .cc: .cc
        case .bcc: .bcc
        }
    }
}

/// One chip that can change rows: an address pill or a mailing-list chip.
enum RecipientItem: Equatable {
    case address(EmailAddress)
    case list(MailingListRef)

    /// Same chip regardless of display name — addresses compare
    /// case-insensitively, lists by id.
    func matches(_ other: RecipientItem) -> Bool {
        switch (self, other) {
        case let (.address(a), .address(b)): a.address.lowercased() == b.address.lowercased()
        case let (.list(a), .list(b)): a.id == b.id
        default: false
        }
    }
}

/// Someone already on this draft, and the row they sit in — what the
/// autocomplete offers when you start typing a name that's in another row.
struct DraftRecipient: Equatable {
    let address: EmailAddress
    let row: RecipientSlot
}

/// The draft's recipient rows as a value, so moving a chip between rows is a
/// pure function the tests can drive without a view or a ComposeDraft.
struct RecipientBuckets: Equatable {
    var to: [EmailAddress] = []
    var cc: [EmailAddress] = []
    var bcc: [EmailAddress] = []
    var toLists: [MailingListRef] = []
    var ccLists: [MailingListRef] = []
    var bccLists: [MailingListRef] = []

    /// `item` moved to the END of `row`, and out of every other row. A person
    /// in To and Bcc at once is never what anyone means, so a move is a move,
    /// never a copy. Moving a chip onto its own row changes nothing.
    func moving(_ item: RecipientItem, to row: RecipientSlot) -> RecipientBuckets {
        guard !contains(item, in: row) else { return self }
        var out = RecipientBuckets()
        out.to = to.filter { !item.matches(.address($0)) }
        out.cc = cc.filter { !item.matches(.address($0)) }
        out.bcc = bcc.filter { !item.matches(.address($0)) }
        out.toLists = toLists.filter { !item.matches(.list($0)) }
        out.ccLists = ccLists.filter { !item.matches(.list($0)) }
        out.bccLists = bccLists.filter { !item.matches(.list($0)) }
        switch (item, row) {
        case let (.address(a), .to): out.to.append(a)
        case let (.address(a), .cc): out.cc.append(a)
        case let (.address(a), .bcc): out.bcc.append(a)
        case let (.list(l), .to): out.toLists.append(l)
        case let (.list(l), .cc): out.ccLists.append(l)
        case let (.list(l), .bcc): out.bccLists.append(l)
        }
        return out
    }

    func contains(_ item: RecipientItem, in row: RecipientSlot) -> Bool {
        switch item {
        case .address: addresses(in: row).contains { item.matches(.address($0)) }
        case .list: lists(in: row).contains { item.matches(.list($0)) }
        }
    }

    /// Every address on the draft outside `row`, in To → Cc → Bcc order.
    func recipients(outside row: RecipientSlot) -> [DraftRecipient] {
        RecipientSlot.allCases.filter { $0 != row }.flatMap { other in
            addresses(in: other).map { DraftRecipient(address: $0, row: other) }
        }
    }

    func addresses(in row: RecipientSlot) -> [EmailAddress] {
        switch row {
        case .to: to
        case .cc: cc
        case .bcc: bcc
        }
    }

    private func lists(in row: RecipientSlot) -> [MailingListRef] {
        switch row {
        case .to: toLists
        case .cc: ccLists
        case .bcc: bccLists
        }
    }
}

enum RecipientSuggest {
    /// Draft recipients (from OTHER rows) whose name or address fuzzy-matches
    /// `query` — the same subsequence match the contact book uses, so a name
    /// that would surface from contacts surfaces from the draft too. Someone
    /// who replied-all'd you isn't necessarily in the harvested contacts yet.
    static func draftMatches(_ query: String, in candidates: [DraftRecipient]) -> [DraftRecipient] {
        guard !query.isEmpty, !candidates.isEmpty else { return [] }
        let asContacts = candidates.map {
            Contact(address: $0.address.address, name: $0.address.name, seenCount: 0, lastSeen: .distantPast)
        }
        let hits = Set(ContactMatcher(contacts: asContacts)
            .match(query, limit: candidates.count)
            .map { $0.address.lowercased() })
        return candidates.filter { hits.contains($0.address.address.lowercased()) }
    }
}

extension ComposeDraft {
    var recipientBuckets: RecipientBuckets {
        RecipientBuckets(to: to, cc: cc, bcc: bcc,
                         toLists: toLists, ccLists: ccLists, bccLists: bccLists)
    }

    /// Move a chip between rows (drag, chip menu, or picking a draft
    /// recipient from the autocomplete), revealing the destination row.
    func move(_ item: RecipientItem, to row: RecipientSlot) {
        let next = recipientBuckets.moving(item, to: row)
        guard next != recipientBuckets else { return }
        to = next.to; cc = next.cc; bcc = next.bcc
        toLists = next.toLists; ccLists = next.ccLists; bccLists = next.bccLists
        if row == .cc { showCc = true }
        if row == .bcc { showBcc = true }
    }
}
