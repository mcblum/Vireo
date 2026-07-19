import Foundation

/// The reply arithmetic, extracted from `AppState.reply` into pure
/// input→answer logic (2026-07-19 architecture review): which account —
/// and which send-as identity — a reply comes FROM, and who it goes To/Cc.
/// No I/O, no state; pinned in ReplyBuilderTests.
enum ReplyBuilder {

    /// The addresses one account answers to: its own address plus its send-as
    /// identities (see `Account.Identity`).
    struct AccountAddresses: Equatable {
        let primary: String
        let identities: [String]

        init(primary: String, identities: [String] = []) {
            self.primary = primary
            self.identities = identities
        }

        init(_ account: Account) {
            self.init(primary: account.address, identities: account.identities.map(\.address))
        }
    }

    /// The From a reply resolves to: the owning account's address, plus the
    /// send-as identity address when an identity (not the primary) matched.
    struct ResolvedFrom: Equatable {
        let primary: String
        let identity: String?
    }

    /// Who a reply comes from. Account-major, all comparisons case-insensitive:
    ///
    /// 1. I sent the message (from an account's own address, or one of its
    ///    identities) → reply from that same account — and the same identity,
    ///    so a thread started as an alias stays the alias.
    /// 2. It was sent TO me → the first account (in configured order) whose
    ///    own address appears in `recipients` (To + Cc + Delivered-To at the
    ///    call site); within each account the primary beats an identity match.
    /// 3. Nothing matches (a forward, a list) → nil; the caller falls back to
    ///    the default sending account.
    static func resolveFrom(accounts: [AccountAddresses],
                            sender: String, recipients: [String]) -> ResolvedFrom? {
        let senderKey = sender.lowercased()
        for account in accounts {
            if account.primary.lowercased() == senderKey {
                return ResolvedFrom(primary: account.primary, identity: nil)
            }
            if let alias = account.identities.first(where: { $0.lowercased() == senderKey }) {
                return ResolvedFrom(primary: account.primary, identity: alias)
            }
        }
        let recipientKeys = Set(recipients.map { $0.lowercased() })
        for account in accounts {
            if recipientKeys.contains(account.primary.lowercased()) {
                return ResolvedFrom(primary: account.primary, identity: nil)
            }
            if let alias = account.identities.first(where: { recipientKeys.contains($0.lowercased()) }) {
                return ResolvedFrom(primary: account.primary, identity: alias)
            }
        }
        return nil
    }

    /// Every address that is "me" (lowercased): account addresses AND their
    /// identities — so reply-all never mails any of my own addresses back.
    static func ownAddresses(_ accounts: [AccountAddresses]) -> Set<String> {
        Set(accounts.flatMap { [$0.primary.lowercased()] + $0.identities.map { $0.lowercased() } })
    }

    struct Recipients: Equatable {
        var to: [EmailAddress]
        var cc: [EmailAddress]
    }

    /// The To/Cc lines of a reply — never including any of my own addresses
    /// (`own`, from `ownAddresses`), deduped case-insensitively, order
    /// preserved:
    ///
    /// - I sent the original → don't reply to myself; address the original
    ///   recipients. Reply-all keeps everyone (To + Cc); a plain reply targets
    ///   the To line, promoting a Cc when I had only Cc'd people.
    /// - Someone else sent it → reply to the sender; reply-all adds the rest.
    static func recipients(replyingTo sender: EmailAddress,
                           to: [EmailAddress], cc: [EmailAddress],
                           all: Bool, own: Set<String>) -> Recipients {
        var outTo: [EmailAddress]
        var outCc: [EmailAddress] = []
        var seen = Set<String>()
        func clean(_ list: [EmailAddress]) -> [EmailAddress] {
            list.filter { p in
                let a = p.address.lowercased()
                guard !a.isEmpty, !own.contains(a) else { return false }   // drop my addresses + empties
                return seen.insert(a).inserted                              // dedup across To+Cc
            }
        }

        if own.contains(sender.address.lowercased()) {
            outTo = clean(to)
            outCc = all ? clean(cc) : []
            if outTo.isEmpty {   // I only put people in Cc → promote one to be the addressee
                if !outCc.isEmpty { outTo = [outCc.removeFirst()] }
                else if let first = clean(cc).first { outTo = [first] }   // plain reply: pull from Cc
            }
        } else {
            outTo = [sender]
            seen.insert(sender.address.lowercased())   // so the sender isn't duplicated into Cc
            if all { outCc = clean(to + cc) }
        }
        return Recipients(to: outTo, cc: outCc)
    }
}
