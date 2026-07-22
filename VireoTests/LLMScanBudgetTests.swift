import XCTest
@testable import Vireo

/// The context-window budget (field find 2026-07-22): a Townscript ticket email
/// blew Apple Intelligence's 4,096-token session window — shared by
/// instructions, content, and response, so no fixed content cap is provably
/// safe — and the classifier terminally abstained (no badge, no summary).
/// These tests pin the fix: a user-configurable per-scan content budget
/// (`LLMConfig.scanCharLimit`), head+tail truncation that keeps the parts that
/// carry the signal, and a shrink-and-retry ladder when the provider still
/// reports an overflow.
@MainActor
final class LLMScanBudgetTests: XCTestCase {

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("llm-budget-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    // MARK: - truncated(_:to:)

    func test_shortTextPassesThroughUntouched() {
        let text = String(repeating: "word ", count: 100)
        XCTAssertEqual(LLMClassifier.truncated(text, to: 2000), text)
    }

    func test_longTextKeepsHeadAndTailWithinBudget() {
        let head = "OPENING-PITCH "
        let tail = " UNSUBSCRIBE-FOOTER"
        let text = head + String(repeating: "filler ", count: 2000) + tail
        let out = LLMClassifier.truncated(text, to: 2000)
        XCTAssertLessThanOrEqual(out.count, 2000)
        XCTAssertTrue(out.hasPrefix(head), "the opening (most spam signal) must survive")
        XCTAssertTrue(out.hasSuffix(tail), "the footer (sender identity, unsubscribe) must survive")
        XCTAssertTrue(out.contains("[…]"), "the cut must be visible to the model")
    }

    // MARK: - overflowBudgets(from:)

    func test_ladderHalvesThenFloors() {
        XCTAssertEqual(LLMClassifier.overflowBudgets(from: 2000), [2000, 1000, 800])
        XCTAssertEqual(LLMClassifier.overflowBudgets(from: 6000), [6000, 3000, 800])
    }

    func test_ladderDedupesAndNeverGoesBelowFloor() {
        XCTAssertEqual(LLMClassifier.overflowBudgets(from: 1600), [1600, 800])
        XCTAssertEqual(LLMClassifier.overflowBudgets(from: 800), [800])
        XCTAssertEqual(LLMClassifier.overflowBudgets(from: 500), [800])
    }

    // MARK: - LLMConfig.scanCharLimit decode

    private func decoded(_ json: String) throws -> LLMConfig {
        try JSONDecoder().decode(LLMConfig.self, from: Data(json.utf8))
    }

    func test_missingKeyDecodesToDefault() throws {
        XCTAssertEqual(try decoded(#"{"enabled": true}"#).scanCharLimit,
                       LLMConfig.defaultScanCharLimit)
    }

    func test_outOfRangeValuesClampOnDecode() throws {
        XCTAssertEqual(try decoded(#"{"scanCharLimit": 50}"#).scanCharLimit,
                       LLMConfig.scanCharLimitRange.lowerBound)
        XCTAssertEqual(try decoded(#"{"scanCharLimit": 999999}"#).scanCharLimit,
                       LLMConfig.scanCharLimitRange.upperBound)
    }

    // MARK: - shrink-and-retry (the Townscript fix, end to end)

    /// A chat backend with a hard prompt-size ceiling: any user prompt above it
    /// throws the provider's context-overflow decline (what Apple Intelligence's
    /// exceededContextWindowSize normalizes to); anything that fits gets a
    /// confident ham verdict.
    private final class CeilingChat: LLMChatting, @unchecked Sendable {
        let ceiling: Int
        private let lock = NSLock()
        private var recorded: [Int] = []
        var promptSizes: [Int] { lock.lock(); defer { lock.unlock() }; return recorded }
        init(ceiling: Int) { self.ceiling = ceiling }
        var model: String { "test-model" }
        var service: String { "Test" }
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            lock.lock(); recorded.append(user.count); lock.unlock()
            guard user.count <= ceiling else {
                throw LLMAbstainError(why: "message too long",
                                      detail: "Exceeded model context window size",
                                      isContextOverflow: true)
            }
            return #"{"spam": false, "confidence": 0.9, "category": "test", "reason": "fits"}"#
        }
        func test() async throws -> Int { 1 }
    }

    private actor Callbacks {
        var verdicts: [(mid: String, spam: Bool)] = []
        var abstains: [String] = []
        func verdict(_ mid: String, _ spam: Bool) { verdicts.append((mid, spam)) }
        func abstain(_ mid: String) { abstains.append(mid) }
    }

    private func writeLongMessage(messageID: String = "budget-test@vireo.test") throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("vireo-budget-\(UUID().uuidString).eml")
        let eml = """
        From: Townscript <tickets@example.com>
        Subject: Your Ticket
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        \(String(repeating: "ticket detail words ", count: 400))
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func test_overflowRetriesSmallerAndReachesAVerdict() async throws {
        let log = LLMActivityLog()
        let callbacks = Callbacks()
        let chat = CeilingChat(ceiling: 1200)   // full 2000-char budget overflows; half fits
        let file = try writeLongMessage()
        let classifier = LLMClassifier(client: chat, log: log, mode: .fullAuto,
                                       scanCharLimit: 2000,
                                       onVerdict: { mid, spam in await callbacks.verdict(mid, spam) },
                                       onAbstain: { mid in await callbacks.abstain(mid) })

        let verdict = await classifier.classify(file: file)

        XCTAssertEqual(verdict?.label, .ham, "the shrunken retry must produce a real verdict")
        XCTAssertEqual(chat.promptSizes.count, 2, "one overflow, one fitting retry")
        XCTAssertLessThan(chat.promptSizes[1], chat.promptSizes[0])
        let recorded = await callbacks.verdicts
        XCTAssertEqual(recorded.map(\.spam), [false])
        XCTAssertEqual(log.byMessage["budget-test@vireo.test"]?.verdict, "ham")
    }

    func test_ladderExhaustedStillAbstainsHonestly() async throws {
        let log = LLMActivityLog()
        let callbacks = Callbacks()
        let chat = CeilingChat(ceiling: 10)   // nothing ever fits
        let file = try writeLongMessage(messageID: "exhausted@vireo.test")
        let classifier = LLMClassifier(client: chat, log: log, mode: .fullAuto,
                                       scanCharLimit: 2000,
                                       onVerdict: { mid, spam in await callbacks.verdict(mid, spam) },
                                       onAbstain: { mid in await callbacks.abstain(mid) })

        let verdict = await classifier.classify(file: file)

        XCTAssertNil(verdict, "an exhausted ladder must not vote")
        XCTAssertEqual(chat.promptSizes.count, 3, "every rung tried: full, half, floor")
        XCTAssertEqual(log.byMessage["exhausted@vireo.test"]?.verdict, "abstain")
        let abstained = await callbacks.abstains
        XCTAssertEqual(abstained, ["exhausted@vireo.test"])
        let recorded = await callbacks.verdicts
        XCTAssertTrue(recorded.isEmpty, "no llm-spam/llm-ham for an abstain")
    }
}
