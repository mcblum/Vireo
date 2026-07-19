import Foundation

enum AuthMethod: String, Codable { case password, oauth }

/// A configured mailbox. References a `MailServer` by name (so many accounts
/// share one server definition). The password is NOT stored here — only the
/// Keychain service under which it lives.
struct Account: Identifiable, Codable, Hashable {
    var displayName: String       // "Personal", "Work"
    var address: String           // you@example.com
    var username: String          // login — usually the address
    var server: String            // MailServer.name this account uses
    var maildir: String           // folder under ~/Mail, e.g. "gmail"
    var keychainService: String   // Keychain service holding the password
    var authMethod: AuthMethod?   // nil → password (back-compat)
    /// Power-user overrides for special folders (CommonFolder.rawValue → folder
    /// relativePath). An absent role auto-detects the sensible default.
    var folderRoles: [String: String]?
    /// Sidebar icon override (SF Symbol name + NestStyle palette key). nil =
    /// the stock person icon in the default grey. Optionals, so configs
    /// written before the feature decode unchanged.
    var icon: String?
    var color: String?
    /// The From name on OUTGOING mail ("Matt Blum"), when it should differ from
    /// `displayName` — which is the IN-APP label ("Personal", or the bare
    /// address, however you tell your accounts apart). nil/empty → displayName.
    var fromName: String?
    /// The signature inserted on drafts sent from this account — a
    /// `Signature.id` from the signature library (Settings ▸ Signatures),
    /// inserted once at draft creation (see DraftBody). nil = None; optional so
    /// configs written before the feature decode unchanged.
    var signatureID: UUID?
    /// The pre-library per-account plain-text signature ("signature" in old dev
    /// configs; never shipped in a release). Decode-only: `loadConfig` migrates
    /// it into the library (SignatureMigration) and it is never re-encoded.
    var legacySignature: String?
    /// ADDITIONAL send-as addresses (Gmail "Send mail as", custom domains,
    /// plus-addresses, role addresses). The account's own `address` remains the
    /// implicit primary identity — it is never listed here. Empty for configs
    /// written before the feature (tolerant decode), and an empty list is not
    /// re-encoded, so untouched configs round-trip byte-identical.
    var identities: [Identity]

    var id: String { address }
    var auth: AuthMethod { authMethod ?? .password }

    init(displayName: String, address: String, username: String, server: String,
         maildir: String, keychainService: String, authMethod: AuthMethod? = nil,
         folderRoles: [String: String]? = nil, icon: String? = nil,
         color: String? = nil, fromName: String? = nil, signatureID: UUID? = nil,
         identities: [Identity] = []) {
        self.displayName = displayName
        self.address = address
        self.username = username
        self.server = server
        self.maildir = maildir
        self.keychainService = keychainService
        self.authMethod = authMethod
        self.folderRoles = folderRoles
        self.icon = icon
        self.color = color
        self.fromName = fromName
        self.signatureID = signatureID
        self.legacySignature = nil
        self.identities = identities
    }

    // Custom Codable (not synthesized) for two reasons: the legacy plain-text
    // "signature" key must still DECODE (so migration can read it) but never
    // encode again, and absent optional keys must decode tolerantly.
    enum CodingKeys: String, CodingKey {
        case displayName, address, username, server, maildir, keychainService
        case authMethod, folderRoles, icon, color, fromName, signatureID, identities
        case legacySignature = "signature"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try c.decode(String.self, forKey: .displayName)
        address = try c.decode(String.self, forKey: .address)
        username = try c.decode(String.self, forKey: .username)
        server = try c.decode(String.self, forKey: .server)
        maildir = try c.decode(String.self, forKey: .maildir)
        keychainService = try c.decode(String.self, forKey: .keychainService)
        authMethod = try c.decodeIfPresent(AuthMethod.self, forKey: .authMethod)
        folderRoles = try c.decodeIfPresent([String: String].self, forKey: .folderRoles)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        fromName = try c.decodeIfPresent(String.self, forKey: .fromName)
        signatureID = try c.decodeIfPresent(UUID.self, forKey: .signatureID)
        legacySignature = try c.decodeIfPresent(String.self, forKey: .legacySignature)
        identities = try c.decodeIfPresent([Identity].self, forKey: .identities) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(address, forKey: .address)
        try c.encode(username, forKey: .username)
        try c.encode(server, forKey: .server)
        try c.encode(maildir, forKey: .maildir)
        try c.encode(keychainService, forKey: .keychainService)
        try c.encodeIfPresent(authMethod, forKey: .authMethod)
        try c.encodeIfPresent(folderRoles, forKey: .folderRoles)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encodeIfPresent(fromName, forKey: .fromName)
        try c.encodeIfPresent(signatureID, forKey: .signatureID)
        if !identities.isEmpty { try c.encode(identities, forKey: .identities) }
        // legacySignature is intentionally never encoded — the first save after
        // migration drops the old string from config.json.
    }

    /// What recipients see as the sender's name.
    var outgoingName: String {
        if let fromName, !fromName.trimmingCharacters(in: .whitespaces).isEmpty { return fromName }
        return displayName
    }

    /// The user-chosen folder for a role, if any (e.g. which folder is "Sent").
    func folder(for role: CommonFolder) -> String? { folderRoles?[role.rawValue] }
}

// MARK: - Send-as identities

extension Account {
    /// One ADDITIONAL "From" address on an account: {address, displayName},
    /// identified by address case-insensitively. `displayName` is what
    /// recipients see on mail sent as this identity; empty falls back to the
    /// account's `outgoingName`. NOTE: an identity has no signature of its own
    /// — the ACCOUNT's signature applies to everything it sends
    /// (identity-level signatures are a future feature).
    struct Identity: Codable, Hashable, Identifiable {
        var address: String
        var displayName: String

        var id: String { address.lowercased() }

        init(address: String, displayName: String = "") {
            self.address = address
            self.displayName = displayName
        }

        // Tolerant decode: a hand-edited config may omit displayName.
        enum CodingKeys: String, CodingKey { case address, displayName }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            address = try c.decode(String.self, forKey: .address)
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(address, forKey: .address)
            if !displayName.isEmpty { try c.encode(displayName, forKey: .displayName) }
        }

        /// Why adding `address` to `existing` on the account owning
        /// `ownAddress` should be refused — nil when the add is valid. Pure
        /// (settings-form validation; pinned in IdentityTests).
        static func addError(address: String, ownAddress: String, existing: [Identity]) -> String? {
            guard EmailAddress.isValidShape(address) else {
                return "That doesn\u{2019}t look like an email address."
            }
            if address.caseInsensitiveCompare(ownAddress) == .orderedSame {
                return "That\u{2019}s the account\u{2019}s own address — it already sends as itself."
            }
            if existing.contains(where: { $0.address.caseInsensitiveCompare(address) == .orderedSame }) {
                return "That address is already listed."
            }
            return nil
        }

        /// Save-time hygiene for a list edited outside the add-flow (the JSON
        /// editor): drop malformed addresses, the account's own address, and
        /// case-insensitive duplicates (first wins). Pure.
        static func sanitized(_ identities: [Identity], ownAddress: String) -> [Identity] {
            var seen = Set<String>()
            return identities.filter { identity in
                let key = identity.address.lowercased()
                guard EmailAddress.isValidShape(identity.address),
                      key != ownAddress.lowercased() else { return false }
                return seen.insert(key).inserted
            }
        }
    }

    /// The identity for `address`, when it's one of this account's
    /// (case-insensitive). nil for the account's own address.
    func identity(for address: String) -> Identity? {
        identities.first { $0.address.caseInsensitiveCompare(address) == .orderedSame }
    }

    /// True when this account can send as `address` — its own address or one
    /// of its identities (case-insensitive).
    func sends(as address: String) -> Bool {
        self.address.caseInsensitiveCompare(address) == .orderedSame || identity(for: address) != nil
    }

    /// The From line for outgoing mail sent as `sendAs`: nil, the account's
    /// own address, or an address it doesn't cover (a stale draft whose
    /// identity was deleted) → the primary (`outgoingName` + `address`); one
    /// of `identities` → its display name (falling back to `outgoingName`
    /// when empty) + that address. The signature is NOT affected — it stays
    /// the account's (see `Identity`).
    func outgoingFrom(as sendAs: String?) -> EmailAddress {
        guard let sendAs, let identity = identity(for: sendAs) else {
            return EmailAddress(name: outgoingName, address: address)
        }
        let name = identity.displayName.trimmingCharacters(in: .whitespaces)
        return EmailAddress(name: name.isEmpty ? outgoingName : name, address: identity.address)
    }
}
