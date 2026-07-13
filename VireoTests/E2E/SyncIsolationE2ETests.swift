import XCTest
@testable import Vireo

/// The per-channel isolation proof (0.0.39 sync-failure hardening): with two
/// accounts against the fixture — one healthy, one with a bad password — the
/// healthy account's mail still arrives, and the status names exactly which
/// account failed and why, instead of the whole sync reading as down.
final class SyncIsolationE2ETests: XCTestCase {

    private var harness: E2EHarness!

    override func setUpWithError() throws {
        try XCTSkipUnless(IMAPFixture.isEnabled, IMAPFixture.skipMessage)
    }

    @MainActor
    override func tearDown() async throws {
        await harness?.shutdown()
        harness = nil
    }

    @MainActor
    func test_oneBrokenAccount_doesNotBlockTheOthers() async throws {
        // The second account: same fixture server, wrong password.
        let broken = Account(displayName: "Broken", address: "broken@vireo.test",
                             username: "no-such-user", server: "Fixture",
                             maildir: "broken", keychainService: "VireoTests",
                             authMethod: .password)
        harness = try E2EHarness(chatHandler: { _ in FakeOllama.verdict(spam: false) },
                                 configure: { cfg in cfg.accounts.append(broken) })
        // Its credential file exists (so the Keychain is never consulted) but
        // holds a rejected password.
        let tokenURL = MbsyncConfig.tokenURL(for: broken)
        try "wrong-password".write(to: tokenURL, atomically: true, encoding: .utf8)

        let mid = "\(IMAPFixture.uniqueID("e2e-isolate"))@vireo.test"
        try harness.seed(messageID: mid, subject: "Through the healthy channel")
        await harness.syncAndWait()

        // The healthy account synced its mail…
        try await harness.poll("healthy channel's mail arriving") {
            await self.harness.count("id:\(mid)") == 1
        }
        // …and the status names the broken account with a translated message,
        // noting the others are fine.
        guard case let .failed(message) = harness.state.syncEngine.status else {
            return XCTFail("a failed channel must surface in the status, got \(harness.state.syncEngine.status)")
        }
        XCTAssertTrue(message.contains("broken@vireo.test"), "the status names the account: \(message)")
        XCTAssertTrue(message.contains("rejected the sign-in"), "…with the translated cause: \(message)")
        XCTAssertTrue(message.contains("other accounts are up to date"), message)
        // The pass still counts as a (partial) sync.
        XCTAssertNotNil(harness.state.syncEngine.lastSyncDate)
    }
}
