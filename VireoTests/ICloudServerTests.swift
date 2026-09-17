import XCTest
@testable import Vireo

/// The iCloud implicit built-in server: the preset's shape (IMAP 993 implicit
/// TLS, SMTP 587 STARTTLS — the real-world config the STARTTLS plumbing exists
/// for) and the Gmail-mirrored implicit mechanics — never persisted, any stray
/// stored copy dropped on load, folded into `resolvedServers` only while an
/// account cites it, and absent from the user-managed `servers` list (the seam
/// the Servers pane and the account form's IMAP picker both render).
///
/// Isolation (TESTING.md): every AppState here runs against a temp
/// `supportDirectoryOverride` — a bare AppState would read (and the built-in
/// drop would WRITE) the maintainer's real config.
@MainActor
final class ICloudServerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-server-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func writeConfig(_ json: String) throws {
        try Data(json.utf8).write(to: tempRoot.appendingPathComponent("config.json"))
    }

    // MARK: - Preset shape

    func test_preset_imapImplicitTLS993_smtpSTARTTLS587() {
        let s = MailServer.icloud
        XCTAssertEqual(s.name, "iCloud")
        XCTAssertEqual(s.imapHost, "imap.mail.me.com")
        XCTAssertEqual(s.imapPort, 993)
        XCTAssertEqual(s.imapTLSMode, .implicitTLS)
        XCTAssertNil(s.imapTLSType, "nil renders as mbsync TLSType IMAPS")
        XCTAssertEqual(s.smtpHost, "smtp.mail.me.com")
        XCTAssertEqual(s.smtpPort, 587)
        XCTAssertEqual(s.smtpTLSMode, .starttls,
                       "Apple's only submission endpoint is 587 STARTTLS — no 465")
        XCTAssertEqual(IMAPClient.security(for: s), .implicitTLS)
    }

    func test_builtins_areICloudYahooAOL() {
        // Gmail left the built-ins when Vireo stopped shipping a Google OAuth
        // client — it is a stored, user-managed server now (GmailServerTests).
        XCTAssertEqual(MailServer.builtins.map(\.name), ["iCloud", "Yahoo", "AOL"])
        XCTAssertEqual(MailServer.builtin(named: "iCloud")?.imapHost, "imap.mail.me.com")
        XCTAssertNil(MailServer.builtin(named: "Gmail"))
        XCTAssertNil(MailServer.builtin(named: "Fastmail"))
        XCTAssertTrue(MailServer.isBuiltinName("iCloud"))
        XCTAssertFalse(MailServer.isBuiltinName("icloud"),
                       "the reserved names are exact — accounts cite them verbatim")
    }

    // MARK: - Implicit mechanics (the Gmail contract, mirrored)

    func test_storedBuiltinServers_droppedOnLoad_andConfigRewritten() throws {
        // A stored "Gmail" is deliberately NOT in this fixture — it survives
        // now (GmailServerTests). Only the app-password built-ins are dropped.
        try writeConfig("""
        {"servers": [
            {"name":"iCloud","imapHost":"imap.mail.me.com","imapPort":993,
             "smtpHost":"smtp.mail.me.com","smtpPort":587,"smtpTLSType":"STARTTLS"},
            {"name":"Yahoo","imapHost":"imap.mail.yahoo.com","imapPort":993,
             "smtpHost":"smtp.mail.yahoo.com","smtpPort":465},
            {"name":"MiaB","imapHost":"box.example.com","imapPort":993,
             "smtpHost":"box.example.com","smtpPort":465}
         ], "accounts": []}
        """)
        let state = AppState()
        XCTAssertEqual(state.servers.map(\.name), ["MiaB"],
                       "built-ins never reach the user-managed list (Servers pane + IMAP picker)")
        // The load rewrites config.json without the stray stored built-ins.
        XCTAssertEqual(ConfigFile.load().servers.map(\.name), ["MiaB"])
    }

    func test_icloudAccount_resolvesPreset_withoutPersistingIt() throws {
        try writeConfig("""
        {"servers": [], "accounts": [
            {"displayName":"Me","address":"me@icloud.com","username":"me@icloud.com",
             "server":"iCloud","maildir":"me_icloud_com","keychainService":"Vireo"}]}
        """)
        let state = AppState()
        XCTAssertEqual(state.mailServer(for: state.accounts[0])?.smtpHost, "smtp.mail.me.com")
        XCTAssertEqual(state.mailServer(for: state.accounts[0])?.smtpTLSMode, .starttls)
        XCTAssertEqual(state.resolvedServers.map(\.name), ["iCloud"],
                       "the sync + credential-file paths see the folded-in preset")
        state.saveConfig()
        XCTAssertTrue(ConfigFile.load().servers.isEmpty, "the preset is never persisted")
    }

    /// Gmail now reaches `resolvedServers` by being materialized into the
    /// stored list (the migration), iCloud by being folded in as a preset —
    /// different mechanics, same requirement: the sync path must see both.
    func test_gmailAndICloudAccounts_bothResolve() throws {
        try writeConfig("""
        {"servers": [], "accounts": [
            {"displayName":"G","address":"me@gmail.com","username":"me@gmail.com",
             "server":"Gmail","maildir":"g","keychainService":"Vireo"},
            {"displayName":"I","address":"me@icloud.com","username":"me@icloud.com",
             "server":"iCloud","maildir":"i","keychainService":"Vireo"}]}
        """)
        let state = AppState()
        XCTAssertEqual(state.resolvedServers.map(\.name).sorted(), ["Gmail", "iCloud"])
    }

    func test_userServerNamedICloud_isNotDoubleFolded_andPresetWinsLookup() throws {
        // Only the JSON editor can momentarily hold a user server named after a
        // built-in (the load filter clears it next launch). resolvedServers must
        // not stack the preset on top — and by-name lookup prefers the built-in,
        // exactly the Gmail collision behavior.
        let state = AppState()
        state.workflowRunInFlight = true   // keep engine passes at the guard
        try state.applyJSON("""
        {"servers": [
            {"name":"iCloud","imapHost":"other.example.com","imapPort":993,
             "smtpHost":"other.example.com","smtpPort":465}],
         "accounts": [
            {"displayName":"Me","address":"me@icloud.com","username":"me@icloud.com",
             "server":"iCloud","maildir":"m","keychainService":"Vireo"}]}
        """)
        XCTAssertEqual(state.resolvedServers.filter { $0.name == "iCloud" }.count, 1)
        XCTAssertEqual(state.mailServer(for: state.accounts[0])?.imapHost, "imap.mail.me.com",
                       "the built-in wins the by-name lookup, same as Gmail")
    }
}
