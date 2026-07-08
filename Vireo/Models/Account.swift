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

    var id: String { address }
    var auth: AuthMethod { authMethod ?? .password }

    init(displayName: String, address: String, username: String, server: String,
         maildir: String, keychainService: String, authMethod: AuthMethod? = nil,
         folderRoles: [String: String]? = nil, icon: String? = nil,
         color: String? = nil, fromName: String? = nil, signatureID: UUID? = nil) {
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
    }

    // Custom Codable (not synthesized) for two reasons: the legacy plain-text
    // "signature" key must still DECODE (so migration can read it) but never
    // encode again, and absent optional keys must decode tolerantly.
    enum CodingKeys: String, CodingKey {
        case displayName, address, username, server, maildir, keychainService
        case authMethod, folderRoles, icon, color, fromName, signatureID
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
