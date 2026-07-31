import XCTest
@testable import Vireo

/// The generated mbsyncrc's auth wiring: OAuth accounts must come out as
/// XOAUTH2 (served by the bundled SASL plugin via SASL_PATH), password
/// accounts as mbsync's built-in LOGIN — and both read the app-refreshed
/// credential file, never the Keychain.
final class MbsyncConfigTests: XCTestCase {

    private func account(auth: AuthMethod) -> Account {
        Account(displayName: "Me", address: "me@example.com", username: "me@example.com",
                server: "Gmail", maildir: "me_example_com", keychainService: "Vireo",
                authMethod: auth)
    }

    func test_oauthAccount_rendersXOAUTH2_withTokenFilePassCmd() {
        let rc = MbsyncConfig.generate(servers: [.gmail], accounts: [account(auth: .oauth)])
        XCTAssertTrue(rc.contains("AuthMechs XOAUTH2"))
        let token = MbsyncConfig.tokenURL(for: account(auth: .oauth)).path
        XCTAssertTrue(rc.contains("PassCmd \"cat '\(token)'\""))
        XCTAssertFalse(rc.contains("security find-generic-password"))
    }

    func test_passwordAccount_rendersLOGIN() {
        let rc = MbsyncConfig.generate(servers: [.gmail], accounts: [account(auth: .password)])
        XCTAssertTrue(rc.contains("AuthMechs LOGIN"))
        XCTAssertFalse(rc.contains("XOAUTH2"))
    }

    // MARK: - TLSType golden renders (mbsync speaks STARTTLS natively)

    private func serverAccount(server: String) -> Account {
        Account(displayName: "Me", address: "me@example.com", username: "me@example.com",
                server: server, maildir: "me_example_com", keychainService: "Vireo",
                authMethod: .password)
    }

    func test_starttlsServer_goldenIMAPAccountBlock() {
        let server = MailServer(name: "Dovecot", imapHost: "imap.example.com", imapPort: 993,
                                smtpHost: "smtp.example.com", smtpPort: 465)
            .changingIMAPTLSMode(to: .starttls)   // also swaps the port default → 143
        let account = serverAccount(server: "Dovecot")
        let rc = MbsyncConfig.generate(servers: [server], accounts: [account])
        let golden = """
        IMAPAccount me_example_com
        Host imap.example.com
        Port 143
        User me@example.com
        PassCmd "cat '\(MbsyncConfig.tokenURL(for: account).path)'"
        TLSType STARTTLS
        AuthMechs LOGIN
        """
        XCTAssertTrue(rc.contains(golden), "generated:\n\(rc)")
    }

    func test_implicitServer_goldenIMAPAccountBlock_staysIMAPS() {
        let account = serverAccount(server: "Gmail")
        let rc = MbsyncConfig.generate(servers: [.gmail], accounts: [account])
        let golden = """
        IMAPAccount me_example_com
        Host imap.gmail.com
        Port 993
        User me@example.com
        PassCmd "cat '\(MbsyncConfig.tokenURL(for: account).path)'"
        TLSType IMAPS
        AuthMechs LOGIN
        """
        XCTAssertTrue(rc.contains(golden), "generated:\n\(rc)")
    }

    func test_icloudBuiltin_goldenIMAPAccountBlock() {
        // The iCloud preset renders like any password IMAP account — IMAPS on
        // the IMAP side — and its SMTP-side STARTTLS must not leak into the
        // (IMAP-only) mbsyncrc.
        let account = serverAccount(server: "iCloud")
        let rc = MbsyncConfig.generate(servers: [.icloud], accounts: [account])
        let golden = """
        IMAPAccount me_example_com
        Host imap.mail.me.com
        Port 993
        User me@example.com
        PassCmd "cat '\(MbsyncConfig.tokenURL(for: account).path)'"
        TLSType IMAPS
        AuthMechs LOGIN
        """
        XCTAssertTrue(rc.contains(golden), "generated:\n\(rc)")
        XCTAssertFalse(rc.contains("STARTTLS"))
    }

    // MARK: - CertificateFile (Proton Bridge's self-signed localhost cert)

    func test_certificateFile_rendersBetweenTLSTypeAndAuthMechs_quoted() {
        // Quoted on purpose: the Bridge cert path contains "Application Support".
        let server = MailServer.protonBridgeDefaults(
            certificateFile: "/Users/me/Library/Application Support/protonmail/bridge-v3/cert.pem")
        let account = serverAccount(server: "Proton Bridge")
        let rc = MbsyncConfig.generate(servers: [server], accounts: [account])
        let golden = """
        TLSType STARTTLS
        CertificateFile "/Users/me/Library/Application Support/protonmail/bridge-v3/cert.pem"
        AuthMechs LOGIN
        """
        XCTAssertTrue(rc.contains(golden), "generated:\n\(rc)")
        XCTAssertTrue(rc.contains("Port 1143"))
        XCTAssertTrue(rc.contains("\"!All Mail\""),
                      "All Mail duplicates every synced message — excluded like Gmail's virtual labels")
    }

    func test_noCertificateFile_lineOmitted() {
        let rc = MbsyncConfig.generate(servers: [.gmail], accounts: [account(auth: .password)])
        XCTAssertFalse(rc.contains("CertificateFile"))
    }

    // MARK: - Vault exclusion (BACKUPS.md §2.1 — defense-in-depth)

    func test_generatedPatterns_excludeVault() {
        let rc = MbsyncConfig.generate(servers: [.gmail], accounts: [account(auth: .password)])
        XCTAssertTrue(rc.contains("\"!Vault*\""), "generated:\n\(rc)")
    }

    func test_smtpTLSMode_neverLeaksIntoMbsyncrc() {
        // mbsync is IMAP-only — the SMTP mode must not perturb its render.
        var server = MailServer(name: "iCloud", imapHost: "imap.mail.me.com", imapPort: 993,
                                smtpHost: "smtp.mail.me.com", smtpPort: 465)
        server = server.changingSMTPTLSMode(to: .starttls)
        let rc = MbsyncConfig.generate(servers: [server], accounts: [serverAccount(server: "iCloud")])
        XCTAssertTrue(rc.contains("TLSType IMAPS"), "IMAP side stays implicit")
        XCTAssertFalse(rc.contains("STARTTLS"))
    }
}
