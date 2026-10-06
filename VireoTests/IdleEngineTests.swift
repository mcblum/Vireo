import XCTest
@testable import Vireo

/// Pure units for the IDLE engine: the backoff ladder, the capability and
/// untagged-response parsers, the pref default, the connection fingerprint,
/// the push-burst coalescing, and the test-host inertness guard. The wire
/// protocol itself is pinned in IdleProtocolTests.
@MainActor
final class IdleEngineTests: XCTestCase {

    private static func engine(window: ManualWindow? = nil,
                               requestScoped: @escaping @MainActor (Account) -> Void = { _ in },
                               requestFull: @escaping @MainActor () -> Void = {}) -> IdleEngine {
        let window = window ?? ManualWindow()
        return IdleEngine(hooks: .init(
            configuration: { ([], []) },
            auth: { _, _ in .login(password: "unused") },
            requestScopedSync: requestScoped,
            requestFullSync: requestFull),
            coalesceWait: { _ in await window.wait() })
    }

    /// A coalesce window the test closes by hand: rings before `close()` are
    /// in the window, the flush happens after it — no wall-clock sleeps, so
    /// a loaded runner can't split or stretch a burst (#8: the promotion test
    /// failed once under full-suite load on a fixed 0.4 s sleep).
    /// A `close()` that lands before the engine's window task reaches
    /// `wait()` is latched, so the ordering of the two never matters.
    @MainActor
    final class ManualWindow {
        private var waiter: CheckedContinuation<Void, Never>?
        private var latchedCloses = 0

        func wait() async {
            if latchedCloses > 0 { latchedCloses -= 1; return }
            await withCheckedContinuation { waiter = $0 }
        }

        func close() {
            guard let waiter else { latchedCloses += 1; return }
            self.waiter = nil
            waiter.resume()
        }
    }

    private static func account(_ address: String) -> Account {
        Account(displayName: address, address: address, username: address,
                server: "S", maildir: "m-\(address)", keychainService: "k")
    }

    // MARK: - Backoff

    func test_backoffDelay_climbsExponentiallyAndCaps() {
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 1), 5)
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 2), 10)
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 3), 20)
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 4), 40)
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 5), 80)
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 6), 160)
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 7), 300, "capped at five minutes")
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 40), 300, "stays capped forever")
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: 0), 5, "degenerate input floors at the first step")
        XCTAssertEqual(IdleEngine.backoffDelay(attempt: -3), 5)
    }

    // MARK: - Parsers

    func test_capabilityParsing_exactTokenOnCapabilityLinesOnly() {
        XCTAssertTrue(IMAPIdleSession.advertisesIDLE(["* CAPABILITY IMAP4rev1 IDLE NAMESPACE"]))
        XCTAssertTrue(IMAPIdleSession.advertisesIDLE(["* capability imap4rev1 idle"]), "case-insensitive")
        XCTAssertTrue(IMAPIdleSession.advertisesIDLE(["* OK ready", "* CAPABILITY IDLE"]),
                      "found among other untagged lines")
        XCTAssertFalse(IMAPIdleSession.advertisesIDLE(["* CAPABILITY IMAP4rev1 IDLETEST UNIDLE"]),
                       "substring matches don't count")
        XCTAssertFalse(IMAPIdleSession.advertisesIDLE(["* OK IDLE mentioned in passing"]),
                       "only CAPABILITY lines are consulted")
        XCTAssertFalse(IMAPIdleSession.advertisesIDLE([]))
    }

    func test_untaggedMailboxChangeParsing() {
        XCTAssertTrue(IMAPIdleSession.isUntaggedMailboxChange("* 23 EXISTS"))
        XCTAssertTrue(IMAPIdleSession.isUntaggedMailboxChange("* 4 EXPUNGE"))
        XCTAssertTrue(IMAPIdleSession.isUntaggedMailboxChange("* 12 FETCH (FLAGS (\\Seen))"))
        XCTAssertTrue(IMAPIdleSession.isUntaggedMailboxChange("* 1 exists"), "case-insensitive")
        XCTAssertFalse(IMAPIdleSession.isUntaggedMailboxChange("* OK still here"))
        XCTAssertFalse(IMAPIdleSession.isUntaggedMailboxChange("+ idling"))
        XCTAssertFalse(IMAPIdleSession.isUntaggedMailboxChange("* CAPABILITY IDLE"))
        XCTAssertFalse(IMAPIdleSession.isUntaggedMailboxChange("i4 OK IDLE terminated"))
        XCTAssertFalse(IMAPIdleSession.isUntaggedMailboxChange("* SEARCH 2 3"), "no leading count")
        XCTAssertFalse(IMAPIdleSession.isUntaggedMailboxChange("* BYE going down"))
        XCTAssertFalse(IMAPIdleSession.isUntaggedMailboxChange(""))
    }

    // MARK: - Preference

    func test_instantNewMail_defaultsOn_storedFalseIsTheOptOut() {
        let suite = "idle-engine-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(IdleEngine.isEnabled(from: defaults), "IDLE is on by default")
        defaults.set(false, forKey: IdleEngine.enabledKey)
        XCTAssertFalse(IdleEngine.isEnabled(from: defaults))
        defaults.set(true, forKey: IdleEngine.enabledKey)
        XCTAssertTrue(IdleEngine.isEnabled(from: defaults))
    }

    // MARK: - Fingerprint

    func test_fingerprint_changesOnlyWithConnectionRelevantSettings() {
        var account = Account(displayName: "Personal", address: "a@b.c", username: "a@b.c",
                              server: "S", maildir: "m", keychainService: "k")
        let server = MailServer(name: "S", imapHost: "imap.example.com", imapPort: 993,
                                smtpHost: "smtp.example.com", smtpPort: 465)
        let base = IdleEngine.fingerprint(account: account, server: server)

        // Cosmetic changes leave the live session alone.
        account.displayName = "Work"
        account.icon = "star"
        XCTAssertEqual(IdleEngine.fingerprint(account: account, server: server), base)

        // Connection-relevant changes force a reconnect.
        var starttls = server
        starttls.imapTLSType = "STARTTLS"
        XCTAssertNotEqual(IdleEngine.fingerprint(account: account, server: starttls), base)
        var moved = server
        moved.imapHost = "imap.other.com"
        XCTAssertNotEqual(IdleEngine.fingerprint(account: account, server: moved), base)
        var renamedUser = account
        renamedUser.username = "other@b.c"
        XCTAssertNotEqual(IdleEngine.fingerprint(account: renamedUser, server: server), base)
        var oauth = account
        oauth.authMethod = .oauth
        XCTAssertNotEqual(IdleEngine.fingerprint(account: oauth, server: server), base)
    }

    /// 0.0.79: supplying or changing the Google OAuth client MUST restart the
    /// live session. `sessionLoop` captures its server by value and re-auths on
    /// every reconnect, so before this the client was invisible to the
    /// fingerprint and pasting one into Settings ▸ Servers ▸ Gmail changed
    /// nothing until the app was relaunched — the running loop kept retrying a
    /// launch-time copy with no credentials.
    func test_fingerprint_changesWhenTheOAuthClientIsSuppliedOrChanged() {
        let account = Account(displayName: "G", address: "a@gmail.com", username: "a@gmail.com",
                              server: "Gmail", maildir: "g", keychainService: "k")
        let bare = MailServer(name: "Gmail", imapHost: "imap.gmail.com", imapPort: 993,
                              smtpHost: "smtp.gmail.com", smtpPort: 465)
        let base = IdleEngine.fingerprint(account: account, server: bare)

        var supplied = bare
        supplied.oauthClientID = "x.apps.googleusercontent.com"
        supplied.oauthClientSecret = "s3cret"
        XCTAssertNotEqual(IdleEngine.fingerprint(account: account, server: supplied), base,
                          "pasting a client must tear the stale session down")

        var rotatedID = supplied
        rotatedID.oauthClientID = "y.apps.googleusercontent.com"
        XCTAssertNotEqual(IdleEngine.fingerprint(account: account, server: rotatedID),
                          IdleEngine.fingerprint(account: account, server: supplied))

        var rotatedSecret = supplied
        rotatedSecret.oauthClientSecret = "different"
        XCTAssertNotEqual(IdleEngine.fingerprint(account: account, server: rotatedSecret),
                          IdleEngine.fingerprint(account: account, server: supplied))
    }

    func test_fingerprint_neverCarriesTheSecretVerbatim() {
        let account = Account(displayName: "G", address: "a@gmail.com", username: "a@gmail.com",
                              server: "Gmail", maildir: "g", keychainService: "k")
        var server = MailServer(name: "Gmail", imapHost: "imap.gmail.com", imapPort: 993,
                                smtpHost: "smtp.gmail.com", smtpPort: 465)
        server.oauthClientID = "x.apps.googleusercontent.com"
        server.oauthClientSecret = "fixture-not-a-real-secret"
        XCTAssertFalse(IdleEngine.fingerprint(account: account, server: server)
                        .contains("fixture-not-a-real-secret"),
                       "a fingerprint is an equality key, not a place to carry a credential")
    }

    // MARK: - Coalescing → scoped requests

    func test_pushBurst_coalescesIntoScopedRequests_perRingingAccount() async throws {
        var scoped: [String] = []
        var full = 0
        // Every hook call fulfills the current expectation, so an extra call
        // over-fulfills and fails instead of slipping by.
        var flushed: XCTestExpectation?
        let window = ManualWindow()
        let engine = Self.engine(window: window,
                                 requestScoped: { scoped.append($0.id); flushed?.fulfill() },
                                 requestFull: { full += 1; flushed?.fulfill() })

        // One account ringing repeatedly inside the window = ONE scoped pass.
        flushed = expectation(description: "first window flushed")
        engine.noteMailboxChanged(Self.account("a@b.c"))
        engine.noteMailboxChanged(Self.account("a@b.c"))
        window.close()
        await fulfillment(of: [flushed!], timeout: 30)
        XCTAssertEqual(scoped, ["a@b.c"], "a same-account burst = one scoped INBOX sync")
        XCTAssertEqual(full, 0)

        // Two accounts (below the promotion threshold) = two scoped passes,
        // deterministic order; still no full sync.
        let second = expectation(description: "second window flushed")
        second.expectedFulfillmentCount = 2
        flushed = second
        engine.noteMailboxChanged(Self.account("d@e.f"))
        engine.noteMailboxChanged(Self.account("a@b.c"))
        window.close()
        await fulfillment(of: [second], timeout: 30)
        XCTAssertEqual(scoped, ["a@b.c", "a@b.c", "d@e.f"])
        XCTAssertEqual(full, 0)
    }

    func test_multiAccountBurst_promotesToOneFullSync() async throws {
        var scoped = 0
        var full = 0
        let flushed = expectation(description: "window flushed")
        let window = ManualWindow()
        let engine = Self.engine(window: window,
                                 requestScoped: { _ in scoped += 1; flushed.fulfill() },
                                 requestFull: { full += 1; flushed.fulfill() })
        engine.noteMailboxChanged(Self.account("a@x.y"))
        engine.noteMailboxChanged(Self.account("b@x.y"))
        engine.noteMailboxChanged(Self.account("c@x.y"))
        window.close()
        await fulfillment(of: [flushed], timeout: 30)
        XCTAssertEqual(full, 1, "3+ distinct accounts in one window = ONE promoted full sync")
        XCTAssertEqual(scoped, 0, "no scoped passes when promoted")
    }

    func test_promotionThreshold() {
        XCTAssertFalse(IdleEngine.promoteToFullSync(ringingAccounts: 1))
        XCTAssertFalse(IdleEngine.promoteToFullSync(ringingAccounts: 2))
        XCTAssertTrue(IdleEngine.promoteToFullSync(ringingAccounts: 3))
        XCTAssertTrue(IdleEngine.promoteToFullSync(ringingAccounts: 12))
    }

    // MARK: - Test-host inertness

    func test_start_isInertUnderXCTest() {
        // Same guard pattern as AppState.startAutoSync: the hosted app must
        // never open live IMAP connections underneath a test run. This test
        // RELIES on running under XCTest (XCTestConfigurationFilePath set).
        let engine = Self.engine()
        engine.start()
        XCTAssertFalse(engine.isRunning, "the engine must stay inert under the test host")
    }
}
