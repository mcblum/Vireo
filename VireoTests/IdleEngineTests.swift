import XCTest
@testable import Vireo

/// Pure units for the IDLE engine: the backoff ladder, the capability and
/// untagged-response parsers, the pref default, the connection fingerprint,
/// the push-burst coalescing, and the test-host inertness guard. The wire
/// protocol itself is pinned in IdleProtocolTests.
@MainActor
final class IdleEngineTests: XCTestCase {

    private static func engine(debounce: TimeInterval = 3,
                               requestSync: @escaping @MainActor () -> Void = {}) -> IdleEngine {
        IdleEngine(hooks: .init(
            configuration: { ([], []) },
            auth: { _, _ in .login(password: "unused") },
            requestSync: requestSync),
            debounce: debounce)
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

    // MARK: - Coalescing

    func test_pushBurst_coalescesIntoOneSyncRequest() async throws {
        var syncs = 0
        let engine = Self.engine(debounce: 0.05, requestSync: { syncs += 1 })

        // A burst — several pushes across accounts inside the window…
        engine.noteMailboxChanged("a@b.c")
        engine.noteMailboxChanged("a@b.c")
        engine.noteMailboxChanged("d@e.f")
        try await Task.sleep(for: .seconds(0.4))
        XCTAssertEqual(syncs, 1, "a burst = ONE sync request")

        // …and a later, separate push gets its own request.
        engine.noteMailboxChanged("a@b.c")
        try await Task.sleep(for: .seconds(0.4))
        XCTAssertEqual(syncs, 2)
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
