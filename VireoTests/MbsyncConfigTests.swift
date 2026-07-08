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
}
