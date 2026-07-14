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
    override func tearDown() async throws {
        await harness?.shutdown()
        harness = nil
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

    // MARK: - Spam learning (0.0.39): the sender-rule gate

    /// The full learning loop: the model calls a sender's mail ham; the user
    /// overrules by marking it spam (writing a sender rule); the SAME sender's
    /// NEXT arrival files to Spam with NO model call — even in confirm-first,
    /// because it's the user's own prior decision replaying.
    @MainActor
    func test_senderRule_spamGate_nextArrivalFilesWithoutModelCall() async throws {
        try makeHarness()   // confirm-first, handler says ham for unmarked mail
        let sender = "rules@e2e-rulegate.example"
        let tokenA = IMAPFixture.uniqueID("e2e-rule-a")
        let tokenB = IMAPFixture.uniqueID("e2e-rule-b")
        let aID = "\(tokenA)@vireo.test", bID = "\(tokenB)@vireo.test"

        try harness.seed(messageID: aID, subject: "First contact \(tokenA)",
                         from: "Rules <\(sender)>")
        await harness.syncAndWait()
        try await harness.poll("first message reviewed (model says ham)") {
            await self.harness.count("id:\(aID) and tag:llm-ham") == 1
        }

        // The user overrules: mark spam → sender rule + structured correction.
        harness.state.markSpam(messageID: aID, reason: "unwanted newsletter")
        try await harness.poll("the spam ruling landing in the store") {
            self.harness.state.senderRules.rule(for: sender)?.isSpam == true
        }

        // The correction was also recorded (the few-shot side of the same decision).
        XCTAssertTrue(harness.state.llm.structuredCorrections.contains { $0.sender == sender && $0.isSpam },
                      "overruling the model must record a structured correction")

        // The sender's next arrival gates: the BLOCKLIST classifier (the mirror
        // pass) tags it spam and pulls it from the inbox before the assistant
        // pass even runs — the model is never asked.
        try harness.seed(messageID: bID, subject: "Second contact \(tokenB)",
                         from: "Rules <\(sender)>")
        await harness.syncAndWait()
        try await harness.poll("the gated arrival's spam tag") {
            await self.harness.count("id:\(bID) and tag:spam") == 1
        }
        let modelCallsForB = harness.ollama.requests.filter { $0.user.contains(tokenB) }.count
        XCTAssertEqual(modelCallsForB, 0, "a ruled sender's mail must never reach the model")

        // …and it files to Spam server-side even though the mode is confirm-first
        // (reconcileSpamRouting pushes stranded spam tags after each sync).
        try await harness.poll("server-side filing of the gated arrival", timeout: 60) {
            if (try? IMAPFixture.imapctl("uid-count", "Spam", bID)) == "1" { return true }
            await self.harness.syncAndWait()
            return (try? IMAPFixture.imapctl("uid-count", "Spam", bID)) == "1"
        }

        // ⌘Z of the mark-spam gesture retracts the rule it wrote — a mis-click
        // must not leave a permanent auto-filing rule behind.
        harness.state.undo()
        try await harness.poll("the rule retracting on undo") {
            self.harness.state.senderRules.rule(for: sender) == nil
        }
    }

    /// The user's correction rides into the prompt for OTHER mail from the same
    /// domain — the sender/domain-matched few-shot injection.
    @MainActor
    func test_structuredCorrection_injectedForSameDomainMail() async throws {
        let correction = AssistantCorrection(sender: "billing@e2e-fewshot.example",
                                             domain: "e2e-fewshot.example",
                                             isSpam: true, subject: "Fake invoice",
                                             reason: "not a real vendor", date: Date())
        try makeHarness { cfg in
            cfg.llm?.structuredCorrections = [correction]
        }
        let token = IMAPFixture.uniqueID("e2e-fewshot")
        let mid = "\(token)@vireo.test"
        try harness.seed(messageID: mid, subject: "Receipt \(token)",
                         from: "Sales <sales@e2e-fewshot.example>")   // same domain, different address
        await harness.syncAndWait()
        try await harness.poll("classification of the same-domain mail") {
            await self.harness.count("id:\(mid) and tag:llm-reviewed") == 1
        }

        let call = try XCTUnwrap(harness.ollama.requests.first { $0.user.contains(token) })
        XCTAssertTrue(call.system.contains("billing@e2e-fewshot.example"),
                      "the domain-matched correction must be injected")
        XCTAssertTrue(call.system.contains("not a real vendor"))
    }

    // MARK: - Errored mail heals on the next launch

    /// A call that fails with the model REACHABLE earns `llm-error` (never
    /// re-scanned within a session — a chronically failing message must not
    /// burn a call every sync tick). But timeouts against a busy box looked
    /// the same and never self-healed (field finding: two errors sat for
    /// days). The rule now: errored mail gets ONE automatic second chance per
    /// launch, through the normal bounded pass.
    @MainActor
    func test_llmError_requeuesOncePerLaunch() async throws {
        // A stateful handler: garbage first, valid verdicts after.
        final class Mode: @unchecked Sendable {
            private let lock = NSLock()
            private var garbage = true
            func heal() { lock.lock(); garbage = false; lock.unlock() }
            var isGarbage: Bool { lock.lock(); defer { lock.unlock() }; return garbage }
        }
        let mode = Mode()
        harness = try E2EHarness(chatHandler: { _ in
            mode.isGarbage ? "not json at all" : FakeOllama.verdict(spam: false)
        })
        let token = IMAPFixture.uniqueID("e2e-heal")
        let mid = "\(token)@vireo.test"
        try harness.seed(messageID: mid, subject: "Heal me \(token)")
        await harness.syncAndWait()

        // The unparseable response earns llm-error…
        try await harness.poll("the llm-error tag") {
            await self.harness.count("id:\(mid) and tag:llm-error") == 1
        }
        // …and further passes THIS "launch" skip it (no new calls).
        let callsBefore = harness.ollama.requests.filter { $0.user.contains(token) }.count
        await harness.state.assistant.catchUpAssistant()
        let callsAfter = harness.ollama.requests.filter { $0.user.contains(token) }.count
        XCTAssertEqual(callsAfter, callsBefore, "errored mail must not re-scan within a launch")

        // "Next launch" (test seam) with a healthy model → requeued and classified.
        mode.heal()
        harness.state.assistant.resetErrorRequeueForTesting()
        await harness.state.assistant.catchUpAssistant()
        try await harness.poll("the healed verdict") {
            await self.harness.count("id:\(mid) and tag:llm-ham") == 1
        }
        let errored = await harness.count("id:\(mid) and tag:llm-error")
        XCTAssertEqual(errored, 0)
    }

    // MARK: - Mid-pass file moves (0.0.40: the read-during-catch-up race)

    /// A message whose file vanished mid-pass (rename-on-read, a workflow move,
    /// spam routing) must NOT fail silently. The old behavior: `extract()` hit
    /// the dead path, `classify()` bailed pre-call, and the loop tagged
    /// `llm-error` with NO activity entry — no badge, no Retry row, and the
    /// user's read was "the assistant ignored obvious spam". The race itself
    /// can't be interleaved deterministically (the capture and the rename are
    /// microseconds apart inside one pass), so this exercises the two pieces
    /// directly: re-resolution finds nothing better for a truly-gone file, and
    /// the error state recorded for it is durable and VISIBLE.
    @MainActor
    func test_deadFile_recordsVisibleErrorEntry() async throws {
        try makeHarness { $0.llm?.spamDetection = false }
        let token = IMAPFixture.uniqueID("e2e-deadfile")
        let mid = "\(token)@vireo.test"
        try harness.seed(messageID: mid, subject: "Now you see me \(token)")
        await harness.syncAndWait()

        let indexed = await harness.files("id:\(mid)")
        let file = try XCTUnwrap(indexed.first)
        try FileManager.default.removeItem(atPath: file)   // notmuch DB left stale on purpose

        // Nothing better exists — re-resolution hands back the captured path…
        let resolved = await harness.state.assistant.resolveReadableFile(messageID: mid, captured: file)
        XCTAssertEqual(resolved, file)
        // …and the recorded error state is durable and visible (badge + panel row).
        harness.state.assistant.recordErrorState(messageID: mid, file: resolved)
        let entry = harness.state.llmActivity.byMessage[mid]
        XCTAssertEqual(entry?.verdict, "error", "an unprocessable message must be VISIBLY errored")
        XCTAssertTrue(entry?.reason?.contains("read") == true, "reason should say the file was unreadable")
        // No model call was ever made for it (the bail is pre-network).
        let calls = harness.ollama.requests.filter { $0.user.contains(token) }
        XCTAssertTrue(calls.isEmpty, "no chat call should be made for an unreadable file")
    }

    /// The fix's happy path: the captured file path is stale (the maildir
    /// seen-flag rename) but the message is fine — the pass re-resolves the
    /// live path from notmuch and classification proceeds normally.
    @MainActor
    func test_resolveReadableFile_findsRenamedMaildirFile() async throws {
        try makeHarness { $0.llm?.spamDetection = false }
        let token = IMAPFixture.uniqueID("e2e-rename")
        let mid = "\(token)@vireo.test"
        try harness.seed(messageID: mid, subject: "Catch me \(token)")
        await harness.syncAndWait()

        let indexed = await harness.files("id:\(mid)")
        let old = try XCTUnwrap(indexed.first)
        // The seen-flag rename, exactly as marking-read performs it.
        XCTAssertTrue(old.contains(":2,"), "maildir filename should carry a flag section")
        let renamed = old + "S"
        try FileManager.default.moveItem(atPath: old, toPath: renamed)
        await harness.syncAndWait()   // `notmuch new` learns the new name

        // The stale captured path re-resolves to the live file…
        let resolved = await harness.state.assistant.resolveReadableFile(messageID: mid, captured: old)
        XCTAssertEqual(resolved, renamed)
        // …and the pass classifies it normally end-to-end.
        harness.state.llm.spamDetection = true
        await harness.state.assistant.catchUpAssistant()
        try await harness.poll("the ham verdict on the renamed file") {
            await self.harness.count("id:\(mid) and tag:llm-ham") == 1
        }
        let errored = await harness.count("id:\(mid) and tag:llm-error")
        XCTAssertEqual(errored, 0)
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
