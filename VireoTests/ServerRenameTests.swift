import XCTest
@testable import Vireo

/// Renaming a server must re-point every account that referenced the old name —
/// the name IS the server's identity in config.json (kept human-readable by
/// design), so a rename without the cascade orphans accounts silently.
final class ServerRenameTests: XCTestCase {

    private func account(_ address: String, server: String) -> Account {
        Account(displayName: address, address: address, username: address,
                server: server, maildir: address, keychainService: "Vireo",
                authMethod: .password)
    }

    func test_rename_repointsOnlyAccountsOnThatServer() {
        let accounts = [account("a@x.com", server: "Mail in a Box"),
                        account("b@y.com", server: "Gmail"),
                        account("c@x.com", server: "Mail in a Box")]
        let out = AppState.cascadeServerRename(accounts: accounts,
                                               from: "Mail in a Box", to: "MiaB")
        XCTAssertEqual(out.map(\.server), ["MiaB", "Gmail", "MiaB"])
        // Nothing else about the accounts may change.
        XCTAssertEqual(out.map(\.address), accounts.map(\.address))
        XCTAssertEqual(out.map(\.maildir), accounts.map(\.maildir))
    }

    func test_rename_noMatches_isIdentity() {
        let accounts = [account("a@x.com", server: "Gmail")]
        let out = AppState.cascadeServerRename(accounts: accounts,
                                               from: "Mail in a Box", to: "MiaB")
        XCTAssertEqual(out.map(\.server), ["Gmail"])
    }
}
