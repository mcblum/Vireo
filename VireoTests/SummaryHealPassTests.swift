import XCTest
@testable import Vireo

/// The one-time heal of summaries stored before 0.0.86 (issue #2): the same
/// three checks new summaries get — format echo, nothing to summarize, figures
/// the message never states — applied to what is already in the verdict store.
/// The pass tests are tier-2: scratch maildir + the real bundled `notmuch`
/// (the BackgroundWriteLaneTests fixture).
@MainActor
final class SummaryHealPassTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!

    override func setUp() {
        super.setUp()
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-summaryheal-\(UUID().uuidString)", isDirectory: true)
        tempMail = tempSupport.appendingPathComponent("Mail", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempMail, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempSupport
        MbsyncConfig.maildirRootOverride = tempMail.path
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        MbsyncConfig.maildirRootOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    // MARK: - The checks (pure)

    private func msg(_ snippet: String, subject: String = "Receipt") -> LLMClassifier.Extracted {
        .init(from: "Shop <s@shop.example>", subject: subject, snippet: snippet)
    }

    func test_check_keepsAGroundedSummary() {
        XCTAssertEqual(SummaryHealPass.check("Mini PC and SSD; total $879.07",
                                             msg: msg("Mini PC $699.99, SSD $109.99, TOTAL $879.07"), context: nil),
                       .keep)
    }

    func test_check_dropsTheCopiedPromptExample() {
        XCTAssertEqual(SummaryHealPass.check("Order #045-WP-11360572 - $142.60 due July 28",
                                             msg: msg("Mini PC $699.99, SSD $109.99, TOTAL $879.07",
                                                      subject: "Thank you - Ref. 045-WP-11360572"),
                                             context: nil),
                       .ungrounded)
    }

    func test_check_dropsAFormatEcho_evenWithTheFileGone() {
        XCTAssertEqual(SummaryHealPass.check("response format in json", msg: msg("Hi ,"), context: nil),
                       .echoesInstructions)
        XCTAssertEqual(SummaryHealPass.check("response format in json", msg: nil, context: nil),
                       .echoesInstructions)
    }

    func test_check_dropsASummaryOfAnEmptyBody() {
        XCTAssertEqual(SummaryHealPass.check("Karl says hello about the demo", msg: msg("Hi ,"), context: nil),
                       .nothingToSummarize)
    }

    func test_check_withTheFileGone_keepsAnythingButAnEcho() {
        XCTAssertEqual(SummaryHealPass.check("Energy bill $88.14 due Oct 20", msg: nil, context: nil), .keep)
    }

    func test_check_aConversationSummaryMayDrawOnItsThread() {
        let reply = msg("Sounds good", subject: "Re: dinner")
        XCTAssertEqual(SummaryHealPass.check("Dinner Friday 7pm confirmed", msg: reply, context: nil),
                       .nothingToSummarize)
        XCTAssertEqual(SummaryHealPass.check("Dinner Friday 7pm confirmed", msg: reply,
                                             context: "From: Ann\nDinner Friday at 7pm?"),
                       .keep)
    }

    // MARK: - The pass (real notmuch)

    private func writeMessage(id: String, subject: String, body: String, inReplyTo: String? = nil) throws {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let reply = inReplyTo.map { "In-Reply-To: <\($0)>\nReferences: <\($0)>\n" } ?? ""
        try """
        From: Someone <someone@example.com>
        Subject: \(subject)
        Message-ID: <\(id)>
        \(reply)Date: Mon, 1 Jan 2026 00:00:00 +0000

        \(body)
        """.write(to: dir.appendingPathComponent(MaildirMessage.uniqueFilename()), atomically: true, encoding: .utf8)
    }

    private func indexMail() async throws {
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
    }

    private var storeURL: URL { tempSupport.appendingPathComponent("llm-verdicts.json") }

    /// The field cases plus the rows that must survive, across three pages.
    private func seedStore() async throws -> LLMActivityLog {
        try writeMessage(id: "receipt@x", subject: "Thank you - Ref. 045-WP-11360572",
                         body: "Mini PC 1 $699.99 Portable SSD 1 $109.99 TOTAL $879.07")
        try writeMessage(id: "hi@x", subject: "Shrike demo", body: "Hi ,")
        try writeMessage(id: "greeting@x", subject: "Demo", body: "Hi ,")
        try writeMessage(id: "bill@x", subject: "Your bill", body: "Your energy bill of $88.14 is due Oct 20.")
        try writeMessage(id: "ask@x", subject: "dinner", body: "Dinner Friday at 7pm? Let me know.")
        try writeMessage(id: "reply@x", subject: "Re: dinner", body: "Works for me", inReplyTo: "ask@x")
        try await indexMail()
        let log = LLMActivityLog(url: storeURL)
        await log.ready()
        log.setSummary(messageID: "receipt@x", summary: "Order #045-WP-11360572 - $142.60 due July 28", from: "Shop", subject: "Receipt")
        log.setSummary(messageID: "hi@x", summary: "response format in json", from: "Karl", subject: "Shrike demo")
        log.setSummary(messageID: "greeting@x", summary: "Karl says hello about the demo", from: "Karl", subject: "Demo")
        log.setSummary(messageID: "bill@x", summary: "Energy bill $88.14 due Oct 20", from: "Power", subject: "Your bill")
        log.setSummary(messageID: "reply@x", summary: "Dinner Friday 7pm confirmed", from: "Bo", subject: "Re: dinner")
        log.setSummary(messageID: "gone@x", summary: "Lunch moved to Thursday", from: "Al", subject: "Lunch")
        log.record(.init(date: Date(), from: "Sam", subject: "No summary", messageID: "ask@x", model: "m",
                         verdict: "ham", confidence: 0.9, category: nil, reason: nil, latencyMs: 1))
        await log.flushPendingWrites()
        return log
    }

    func test_pass_dropsEveryFailingSummaryAndKeepsTheRest() async throws {
        let log = try await seedStore()

        let dropped = await SummaryHealPass(notmuch: NotmuchClient(), log: log, pageSize: 2).runIfNeeded()

        XCTAssertEqual(dropped, 3)
        XCTAssertNil(log.byMessage["receipt@x"]?.summary, "the copied prompt example")
        XCTAssertNil(log.byMessage["hi@x"]?.summary, "the format echo")
        XCTAssertNil(log.byMessage["greeting@x"]?.summary, "a summary of an empty body")
        XCTAssertEqual(log.byMessage["bill@x"]?.summary, "Energy bill $88.14 due Oct 20")
        XCTAssertEqual(log.byMessage["reply@x"]?.summary, "Dinner Friday 7pm confirmed",
                       "grounded in the thread it was summarized with")
        XCTAssertEqual(log.byMessage["gone@x"]?.summary, "Lunch moved to Thursday",
                       "no file, no evidence against it")
        XCTAssertEqual(log.byMessage["receipt@x"]?.verdict, "summary", "the entry stays; only the line goes")
        XCTAssertEqual(log.byMessage["ask@x"]?.verdict, "ham")
    }

    func test_pass_persistsTheDrops() async throws {
        let log = try await seedStore()
        await SummaryHealPass(notmuch: NotmuchClient(), log: log).runIfNeeded()
        await log.flushPendingWrites()

        let reopened = LLMActivityLog(url: storeURL)
        await reopened.ready()

        XCTAssertNil(reopened.byMessage["receipt@x"]?.summary)
        XCTAssertEqual(reopened.byMessage["bill@x"]?.summary, "Energy bill $88.14 due Oct 20")
    }

    // MARK: - The version gate

    func test_pass_runsOncePerInstall() async throws {
        let log = try await seedStore()
        XCTAssertFalse(SummaryHealPass.isDone)

        let first = await SummaryHealPass(notmuch: NotmuchClient(), log: log).runIfNeeded()
        XCTAssertEqual(first, 3)
        XCTAssertTrue(SummaryHealPass.isDone)
        XCTAssertEqual(AppDefaults.store.integer(forKey: SummaryHealPass.versionKey), SummaryHealPass.version)

        // A summary written after the heal is new work — guarded at write time,
        // never re-checked by a second run.
        log.setSummary(messageID: "receipt@x", summary: "Order #045-WP-11360572 - $142.60 due July 28")
        let second = await SummaryHealPass(notmuch: NotmuchClient(), log: log).runIfNeeded()

        XCTAssertNil(second, "already done on this install")
        XCTAssertEqual(log.byMessage["receipt@x"]?.summary, "Order #045-WP-11360572 - $142.60 due July 28")
    }

    func test_pass_skipsWhenAnEarlierInstallAlreadyRanIt() async throws {
        let log = try await seedStore()
        AppDefaults.store.set(SummaryHealPass.version, forKey: SummaryHealPass.versionKey)

        let result = await SummaryHealPass(notmuch: NotmuchClient(), log: log).runIfNeeded()

        XCTAssertNil(result)
        XCTAssertEqual(log.byMessage["hi@x"]?.summary, "response format in json")
    }

    func test_pass_withNothingStored_stampsTheVersion() async throws {
        let log = LLMActivityLog(url: storeURL)

        let result = await SummaryHealPass(notmuch: NotmuchClient(), log: log).runIfNeeded()

        XCTAssertEqual(result, 0)
        XCTAssertTrue(SummaryHealPass.isDone)
    }
}
