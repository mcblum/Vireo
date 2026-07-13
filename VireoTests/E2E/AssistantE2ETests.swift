import XCTest
@testable import Vireo

/// Layer-2 E2E: the assistant's arrival pipeline, headless, against the REAL
/// production stack — Dovecot fixture → mbsync → notmuch → `AppState.syncMail`
/// → detached assistant catch-up → `FakeOllama` verdicts → `llm-*` tags.
///
/// These are the tests the spam-learning work (0.0.39 headline a) is verified
/// through: the FakeOllama records every prompt, so "which corrections were
/// injected for this sender" is directly assertable.
final class AssistantE2ETests: XCTestCase {

    private var harness: E2EHarness!

    /// Marker the chat handler keys verdicts off — CONTENT-based, because the
    /// assistant classifies concurrently and call order isn't deterministic.
    private static let spamMarker = "E2E-SPAM-BAIT"

    override func setUpWithError() throws {
        try XCTSkipUnless(IMAPFixture.isEnabled, IMAPFixture.skipMessage)
    }

    @MainActor
    override func tearDown() {
        harness?.shutdown()
        harness = nil
        super.tearDown()
    }

    @MainActor
    private func makeHarness(configure: (inout MailConfig) -> Void = { _ in }) throws {
        harness = try E2EHarness(chatHandler: { req in
            FakeOllama.verdict(spam: req.user.contains(Self.spamMarker),
                               reason: "e2e canned verdict")
        }, configure: configure)
    }

    // MARK: - The core arrival flow

    /// Mail arrives → sync → the detached assistant pass reviews it with the
    /// model → verdict tags land. Confirm-first: the spam verdict TAGS but
    /// never MOVES (the file stays in INBOX).
    @MainActor
    func test_arrival_verdictTagsLand_confirmFirstNeverMoves() async throws {
        try makeHarness()
        let spamID = "\(IMAPFixture.uniqueID("e2e-spam"))@vireo.test"
        let hamID = "\(IMAPFixture.uniqueID("e2e-ham"))@vireo.test"
        try harness.seed(messageID: spamID, subject: "You won! \(Self.spamMarker)",
                         from: "Grand Prizes <winner@prizes.example>")
        try harness.seed(messageID: hamID, subject: "Lunch tomorrow?",
                         from: "A Friend <friend@vireo.test>")

        await harness.syncAndWait()

        try await harness.poll("llm verdict tags on both messages") {
            let spamTagged = await self.harness.count("id:\(spamID) and tag:llm-spam") == 1
            let hamTagged = await self.harness.count("id:\(hamID) and tag:llm-ham") == 1
            return spamTagged && hamTagged
        }

        // Reviewed watermark set on both — the next pass won't re-scan them.
        let reviewed = await harness.count("(id:\(spamID) or id:\(hamID)) and tag:llm-reviewed")
        XCTAssertEqual(reviewed, 2)

        // Confirm-first: flagged, not filed. The spam message's file must still
        // be in the INBOX maildir, not Spam.
        let spamFiles = await harness.files("id:\(spamID)")
        XCTAssertEqual(spamFiles.count, 1)
        XCTAssertTrue(spamFiles[0].contains("/fixture/INBOX/"),
                      "confirm-first must never move mail — verdict is a flag, not an action")

        // The model was consulted for both messages (subjects rode in the prompts).
        let userPrompts = harness.ollama.requests.map(\.user)
        XCTAssertTrue(userPrompts.contains { $0.contains(Self.spamMarker) })
        XCTAssertTrue(userPrompts.contains { $0.contains("Lunch tomorrow?") })
    }

    /// A quiet second sync (no new mail) must not re-consult the model —
    /// the `llm-reviewed` watermark holds through the full pipeline.
    @MainActor
    func test_quietSync_doesNotReclassify() async throws {
        try makeHarness()
        // The unique id doubles as the subject so call-counting can't pick up
        // mail from any other test or run (the fixture server is shared).
        let token = IMAPFixture.uniqueID("e2e-once")
        let mid = "\(token)@vireo.test"
        try harness.seed(messageID: mid, subject: "Review me once \(token)")

        await harness.syncAndWait()
        try await harness.poll("first verdict") {
            await self.harness.count("id:\(mid) and tag:llm-reviewed") == 1
        }
        let firstCalls = harness.ollama.requests.filter { $0.user.contains(token) }.count
        XCTAssertEqual(firstCalls, 1, "one message = one review")

        await harness.syncAndWait()
        // Give a would-be re-scan a moment to (wrongly) fire, then re-count.
        try? await Task.sleep(for: .seconds(2))
        let callsAfterSecond = harness.ollama.requests.filter { $0.user.contains(token) }.count
        XCTAssertEqual(callsAfterSecond, 1, "a quiet sync must not re-classify reviewed mail")
    }

    // MARK: - Full auto: the verdict acts for real, server-side

    /// Full-auto mode files a spam verdict end to end: local `spam` tag, a real
    /// server-side IMAP MOVE into the (auto-created) Spam folder, and the local
    /// maildir file relocating on a following sync. This is the path the
    /// `IMAPClient(server:)` TLS fix unblocked — before it, every server-side
    /// op silently failed against the plaintext fixture.
    @MainActor
    func test_fullAuto_spamIsFiledToSpam_serverSide() async throws {
        try makeHarness { cfg in cfg.llm?.mode = .fullAuto }
        let mid = "\(IMAPFixture.uniqueID("e2e-auto"))@vireo.test"
        try harness.seed(messageID: mid, subject: "Free money! \(Self.spamMarker)",
                         from: "Totally Legit <winner@evil.example>")
        await harness.syncAndWait()

        try await harness.poll("the fullAuto verdict's spam tag") {
            await self.harness.count("id:\(mid) and tag:spam") == 1
        }

        // The physical move rides the op queue (which schedules its own sync);
        // interleave syncs while polling so the E2E doesn't depend on its timing.
        // uid-count throws until the Spam mailbox exists (it's auto-created by
        // the move) — treat that as "not yet".
        try await harness.poll("server-side filing into Spam", timeout: 60) {
            if (try? IMAPFixture.imapctl("uid-count", "Spam", mid)) == "1" { return true }
            await self.harness.syncAndWait()
            return (try? IMAPFixture.imapctl("uid-count", "Spam", mid)) == "1"
        }
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "INBOX", mid), "0",
                       "the INBOX copy must be gone from the server")

        // The next sync relocates the local file into the Spam maildir.
        await harness.syncAndWait()
        try await harness.poll("local file relocated to the Spam maildir") {
            let files = await self.harness.files("id:\(mid) and tag:spam")
            return files.count == 1 && files[0].contains("/fixture/Spam/")
        }
    }

    // MARK: - The spam-learning baseline (what 0.0.39 headline (a) changes)

    /// Corrections ride into the SYSTEM prompt. Today the injection is the
    /// GLOBAL `corrections.suffix(20)` window — this pins the baseline the
    /// sender-keyed replacement must keep honoring (a correction reaches the
    /// model when its sender's mail is classified).
    @MainActor
    func test_corrections_reachTheModelPrompt() async throws {
        let correction = "Mail from newsletters@shop.example about weekly deals is never spam."
        try makeHarness { cfg in
            cfg.llm?.corrections = [correction]
        }
        let mid = "\(IMAPFixture.uniqueID("e2e-corr"))@vireo.test"
        try harness.seed(messageID: mid, subject: "Weekly deals digest",
                         from: "Shop News <newsletters@shop.example>")

        await harness.syncAndWait()
        try await harness.poll("classification of the corrected sender's mail") {
            await self.harness.count("id:\(mid) and tag:llm-reviewed") == 1
        }

        let call = harness.ollama.requests.first { $0.user.contains("Weekly deals digest") }
        let systemPrompt = try XCTUnwrap(call, "the message must reach the model").system
        XCTAssertTrue(systemPrompt.contains(correction),
                      "the user's correction must be injected into the system prompt")
    }
}
