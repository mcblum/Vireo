import Foundation

/// A reusable server definition. Define once ("Gmail", "Fastmail", "My Dovecot")
/// and point many accounts at it — so adding the 5th mailbox on the same host is
/// just an address + password, not a re-entry of host/port settings.
struct MailServer: Identifiable, Codable, Hashable {
    var name: String          // human reference, e.g. "Gmail" — accounts cite this
    var imapHost: String
    var imapPort: Int
    var smtpHost: String
    var smtpPort: Int
    /// mbsync folder patterns to sync; nil → a sensible cross-provider default.
    var patterns: [String]? = nil
    /// mbsync TLSType for the IMAP connection; nil → "IMAPS" (implicit TLS, the
    /// only mode real servers get). "None" exists solely for the localhost
    /// integration-test fixture (scripts/integration-test.sh) — never set it on
    /// a server users can reach.
    var imapTLSType: String? = nil
    /// OAuth client (desktop app) for accounts on this server using authMethod=oauth.
    var oauthClientID: String? = nil
    var oauthClientSecret: String? = nil

    var id: String { name }

    static let gmail = MailServer(
        name: "Gmail",
        imapHost: "imap.gmail.com", imapPort: 993,
        smtpHost: "smtp.gmail.com", smtpPort: 465)
}
