import Foundation
import XCTest
@testable import Vireo

/// Layer-2 E2E harness: a REAL `AppState` running headless against the Dovecot
/// fixture (Layer 1) and a `FakeOllama` stub — the production pipeline end to
/// end (mbsync → notmuch → assistant/workflows) with no UI and no real model.
///
/// Hermetic the same way `SyncLoopIntegrationTests` is: every app-managed path
/// (config.json, mbsyncrc, notmuch config + DB, token files, maildir,
/// llm-verdicts.json, workflow receipts) is pointed at a per-test temp root via
/// `BundledTools.supportDirectoryOverride` + `MbsyncConfig.maildirRootOverride`
/// BEFORE the `AppState` is constructed, so its init loads the fixture profile.
/// Those are process-global statics — safe because the scheme runs tests
/// serially and the host app's own sync/timers are off under XCTest
/// (`AppState.startAutoSync`).
///
/// Determinism: `syncAndWait()` awaits the full production sync (including the
/// final index pass), but the assistant catch-up and workflow evaluation run
/// DETACHED from it by design (mail must never wait on the model). Tests
/// therefore assert outcomes via `poll` — wait for the observable state, never
/// sleep-guess (the UI-smoke convention).
@MainActor
final class E2EHarness {

    let tempRoot: URL
    let ollama: FakeOllama
    let server: MailServer
    let account: Account
    let state: AppState
    let notmuch = NotmuchClient()

    struct PollTimeout: Error, CustomStringConvertible {
        let what: String
        var description: String { "timed out waiting for \(what)" }
    }

    /// Build the hermetic profile and construct the AppState.
    /// - Parameters:
    ///   - chatHandler: decides the fake model's verdict per request, by CONTENT
    ///     (the app classifies concurrently — order is not deterministic).
    ///   - configure: mutate the config before it's written (corrections,
    ///     workflows, assistant mode, …).
    init(chatHandler: @escaping FakeOllama.ChatHandler,
         configure: (inout MailConfig) -> Void = { _ in }) throws {
        // The fixture container is SHARED across runs — purge earlier runs'
        // seeded mail or a fresh profile syncs and reviews all of it (three
        // "Review me once" classifications for one seeded message, seen live).
        for mailbox in ["INBOX", "Spam"] {
            _ = try? IMAPFixture.imapctl(["purge", mailbox, "e2e-"])
        }

        ollama = FakeOllama(handler: chatHandler)
        try ollama.start()

        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-e2e-\(UUID().uuidString.lowercased().prefix(8))", isDirectory: true)
        server = MailServer(name: "Fixture",
                            imapHost: IMAPFixture.host, imapPort: Int(IMAPFixture.port),
                            smtpHost: IMAPFixture.host, smtpPort: 1587,
                            imapTLSType: "None")
        account = Account(displayName: "Fixture", address: "vireo@vireo.test",
                          username: IMAPFixture.username, server: server.name,
                          maildir: "fixture", keychainService: "VireoTests",
                          authMethod: .password)

        let support = tempRoot.appendingPathComponent("support", isDirectory: true)
        let mail = tempRoot.appendingPathComponent("Mail", isDirectory: true)
        try FileManager.default.createDirectory(at: mail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = support
        MbsyncConfig.maildirRootOverride = mail.path

        // The credential file mbsync's PassCmd reads — pre-written so the sync
        // never touches the Keychain (prepareCredentialFiles only creates missing ones).
        let tokenURL = MbsyncConfig.tokenURL(for: account)
        try FileManager.default.createDirectory(at: tokenURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try IMAPFixture.password.write(to: tokenURL, atomically: true, encoding: .utf8)

        // The profile the AppState will load: fixture account + assistant aimed
        // at the fake model. Confirm-first by default — verdicts tag, never move.
        var llm = LLMConfig()
        llm.enabled = true
        llm.baseURL = ollama.baseURL
        llm.model = ollama.modelName
        llm.spamDetection = true
        llm.mode = .confirmFirst
        var cfg = MailConfig(servers: [server], accounts: [account], llm: llm)
        configure(&cfg)
        ConfigFile.save(cfg)

        state = AppState()
    }

    /// Tear down: MUST be awaited from the test's tearDown. (Not deinit —
    /// the process-global overrides need deterministic reset order.)
    ///
    /// QUIESCE FIRST: ops the test triggered (spam routing, undo's rescue)
    /// ride the op queue, which schedules its own `syncMail()` — a sync that
    /// would otherwise fire AFTER this harness releases the global overrides
    /// and run mbsync against the NEXT test's profile (this corrupted the
    /// sync-loop integration tests: 0 seeded messages + a crash). `syncMail`
    /// chains serially, so awaiting one more sync drains anything queued.
    func shutdown() async {
        await state.mailOps.quiesce()      // ops + the drain's own sync, fully done
        await state.syncMail().value       // anything else chained
        ollama.stop()
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - Drive

    /// Seed a message on the server the way mail actually arrives. Dated NOW by
    /// default — the assistant only scans the last 30 days.
    func seed(messageID: String, subject: String,
              body: String = "e2e test message body",
              mailbox: String = "INBOX", from: String? = nil,
              flags: String? = nil) throws {
        var args = ["append", mailbox, messageID, subject, "--body", body, "--date", "now"]
        if let from { args += ["--from", from] }
        if let flags { args += ["--flags", flags] }
        try IMAPFixture.imapctl(args)
    }

    /// One full production sync pass, awaited (mbsync → final `notmuch new` →
    /// retag). Assistant/workflow evaluation detaches from it — poll for those.
    func syncAndWait() async {
        await state.syncMail().value
    }

    /// Wait for an observable condition (verdict tags, receipts, moved files…).
    func poll(_ what: String, timeout: TimeInterval = 30,
              until condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard await condition() else { throw PollTimeout(what: what) }
    }

    // MARK: - Assert helpers

    func count(_ selector: String) async -> Int {
        (try? await notmuch.files(matching: selector).count) ?? 0
    }

    func files(_ selector: String) async -> [String] {
        (try? await notmuch.files(matching: selector)) ?? []
    }
}

