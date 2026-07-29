import Foundation

/// One choice in the composer's From picker: an account sending as its own
/// address (`identityAddress == nil`) or as one of its send-as identities.
/// Pure value — the option list and selection matching are pinned in
/// FromOptionsTests.
struct FromOption: Hashable, Identifiable {
    /// The owning account's own address (`Account.id`) — what the send path
    /// resolves credentials/signature/Sent-folder from.
    let accountAddress: String
    /// The send-as identity address, nil for the account's own address.
    let identityAddress: String?
    /// Menu rendering: "Display Name  <address>" (bare address when the
    /// identity has no display name).
    let display: String

    var id: String { "\(accountAddress.lowercased())|\(identityAddress?.lowercased() ?? "")" }
}

enum FromOptions {
    /// The picker options one account contributes: its own address first, then
    /// its identities in stored order.
    static func options(for account: Account) -> [FromOption] {
        let primary = FromOption(accountAddress: account.address,
                                 identityAddress: nil,
                                 display: display(name: account.displayName, address: account.address))
        let identities = account.identities.map { identity in
            FromOption(accountAddress: account.address,
                       identityAddress: identity.address,
                       display: display(name: identity.displayName, address: identity.address))
        }
        return [primary] + identities
    }

    /// Every option across all accounts, account-major (the composer shows the
    /// picker only when there is more than one).
    static func options(for accounts: [Account]) -> [FromOption] {
        accounts.flatMap { options(for: $0) }
    }

    /// The option matching a draft's stored choice (case-insensitive). A stale
    /// identity (deleted from Settings since the draft was saved) falls back
    /// to its account's own address; an unknown account → nil (caller falls
    /// back to the first option).
    static func selected(in options: [FromOption],
                         accountAddress: String?, identityAddress: String?) -> FromOption? {
        guard let accountAddress else { return nil }
        let account = accountAddress.lowercased()
        let identity = identityAddress?.lowercased()
        if let exact = options.first(where: {
            $0.accountAddress.lowercased() == account && $0.identityAddress?.lowercased() == identity
        }) { return exact }
        return options.first {
            $0.accountAddress.lowercased() == account && $0.identityAddress == nil
        }
    }

    private static func display(name: String, address: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        // A display name that IS the address rendered "addr  <addr>" — every
        // row doubled (field screenshot 2026-07-29). Bare address in that case.
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare(address) == .orderedSame {
            return address
        }
        return "\(trimmed)  <\(address)>"
    }
}
