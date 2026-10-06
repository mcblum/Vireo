import XCTest
@testable import Vireo

/// The one-time re-judge of spam votes cast on an undecoded base64 body
/// (issue #3): before 0.0.86 a single-part base64 message reached the model as
/// noise, and Micro Center's pickup notice was voted spam on From/Subject alone.
/// Tier-2: scratch maildir + the real bundled `notmuch`, a scripted model.
@MainActor
final class Base64RejudgePassTests: XCTestCase {

    private var tempSupport: URL!
    private var tempMail: URL!
    private let notmuch = NotmuchClient()

    override func setUp() {
        super.setUp()
        let resolvedTmp: String = {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }
            defer { free(real) }
            return String(cString: real)
        }()
        tempSupport = URL(fileURLWithPath: resolvedTmp, isDirectory: true)
            .appendingPathComponent("vireo-b64rejudge-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - Fixtures

    private static let pickupHTML =
        "<html><body><p>Your order is ready for pickup at the Dallas store. Bring your ID.</p></body></html>"

    private func singlePartBase64(id: String) -> String {
        """
        From: Micro Center <csrs@microcenterorder.com>
        Subject: Order Received - Await Final Pickup Confirmation
        Message-ID: <\(id)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000
        MIME-Version: 1.0
        Content-Type: text/html; charset="utf-8"
        Content-Transfer-Encoding: base64

        \(Data(Self.pickupHTML.utf8).base64EncodedString(options: .lineLength76Characters))
        """
    }

    private func multipartBase64(id: String) -> String {
        let part = Data("Your order is ready for pickup.".utf8).base64EncodedString()
        return """
        From: Shop <orders@shop.example>
        Subject: Order ready
        Message-ID: <\(id)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000
        MIME-Version: 1.0
        Content-Type: multipart/alternative; boundary="b1"
        Content-Transfer-Encoding: base64

        --b1
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        \(part)
        --b1--
        """
    }

    private func plain(id: String) -> String {
        """
        From: Deals <deals@cheap-pills.example>
        Subject: You won
        Message-ID: <\(id)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Claim your prize now by sending a gift card.
        """
    }

    @discardableResult
    private func write(_ eml: String) throws -> String {
        let dir = tempMail.appendingPathComponent("acct/INBOX/cur", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(MaildirMessage.uniqueFilename())
        try eml.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func tags(of id: String) async throws -> Set<String> {
        let data = try await Subprocess.run(BundledTools.path(for: "notmuch"),
                                            ["search", "--output=tags", "--exclude=false", NotmuchClient.idTerm(id)],
                                            env: BundledTools.childEnvironment)
        return Set(String(decoding: data.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init))
    }

    private func spamVote(_ id: String, model: String = "test-model") -> LLMActivity {
        .init(date: Date(), from: "Micro Center <csrs@microcenterorder.com>", subject: "Order Received",
              messageID: id, model: model, verdict: "spam", confidence: 0.9, category: nil,
              reason: "Mismatch; the sender domain does not match", latencyMs: 10, applied: false)
    }

    /// Indexes the fixture mail, tags every message `llm-spam`, and records a
    /// spam vote per id: three model votes, one user decision, one sender rule.
    private func seed() async throws -> LLMActivityLog {
        try write(singlePartBase64(id: "b64@x"))
        try write(multipartBase64(id: "multi@x"))
        try write(plain(id: "plain@x"))
        try write(singlePartBase64(id: "user@x"))
        try write(singlePartBase64(id: "rule@x"))
        BundledTools.ensureNotmuchConfig()
        _ = try await Subprocess.run(BundledTools.path(for: "notmuch"), ["new"], env: BundledTools.childEnvironment)
        try await notmuch.tag(add: ["llm-reviewed", "llm-spam"], matching: "*", lane: .background)
        try await notmuch.tag(add: ["llm-user"], matching: NotmuchClient.idTerm("user@x"), lane: .background)
        let log = LLMActivityLog(url: tempSupport.appendingPathComponent("llm-verdicts.json"))
        await log.ready()
        for id in ["b64@x", "multi@x", "plain@x", "user@x"] { log.record(spamVote(id)) }
        log.setUserDecision(messageID: "user@x", spam: true)
        log.record(spamVote("rule@x", model: "sender-rule"))
        return log
    }

    /// Votes as scripted, counting calls; `throwing` simulates a dead model box.
    private final class ScriptedJudge: LLMChatting, @unchecked Sendable {
        let spam: Bool
        let throwing: Bool
        private(set) var calls = 0
        init(spam: Bool, throwing: Bool = false) { self.spam = spam; self.throwing = throwing }
        var model: String { "test-model" }
        var service: String { "Test" }
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            calls += 1
            if throwing { throw URLError(.cannotConnectToHost) }
            return spam
                ? #"{"spam": true, "confidence": 0.9, "reason": "prize scam", "kind": "promotion"}"#
                : #"{"spam": false, "confidence": 0.8, "reason": "store pickup notice", "kind": "notification"}"#
        }
        func test() async throws -> Int { 1 }
    }

    /// The assistant's classifier shape: verdicts land through the shared
    /// verdict-tag write, exactly as `AssistantEngine.applyLLMTags` does.
    private func classifier(_ judge: ScriptedJudge, log: LLMActivityLog) -> LLMClassifier {
        let notmuch = self.notmuch
        return LLMClassifier(client: judge, log: log, mode: .confirmFirst,
                             onVerdict: { mid, spam in
                                 await AssistantEngine.applyLLMTags(notmuch: notmuch, messageID: mid, spam: spam)
                             })
    }

    private func run(_ judge: ScriptedJudge, log: LLMActivityLog, pageSize: Int = 2,
                     skipSender: (String) -> Bool = { _ in false },
                     reachable: Bool = true) async -> Base64RejudgePass.Result? {
        await Base64RejudgePass(notmuch: notmuch, log: log, pageSize: pageSize)
            .runIfNeeded(classifier: classifier(judge, log: log),
                         skipSender: skipSender, isReachable: { reachable })
    }

    // MARK: - Detection

    func test_detects_singlePartBase64_only() throws {
        XCTAssertTrue(Base64RejudgePass.isSinglePartBase64(file: try write(singlePartBase64(id: "a@x"))))
        XCTAssertFalse(Base64RejudgePass.isSinglePartBase64(file: try write(multipartBase64(id: "b@x"))),
                       "a multipart message's parts were always decoded")
        XCTAssertFalse(Base64RejudgePass.isSinglePartBase64(file: try write(plain(id: "c@x"))))
        XCTAssertFalse(Base64RejudgePass.isSinglePartBase64(file: "/nonexistent/file"))
    }

    func test_candidates_areModelSpamVotesOnly() {
        var user = spamVote("user@x"); user.userDecided = true
        var ham = spamVote("ham@x"); ham.verdict = "ham"
        let store = ["model@x": spamVote("model@x"), "user@x": user, "ham@x": ham,
                     "rule@x": spamVote("rule@x", model: "sender-rule")]
        XCTAssertEqual(Base64RejudgePass.candidateIDs(store), ["model@x"])
    }

    func test_affectedMessages_findsTheBase64VoteAmongThePages() async throws {
        let log = try await seed()
        let affected = await Base64RejudgePass(notmuch: notmuch, log: log, pageSize: 1).affectedMessages()
        XCTAssertEqual(affected?.map(\.id), ["b64@x"])
    }

    // MARK: - Re-judging

    func test_hamReverdict_clearsLLMSpam_andLeavesEveryoneElse() async throws {
        let log = try await seed()
        let judge = ScriptedJudge(spam: false)

        let result = await run(judge, log: log)

        XCTAssertEqual(result, .init(rejudged: 1, cleared: 1))
        XCTAssertEqual(judge.calls, 1, "only the base64 vote goes back to the model")
        XCTAssertEqual(log.byMessage["b64@x"]?.verdict, "ham")
        XCTAssertEqual(log.byMessage["b64@x"]?.reason, "store pickup notice")
        let healed = try await tags(of: "b64@x")
        XCTAssertTrue(healed.contains("llm-ham"))
        XCTAssertFalse(healed.contains("llm-spam"))
        for id in ["multi@x", "plain@x", "user@x", "rule@x"] {
            XCTAssertEqual(log.byMessage[id]?.verdict, "spam", id)
            let t = try await tags(of: id)
            XCTAssertTrue(t.contains("llm-spam"), "\(id) keeps its verdict")
        }
        XCTAssertTrue(Base64RejudgePass.isDone)
    }

    func test_spamReverdict_keepsTheOriginalRecord() async throws {
        let log = try await seed()
        log.resolve(messageID: "b64@x", applied: false)   // the user dismissed the flag

        let result = await run(ScriptedJudge(spam: true), log: log)

        XCTAssertEqual(result, .init(rejudged: 1, cleared: 0))
        XCTAssertEqual(log.byMessage["b64@x"]?.reason, "Mismatch; the sender domain does not match")
        XCTAssertEqual(log.byMessage["b64@x"]?.resolved, true, "a dismissed flag must not resurface")
        let t = try await tags(of: "b64@x")
        XCTAssertTrue(t.contains("llm-spam"))
    }

    func test_ruledSender_isLeftAlone() async throws {
        let log = try await seed()
        let judge = ScriptedJudge(spam: false)

        let result = await run(judge, log: log, skipSender: { $0 == "csrs@microcenterorder.com" })

        XCTAssertEqual(result, .init())
        XCTAssertEqual(judge.calls, 0)
        XCTAssertEqual(log.byMessage["b64@x"]?.verdict, "spam")
    }

    func test_unreachableModel_stopsUnstamped_andKeepsTheVote() async throws {
        let log = try await seed()

        let result = await run(ScriptedJudge(spam: false, throwing: true), log: log, reachable: false)

        XCTAssertNil(result)
        XCTAssertFalse(Base64RejudgePass.isDone, "re-runs once the model is back")
        XCTAssertEqual(log.byMessage["b64@x"]?.verdict, "spam")
        XCTAssertEqual(log.byMessage["b64@x"]?.reason, "Mismatch; the sender domain does not match")
    }

    // MARK: - The version gate

    func test_runsOncePerInstall() async throws {
        let log = try await seed()
        _ = await run(ScriptedJudge(spam: true), log: log)
        XCTAssertEqual(AppDefaults.store.integer(forKey: Base64RejudgePass.versionKey), Base64RejudgePass.version)

        let judge = ScriptedJudge(spam: false)
        let second = await run(judge, log: log)

        XCTAssertNil(second)
        XCTAssertEqual(judge.calls, 0)
        XCTAssertEqual(log.byMessage["b64@x"]?.verdict, "spam")
    }
}
