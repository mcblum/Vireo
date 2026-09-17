import Foundation

/// Connection security for a mail protocol. `implicitTLS` = TLS from the first
/// byte (IMAPS:993 / SMTPS:465 — the default). `starttls` = connect in plain
/// text, then upgrade to TLS in-protocol BEFORE any credentials are sent
/// (IMAP:143 / submission:587 — what iCloud SMTP and Proton Bridge require).
/// There is deliberately no plaintext-auth mode: a STARTTLS server that
/// refuses the upgrade fails the connection (see SECURITY.md §1).
enum TLSMode: String, Codable, CaseIterable, Identifiable {
    case implicitTLS = "implicit"
    case starttls = "STARTTLS"

    var id: String { rawValue }
    /// Picker label ("TLS" reads better than "implicit" in a form row).
    var label: String { self == .starttls ? "STARTTLS" : "TLS" }
    /// The port convention each mode carries, used by the Settings forms to
    /// swap a port that still sits at the other mode's default.
    var defaultIMAPPort: Int { self == .starttls ? 143 : 993 }
    var defaultSMTPPort: Int { self == .starttls ? 587 : 465 }
}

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
    /// mbsync TLSType for the IMAP connection; nil → "IMAPS" (implicit TLS).
    /// "STARTTLS" → plaintext connect + in-protocol upgrade (mbsync supports it
    /// natively; the app's own IMAPClient mirrors it). "None" exists solely for
    /// the localhost integration-test fixture (scripts/integration-test.sh) —
    /// never set it on a server users can reach. Optional so configs written
    /// before the field decode unchanged as IMAPS.
    var imapTLSType: String? = nil
    /// SMTP connection security; nil → implicit TLS (SMTPS, port 465).
    /// "STARTTLS" → plaintext connect + in-protocol upgrade (port 587).
    /// Optional so existing configs decode unchanged as implicit.
    var smtpTLSType: String? = nil
    /// OAuth client (desktop app) for accounts on this server using authMethod=oauth.
    var oauthClientID: String? = nil
    var oauthClientSecret: String? = nil
    /// Absolute path to a PEM certificate mbsync should additionally trust for
    /// this server (rendered as mbsync's `CertificateFile`). Exists for servers
    /// whose certificate no public chain vouches for — Proton Mail Bridge's
    /// self-signed localhost cert is the motivating case: the bundled mbsync
    /// links its own OpenSSL, so even a cert the user trusted in Keychain
    /// (Bridge's own setup step, which is what the app's Network.framework
    /// clients rely on) is invisible to it. Optional so existing configs
    /// decode unchanged.
    var certificateFile: String? = nil

    var id: String { name }

    // MARK: - TLS mode (typed view over the persisted strings)

    /// The IMAP security mode the UI edits. Reading maps anything that isn't
    /// "STARTTLS" — including nil and the fixture-only "None" — to implicit.
    /// The setter only writes when the mode actually changes, so flipping a
    /// picker never clobbers a fixture's "None" with "IMAPS".
    var imapTLSMode: TLSMode {
        get { Self.mode(from: imapTLSType) }
        set {
            guard newValue != imapTLSMode else { return }
            imapTLSType = newValue == .starttls ? "STARTTLS" : nil
        }
    }

    /// The SMTP security mode (same semantics as `imapTLSMode`).
    var smtpTLSMode: TLSMode {
        get { Self.mode(from: smtpTLSType) }
        set {
            guard newValue != smtpTLSMode else { return }
            smtpTLSType = newValue == .starttls ? "STARTTLS" : nil
        }
    }

    private static func mode(from tlsType: String?) -> TLSMode {
        tlsType?.caseInsensitiveCompare("STARTTLS") == .orderedSame ? .starttls : .implicitTLS
    }

    /// Copy with the IMAP TLS mode changed. A port still sitting at the old
    /// mode's default follows to the new mode's default (993↔143); a custom
    /// port is left alone. Pure, so the Settings forms stay logic-free.
    func changingIMAPTLSMode(to mode: TLSMode) -> MailServer {
        var copy = self
        let previous = imapTLSMode
        copy.imapTLSMode = mode
        if imapPort == previous.defaultIMAPPort { copy.imapPort = mode.defaultIMAPPort }
        return copy
    }

    /// True when both halves of an OAuth client are present. The account form
    /// gates Google sign-in on this: one half filled in is not a usable client,
    /// and `OutboxEngine.oauthClient(for:)` falls through to the embedded
    /// default in exactly the same cases.
    var hasOAuthClient: Bool {
        guard let id = oauthClientID, !id.isEmpty,
              let secret = oauthClientSecret, !secret.isEmpty else { return false }
        return true
    }

    /// Copy with the SMTP TLS mode changed (port default swap 465↔587).
    func changingSMTPTLSMode(to mode: TLSMode) -> MailServer {
        var copy = self
        let previous = smtpTLSMode
        copy.smtpTLSMode = mode
        if smtpPort == previous.defaultSMTPPort { copy.smtpPort = mode.defaultSMTPPort }
        return copy
    }

    // MARK: - Gmail (prefilled default — NOT an implicit built-in)

    /// The fixed name of the Gmail server. Accounts cite it; the account form
    /// saves under it, so there is exactly one Gmail server in a config.
    static let gmailName = "Gmail"

    /// Gmail's endpoints, prefilled. Unlike iCloud/Yahoo/AOL this is **not** a
    /// built-in: Vireo ships no Google OAuth client, so a user who wants OAuth
    /// registers their own and its client ID/secret have to live somewhere
    /// persistent and editable. That makes Gmail a stored, user-managed server
    /// on the Proton Bridge pattern (Settings ▸ Servers), carrying the
    /// credentials on `oauthClientID`/`oauthClientSecret`. App-password Gmail
    /// accounts use the same server with those fields left empty.
    static let gmail = MailServer(
        name: gmailName,
        imapHost: "imap.gmail.com", imapPort: 993,
        smtpHost: "smtp.gmail.com", smtpPort: 465)

    /// Apple's mail servers for iCloud (covers @icloud.com/@me.com/@mac.com and
    /// iCloud+ custom domains). IMAP is implicit TLS on 993; SMTP is the 587
    /// submission port with STARTTLS — Apple offers no implicit-TLS (465)
    /// submission endpoint, so this preset is the real-world shape the
    /// STARTTLS plumbing exists for.
    static let icloud = MailServer(
        name: "iCloud",
        imapHost: "imap.mail.me.com", imapPort: 993,
        smtpHost: "smtp.mail.me.com", smtpPort: 587,
        smtpTLSType: "STARTTLS")

    /// Yahoo Mail — real IMAP behind an app password (like iCloud, no OAuth
    /// for third-party clients without a partner program). Both sides are
    /// implicit TLS on the standard ports.
    static let yahoo = MailServer(
        name: "Yahoo",
        imapHost: "imap.mail.yahoo.com", imapPort: 993,
        smtpHost: "smtp.mail.yahoo.com", smtpPort: 465)

    /// AOL Mail — Yahoo's infrastructure under the old brand, same
    /// app-password model on AOL's own hostnames.
    static let aol = MailServer(
        name: "AOL",
        imapHost: "imap.aol.com", imapPort: 993,
        smtpHost: "smtp.aol.com", smtpPort: 465)

    // MARK: - Proton Mail Bridge (prefilled default — NOT an implicit built-in)

    /// The fixed name of the Proton prefill server. The account form's Proton
    /// segment derives from (and saves under) this name.
    static let protonBridgeName = "Proton Bridge"

    /// Bridge's "All Mail" mirrors every message already synced in its real
    /// folder — the Gmail Important/Starred rationale — so skip it.
    static let protonBridgePatterns = ["*", "!All Mail"]

    /// Proton Mail has no public IMAP endpoint — mail flows through the local
    /// Proton Mail Bridge app (included with paid Proton plans), which serves
    /// IMAP/SMTP on localhost with STARTTLS and a self-signed certificate.
    /// These are Bridge's factory ports; users can change them in Bridge, so
    /// unlike Gmail/iCloud this prefill becomes a normal user-managed server
    /// (persisted, editable in Settings ▸ Servers), never a reserved built-in.
    static func protonBridgeDefaults(certificateFile: String?) -> MailServer {
        MailServer(name: protonBridgeName,
                   imapHost: "127.0.0.1", imapPort: 1143,
                   smtpHost: "127.0.0.1", smtpPort: 1025,
                   patterns: protonBridgePatterns,
                   imapTLSType: "STARTTLS", smtpTLSType: "STARTTLS",
                   certificateFile: certificateFile)
    }

    /// Bridge's PEM certificate on disk, for mbsync's `CertificateFile`:
    /// Bridge v3's location first, then legacy v2's. Neither existing (Bridge
    /// not installed yet) falls back to the v3 default path — Bridge writes it
    /// on first launch, so an account saved BEFORE installing Bridge comes
    /// good on its own once Bridge is set up.
    static func protonBridgeCertificate(home: String = NSHomeDirectory(),
                                        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        let candidates = [
            "\(home)/Library/Application Support/protonmail/bridge-v3/cert.pem",
            "\(home)/Library/Application Support/protonmail/bridge/cert.pem",
        ]
        return candidates.first(where: exists) ?? candidates[0]
    }

    /// The implicit built-in presets. Accounts cite them by name; they are
    /// never stored in config.json (any stray stored copy is dropped on load),
    /// and they never appear in the Servers pane or the account form's IMAP
    /// server picker — both render the user-managed `servers` list, which the
    /// load filter keeps builtin-free. `AppState.resolvedServers` folds a
    /// preset back in only while an account references it.
    ///
    /// These are the app-password-only providers: nothing about them is
    /// user-configurable, so nothing needs storing. **Gmail is deliberately
    /// absent** — see `gmail` above.
    static let builtins: [MailServer] = [.icloud, .yahoo, .aol]

    /// The built-in preset for `name`, if it is one ("iCloud" / "Yahoo" / "AOL").
    static func builtin(named name: String) -> MailServer? {
        builtins.first { $0.name == name }
    }

    /// True when `name` is reserved for a built-in preset.
    static func isBuiltinName(_ name: String) -> Bool { builtin(named: name) != nil }
}
