import XCTest
@testable import Vireo

/// Tests the sender rules — the deterministic per-address ham/spam gate (0.0.39
/// spam learning, grown out of the trusted-senders allowlist). Halves: pulling
/// the sender address off disk (`MailSender`), the pipeline short-circuits in
/// both directions, the store's rule semantics + legacy migration, and the
/// sender/domain-matched correction injection.
final class SenderRuleTests: XCTestCase {

    // Isolate every store this file touches (LLMActivityLog persists to
    // llm-verdicts.json under the support dir — an unisolated test writes into
    // the developer's REAL verdict store; it happened).
    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-senderrules-\(UUID().uuidString)", isDirectory: true)
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    // MARK: MailSender.address

    func test_extractsAngleBracketAddress() {
        XCTAssertEqual(MailSender.extractAddress("Spouse Name <spouse@example.com>"), "spouse@example.com")
    }

    func test_extractsBareAddress() {
        XCTAssertEqual(MailSender.extractAddress("spouse@example.com"), "spouse@example.com")
    }

    func test_lowercasesAddress() {
        XCTAssertEqual(MailSender.extractAddress("ME <Spouse@Example.COM>"), "spouse@example.com")
    }

    func test_readsFromHeaderOffDisk() throws {
        let file = try writeMessage(from: "Spouse <spouse@example.com>", subject: "hi")
        defer { try? FileManager.default.removeItem(atPath: file) }
        XCTAssertEqual(MailSender.address(file: file), "spouse@example.com")
    }

    func test_domainOfAddress() {
        XCTAssertEqual(MailSender.domain(of: "a@b.example"), "b.example")
        XCTAssertEqual(MailSender.domain(of: "A@Sub.B.EXAMPLE"), "sub.b.example")
        XCTAssertNil(MailSender.domain(of: "no-at-sign"))
        XCTAssertNil(MailSender.domain(of: "trailing@"))
    }

    // MARK: pipeline short-circuits

    /// The core guarantee: a trusted sender's mail is ham even when a downstream
    /// classifier is screaming spam — the allowlist's definitive ham wins.
    func test_trustedSenderBeatsADownstreamSpamVote() async throws {
        let file = try writeMessage(from: "spouse@example.com", subject: "anything")
        defer { try? FileManager.default.removeItem(atPath: file) }

        let filter = SpamFilter(classifiers: [
            AllowlistClassifier(trusted: ["spouse@example.com"]),
            AlwaysSpam(),
        ])
        let verdict = await filter.classify(file: file)
        XCTAssertEqual(verdict?.label, .ham)
        XCTAssertEqual(verdict?.source, "allowlist")
    }

    /// An untrusted sender still gets the downstream spam verdict — the allowlist
    /// only protects the people on it.
    func test_untrustedSenderStillFlaggedSpam() async throws {
        let file = try writeMessage(from: "scammer@evil.example", subject: "you won")
        defer { try? FileManager.default.removeItem(atPath: file) }

        let filter = SpamFilter(classifiers: [
            AllowlistClassifier(trusted: ["spouse@example.com"]),
            AlwaysSpam(),
        ])
        let verdict = await filter.classify(file: file)
        XCTAssertEqual(verdict?.label, .spam)
    }

    /// The other direction: a spam-ruled sender is DEFINITIVE spam before any
    /// learned classifier votes ham.
    func test_spamRuledSenderBeatsADownstreamHamVote() async throws {
        let file = try writeMessage(from: "promo@blast.example", subject: "deals")
        defer { try? FileManager.default.removeItem(atPath: file) }

        let filter = SpamFilter(classifiers: [
            BlocklistClassifier(spamRuled: ["promo@blast.example"]),
            AlwaysHam(),
        ])
        let verdict = await filter.classify(file: file)
        XCTAssertEqual(verdict?.label, .spam)
        XCTAssertEqual(verdict?.source, "blocklist")
        XCTAssertEqual(verdict?.definitive, true)
    }

    // MARK: store rule semantics

    @MainActor func test_storeTrustsAndRemoves() {
        let store = SenderRuleStore(url: tempStoreURL())
        store.trust("Spouse@Example.com")
        XCTAssertTrue(store.contains("spouse@example.com"))
        store.untrust("spouse@example.com")
        XCTAssertFalse(store.contains("spouse@example.com"))
    }

    @MainActor func test_blockOverridesDerivedTrust() {
        let store = SenderRuleStore(url: tempStoreURL())
        store.setDerived(["contact@example.com"])
        XCTAssertTrue(store.contains("contact@example.com"))
        store.untrust("contact@example.com")   // a derived address → recorded as blocked
        XCTAssertFalse(store.contains("contact@example.com"))
    }

    /// A spam ruling beats derived trust: marking a contact's mail spam must win
    /// over the implicit contacts/sent allowlist.
    @MainActor func test_spamRuleBeatsDerivedTrust() {
        let store = SenderRuleStore(url: tempStoreURL())
        store.setDerived(["newsletter@known.example"])
        XCTAssertTrue(store.contains("newsletter@known.example"))
        store.markSpam("newsletter@known.example", reason: "unsubscribe ignored")
        XCTAssertFalse(store.contains("newsletter@known.example"))
        XCTAssertEqual(store.rule(for: "newsletter@known.example")?.isSpam, true)
        XCTAssertTrue(store.allSpam.contains("newsletter@known.example"))
        XCTAssertFalse(store.all.contains("newsletter@known.example"))
    }

    /// The latest ruling per address wins, in both directions.
    @MainActor func test_latestRulingWins() {
        let store = SenderRuleStore(url: tempStoreURL())
        store.markSpam("flip@example.com")
        XCTAssertEqual(store.rule(for: "flip@example.com")?.isSpam, true)
        store.trust("flip@example.com")
        XCTAssertEqual(store.rule(for: "flip@example.com")?.isSpam, false)
        XCTAssertTrue(store.contains("flip@example.com"))
        XCTAssertTrue(store.allSpam.isEmpty)
    }

    /// Rules survive a reload, and the pre-0.0.39 `{trusted, blocked}` store
    /// shape migrates to ham rules.
    @MainActor func test_persistenceRoundTrip_andLegacyMigration() throws {
        let url = tempStoreURL()
        do {
            let store = SenderRuleStore(url: url)
            store.trust("keep@example.com", reason: "family")
            store.markSpam("drop@example.com", reason: "scam")
        }
        let reloaded = SenderRuleStore(url: url)
        XCTAssertEqual(reloaded.rule(for: "keep@example.com")?.isSpam, false)
        XCTAssertEqual(reloaded.rule(for: "keep@example.com")?.reason, "family")
        XCTAssertEqual(reloaded.rule(for: "drop@example.com")?.isSpam, true)

        // Legacy shape → ham rules + preserved blocks.
        let legacyURL = tempStoreURL()
        let legacy = #"{"trusted":["old@example.com"],"blocked":["gone@example.com"]}"#
        try legacy.write(to: legacyURL, atomically: true, encoding: .utf8)
        let migrated = SenderRuleStore(url: legacyURL)
        XCTAssertEqual(migrated.rule(for: "old@example.com")?.isSpam, false)
        XCTAssertTrue(migrated.contains("old@example.com"))
        migrated.setDerived(["gone@example.com"])
        XCTAssertFalse(migrated.contains("gone@example.com"), "legacy blocks must survive migration")
    }

    // MARK: sender/domain-matched correction injection

    private func correction(_ sender: String, spam: Bool, subject: String,
                            daysAgo: Double = 0) -> AssistantCorrection {
        AssistantCorrection(sender: sender, domain: MailSender.domain(of: sender) ?? "",
                            isSpam: spam, subject: subject, reason: nil,
                            date: Date().addingTimeInterval(-daysAgo * 86_400))
    }

    /// Exact-sender corrections come first, then same-domain, then legacy
    /// globals fill — and corrections about unrelated senders don't ride along.
    @MainActor func test_correctionLines_matchSenderThenDomain_thenLegacyFill() {
        let classifier = LLMClassifier(
            client: LLMClient(baseURL: "http://localhost:1", model: "m"),
            log: LLMActivityLog(),
            corrections: ["legacy global guidance"],
            structuredCorrections: [
                correction("news@shop.example", spam: false, subject: "Weekly deals", daysAgo: 2),
                correction("billing@shop.example", spam: true, subject: "Fake invoice", daysAgo: 1),
                correction("stranger@other.example", spam: true, subject: "Unrelated", daysAgo: 0),
            ])

        let lines = classifier.correctionLines(sender: "news@shop.example")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("news@shop.example"), "exact sender match must come first")
        XCTAssertTrue(lines[1].contains("billing@shop.example"), "same-domain match must follow")
        XCTAssertEqual(lines[2], "legacy global guidance")
        XCTAssertFalse(lines.joined().contains("stranger@other.example"),
                       "corrections about unrelated senders must not ride along")
    }

    @MainActor func test_correctionLines_capHolds_matchesBeatLegacy() {
        let many = (0..<15).map { correction("s\($0)@d.example", spam: true, subject: "S\($0)", daysAgo: Double($0)) }
        let classifier = LLMClassifier(
            client: LLMClient(baseURL: "http://localhost:1", model: "m"),
            log: LLMActivityLog(),
            corrections: ["legacy 1", "legacy 2"],
            structuredCorrections: many)

        let lines = classifier.correctionLines(sender: "s0@d.example")
        XCTAssertEqual(lines.count, 10, "the injection cap must hold")
        XCTAssertFalse(lines.contains("legacy 1"), "matches fill the cap before legacy globals")
        XCTAssertTrue(lines[0].contains("s0@d.example"), "the exact sender still comes first")
    }

    @MainActor func test_correctionLines_noSender_legacyOnly() {
        let classifier = LLMClassifier(
            client: LLMClient(baseURL: "http://localhost:1", model: "m"),
            log: LLMActivityLog(),
            corrections: ["legacy global guidance"],
            structuredCorrections: [correction("a@b.example", spam: true, subject: "X")])
        let lines = classifier.correctionLines(sender: nil)
        XCTAssertEqual(lines, ["legacy global guidance"])
    }

    // MARK: activity blank-row backfill

    @MainActor func test_fillHeaders_backfillsPlaceholderEntry() {
        let log = LLMActivityLog()
        log.setUserDecision(messageID: "mid@test", spam: true)   // placeholder: empty from/subject
        XCTAssertEqual(log.byMessage["mid@test"]?.from, "")
        log.fillHeaders(messageID: "mid@test", from: "Real Sender <real@example.com>", subject: "Real subject")
        let entry = log.byMessage["mid@test"]
        XCTAssertEqual(entry?.from, "Real Sender <real@example.com>")
        XCTAssertEqual(entry?.subject, "Real subject")
        XCTAssertEqual(entry?.verdict, "spam")
        XCTAssertEqual(entry?.userDecided, true)

        // A real entry (non-empty from) is never overwritten.
        log.fillHeaders(messageID: "mid@test", from: "someone@else.example", subject: "Other")
        XCTAssertEqual(log.byMessage["mid@test"]?.from, "Real Sender <real@example.com>")
    }

    // MARK: helpers

    /// A stub classifier that votes spam on everything — stands in for a drifted
    /// bogofilter / over-eager LLM.
    private struct AlwaysSpam: SpamClassifier {
        let name = "always-spam"
        func classify(file: String) async -> SpamVerdict? {
            SpamVerdict(label: .spam, score: 1.0, source: name, reason: "test")
        }
        func train(files: [String], asSpam: Bool) async {}
    }

    /// …and its mirror: a classifier that vouches for everything.
    private struct AlwaysHam: SpamClassifier {
        let name = "always-ham"
        func classify(file: String) async -> SpamVerdict? {
            SpamVerdict(label: .ham, score: 0.0, source: name, reason: "test")
        }
        func train(files: [String], asSpam: Bool) async {}
    }

    /// A throwaway store path so persistence tests don't touch the shared app file
    /// or each other.
    private func tempStoreURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vireo-senderrules-\(UUID().uuidString).json")
    }

    private func writeMessage(from: String, subject: String) throws -> String {
        let dir = NSTemporaryDirectory()
        let path = (dir as NSString).appendingPathComponent("vireo-test-\(UUID().uuidString).eml")
        let eml = "From: \(from)\nSubject: \(subject)\nDate: Mon, 1 Jan 2024 00:00:00 +0000\n\nBody text.\n"
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
}

/// User prompt-guidance injection (Settings ▸ Assistant): standing spam
/// guidance rides the classify prompt; the summary style rides the summary
/// prompts. Both are marked as subordinate to the app-owned rules, and an
/// empty field injects NOTHING (the prompts stay byte-identical).
@MainActor
final class PromptGuidanceTests: XCTestCase {
    private func classifier(style: String = "", guidance: String = "") -> LLMClassifier {
        LLMClassifier(client: LLMClient(baseURL: "http://localhost:1", model: "m"),
                      log: LLMActivityLog(), summaries: true,
                      summaryStyle: style, spamGuidance: guidance)
    }

    func test_spamGuidance_appearsInSystemPrompt_markedSubordinate() {
        let prompt = classifier(guidance: "mail from *.lab.example is my own infra — never spam")
            .systemPrompt(sender: "a@b.example")
        XCTAssertTrue(prompt.contains("Standing guidance from the user"))
        XCTAssertTrue(prompt.contains("*.lab.example"))
        XCTAssertTrue(prompt.contains("never changes the output format"))
    }

    func test_emptyFields_injectNothing() {
        let bare = classifier().systemPrompt(sender: "a@b.example")
        XCTAssertFalse(bare.contains("Standing guidance"))
        XCTAssertFalse(bare.contains("STYLE preferences"))
    }

    func test_summaryStyle_ridesTheInlineSummaryInstruction() {
        let prompt = classifier(style: "max 10 words; include dollar amounts")
            .systemPrompt(sender: "a@b.example")
        XCTAssertTrue(prompt.contains("STYLE preferences"))
        XCTAssertTrue(prompt.contains("include dollar amounts"))
        XCTAssertTrue(prompt.contains("the rules win"))
    }
}
