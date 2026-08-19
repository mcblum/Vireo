import XCTest
@testable import Vireo

/// The summary/analysis firewall, end to end (field report 2026-08-18: real
/// mail previewing as "Domain mismatch; …"). The judging call's prompt is
/// saturated with verdict vocabulary and small models leak it into the summary
/// field on HAM votes too — the spam-vote-only drop (0.0.63) never sees those,
/// and prompt rules alone have failed repeatedly. So the boundary check is
/// deterministic code. What these pin:
///  - `summaryLeaksAnalysis` recognizes verdict rationale, while sparing honest
///    summaries about security/domain topics,
///  - a leaking inline summary is never stored — classify re-summarizes on the
///    clean summary-only prompt and stores THAT,
///  - an honest inline summary is stored as-is, with no extra model call.
@MainActor
final class SummaryFirewallTests: XCTestCase {

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("summary-firewall-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    // MARK: - Detector

    func test_summaryLeaksAnalysis_flagsVerdictRationale() {
        // The recurring field shapes: ham verdicts wearing the judging call's
        // reasoning as their preview line.
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis(
            "Domain mismatch; energy bill $142.60 due July 28"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis(
            "Payment due soon; transaction mismatch; sender domain does not match company domain"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis(
            "Legitimate invoice from Apple; subscription renewed"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis(
            "Domain matches; renewal notice for hosting plan"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis("Not spam; newsletter about savings"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis("Suspicious sender claims package held"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis("Sent from free provider; asks for gift cards"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis("Likely phishing; verify account link"))
        XCTAssertTrue(LLMClassifier.summaryLeaksAnalysis("Look-alike domain impersonating PayPal"))
    }

    func test_summaryLeaksAnalysis_sparesHonestSummaries() {
        XCTAssertFalse(LLMClassifier.summaryLeaksAnalysis("Energy bill $142.60 due July 28"))
        XCTAssertFalse(LLMClassifier.summaryLeaksAnalysis("Class tonight 8:30; arrive 10 min early"))
        // Mail genuinely ABOUT domains or security stays summarizable.
        XCTAssertFalse(LLMClassifier.summaryLeaksAnalysis("Domain example.com renews Sept 1; auto-pay on"))
        XCTAssertFalse(LLMClassifier.summaryLeaksAnalysis("Suspicious sign-in attempt blocked; review activity"))
        XCTAssertFalse(LLMClassifier.summaryLeaksAnalysis("New job matches for backend engineer role"))
        XCTAssertFalse(LLMClassifier.summaryLeaksAnalysis("Drive 3 bad sectors up; back up and run Extended Test"))
    }

    // MARK: - Classify path

    /// A judging backend that votes HAM but writes its rationale into the
    /// inline summary — the leak. The clean summary-only call (schema without
    /// "spam") answers honestly, and counts itself.
    private final class LeakyJudgeChat: LLMChatting, @unchecked Sendable {
        let inlineSummary: String
        private(set) var cleanSummaryCalls = 0
        init(inlineSummary: String) { self.inlineSummary = inlineSummary }
        var model: String { "test-model" }
        var service: String { "Test" }
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            let props = (schema?["properties"] as? [String: Any]) ?? [:]
            if props["spam"] != nil {
                return """
                {"spam": false, "confidence": 0.62, "reason": "domain matches company", \
                "kind": "receipt", "summary": "\(inlineSummary)"}
                """
            }
            cleanSummaryCalls += 1
            return #"{"summary": "Energy bill $142.60 due July 28"}"#
        }
        func test() async throws -> Int { 1 }
    }

    private func writeMessage(messageID: String) throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("vireo-firewall-\(UUID().uuidString).eml")
        let eml = """
        From: Clinic <billing@clinic.example>
        Subject: Your statement is ready
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Your energy bill of $142.60 is due July 28.
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func test_classify_replacesLeakingInlineSummary_viaCleanPrompt() async throws {
        let log = LLMActivityLog()
        let chat = LeakyJudgeChat(inlineSummary: "Domain mismatch; energy bill $142.60 due July 28")
        var c = LLMClassifier(client: chat, log: log)
        c.mode = .previewOnly
        c.summaries = true
        let file = try writeMessage(messageID: "leaky-ham@vireo.test")

        _ = await c.classify(file: file)

        let entry = try XCTUnwrap(log.byMessage["leaky-ham@vireo.test"])
        XCTAssertEqual(entry.verdict, "ham")
        XCTAssertEqual(entry.summary, "Energy bill $142.60 due July 28",
                       "the leaked inline summary must be replaced by the clean-prompt result")
        XCTAssertEqual(chat.cleanSummaryCalls, 1,
                       "exactly one corrective summary-only call")
        // The rationale still lives where it belongs.
        XCTAssertEqual(entry.reason, "domain matches company")
    }

    func test_classify_keepsHonestInlineSummary_noExtraCall() async throws {
        let log = LLMActivityLog()
        let chat = LeakyJudgeChat(inlineSummary: "Statement ready; $142.60 due July 28")
        var c = LLMClassifier(client: chat, log: log)
        c.mode = .previewOnly
        c.summaries = true
        let file = try writeMessage(messageID: "honest-ham@vireo.test")

        _ = await c.classify(file: file)

        let entry = try XCTUnwrap(log.byMessage["honest-ham@vireo.test"])
        XCTAssertEqual(entry.summary, "Statement ready; $142.60 due July 28")
        XCTAssertEqual(chat.cleanSummaryCalls, 0,
                       "an honest inline summary costs no second call")
    }
}
