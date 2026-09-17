import XCTest
@testable import Vireo

/// Gmail as a **user-managed** server (0.0.78). Vireo ships no Google OAuth
/// client, so Gmail can no longer be an implicit built-in: the OAuth client ID
/// and secret a user registers themselves have to live somewhere persistent and
/// editable. Gmail therefore follows the Proton Bridge pattern — a prefill that
/// becomes a normal stored server — while iCloud/Yahoo/AOL stay implicit
/// built-ins (app-password-only, nothing to configure).
///
/// Isolation (TESTING.md): every AppState here runs against a temp
/// `supportDirectoryOverride` — a bare AppState would read and rewrite the
/// maintainer's real config.
@MainActor
final class GmailServerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("gmail-server-tests-\(UUID().uuidString)")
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

    // MARK: - No longer a built-in

    func test_gmail_isNotABuiltin_soItStaysUserEditable() {
        XCTAssertNil(MailServer.builtin(named: MailServer.gmailName))
        XCTAssertFalse(MailServer.isBuiltinName(MailServer.gmailName),
                       "the stored Gmail server carries the user's own OAuth client — it must persist")
        XCTAssertEqual(MailServer.builtins.map(\.name), ["iCloud", "Yahoo", "AOL"],
                       "app-password-only providers stay implicit; Gmail does not")
    }

    func test_gmailPrefill_keepsTheStandardEndpoints() {
        let s = MailServer.gmail
        XCTAssertEqual(s.name, "Gmail")
        XCTAssertEqual(s.imapHost, "imap.gmail.com")
        XCTAssertEqual(s.imapPort, 993)
        XCTAssertEqual(s.smtpHost, "smtp.gmail.com")
        XCTAssertEqual(s.smtpPort, 465)
        XCTAssertNil(s.oauthClientID, "the prefill carries no credentials — the user supplies them")
        XCTAssertNil(s.oauthClientSecret)
    }

    // MARK: - Persistence (the behaviour that used to be a silent delete)

    func test_storedGmailServer_survivesLoad_withItsOAuthCredentials() throws {
        try writeConfig("""
        {"servers": [
            {"name":"Gmail","imapHost":"imap.gmail.com","imapPort":993,
             "smtpHost":"smtp.gmail.com","smtpPort":465,
             "oauthClientID":"abc.apps.googleusercontent.com","oauthClientSecret":"shh"}
         ], "accounts": []}
        """)
        let state = AppState()
        XCTAssertEqual(state.servers.map(\.name), ["Gmail"],
                       "a stored Gmail server must reach the user-managed list, not be dropped")
        XCTAssertEqual(state.servers[0].oauthClientID, "abc.apps.googleusercontent.com")
        XCTAssertEqual(state.servers[0].oauthClientSecret, "shh")
        state.saveConfig()
        XCTAssertEqual(ConfigFile.load().servers.map(\.name), ["Gmail"],
                       "and it must still be there after a save round-trip")
    }

    // MARK: - Migration for accounts written before this change

    func test_legacyGmailAccount_materializesAnEditableGmailServer() throws {
        // Written when Gmail was an implicit built-in: the account cites it,
        // nothing is stored. Sync must keep working AND the server must now be
        // editable so the user can add their OAuth client.
        try writeConfig("""
        {"servers": [], "accounts": [
            {"displayName":"G","address":"me@gmail.com","username":"me@gmail.com",
             "server":"Gmail","maildir":"g","keychainService":"Vireo"}]}
        """)
        let state = AppState()
        XCTAssertEqual(state.servers.map(\.name), ["Gmail"],
                       "the preset is materialized so it shows up in Settings ▸ Servers")
        XCTAssertEqual(state.mailServer(for: state.accounts[0])?.imapHost, "imap.gmail.com",
                       "sync keeps resolving — a legacy account must not break")
    }

    func test_migration_doesNotFireWithoutAGmailAccount() throws {
        try writeConfig("""
        {"servers": [], "accounts": [
            {"displayName":"I","address":"me@icloud.com","username":"me@icloud.com",
             "server":"iCloud","maildir":"i","keychainService":"Vireo"}]}
        """)
        let state = AppState()
        XCTAssertTrue(state.servers.isEmpty, "no Gmail account, no materialized Gmail server")
    }

    func test_migration_doesNotDuplicateAnAlreadyStoredGmail() throws {
        try writeConfig("""
        {"servers": [
            {"name":"Gmail","imapHost":"imap.gmail.com","imapPort":993,
             "smtpHost":"smtp.gmail.com","smtpPort":465,"oauthClientID":"keep-me"}
         ], "accounts": [
            {"displayName":"G","address":"me@gmail.com","username":"me@gmail.com",
             "server":"Gmail","maildir":"g","keychainService":"Vireo"}]}
        """)
        let state = AppState()
        XCTAssertEqual(state.servers.count, 1, "exactly one Gmail server, ever")
        XCTAssertEqual(state.servers[0].oauthClientID, "keep-me",
                       "the user's credentials must not be clobbered by the prefill")
    }

    // MARK: - Credential resolution

    func test_storedGmailCredentials_beatTheEmbeddedClient() throws {
        try writeConfig("""
        {"servers": [
            {"name":"Gmail","imapHost":"imap.gmail.com","imapPort":993,
             "smtpHost":"smtp.gmail.com","smtpPort":465,
             "oauthClientID":"mine.apps.googleusercontent.com","oauthClientSecret":"mine-secret"}
         ], "accounts": []}
        """)
        let state = AppState()
        let creds = state.oauthClient(for: state.servers[0])
        XCTAssertEqual(creds?.id, "mine.apps.googleusercontent.com")
        XCTAssertEqual(creds?.secret, "mine-secret")
    }

    func test_gmailServerWithoutCredentials_reportsItNeedsThem() {
        XCTAssertFalse(MailServer.gmail.hasOAuthClient,
                       "the bare prefill cannot sign in — the form must say so")
        var configured = MailServer.gmail
        configured.oauthClientID = "x.apps.googleusercontent.com"
        configured.oauthClientSecret = "y"
        XCTAssertTrue(configured.hasOAuthClient)
        configured.oauthClientSecret = ""
        XCTAssertFalse(configured.hasOAuthClient, "an empty half is not a client")
    }
}
