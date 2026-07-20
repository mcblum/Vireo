import XCTest
@testable import Vireo

/// The FoundationModels guardrail bug (field find 2026-07-19): "An unsupported
/// language or locale was used" — a thrown model-side DECLINE — was recorded as
/// if it were a verdict, and the activity popover fabricated a confident
/// `{"spam": false}` around the error text. These tests pin the fix end to end:
///
///  - a provider `LLMAbstainError` → an "abstain" activity entry (a skip),
///    never a verdict and never a retryable "error";
///  - an abstain fires `onAbstain` (the reviewed-without-verdict watermark) and
///    NEVER `onVerdict` (nothing may write llm-spam/llm-ham for it);
///  - an abstain teaches nothing and never heals into a verdict;
///  - a nil vote falls through the classifier pipeline so later layers decide;
///  - the response popover never dresses a non-verdict up as model JSON.
@MainActor
final class LLMAbstainTests: XCTestCase {

    private var tempSupport: URL!

    override func setUp() {
        super.setUp()
        tempSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("llm-abstain-\(UUID().uuidString)")
        BundledTools.supportDirectoryOverride = tempSupport
    }

    override func tearDown() {
        BundledTools.supportDirectoryOverride = nil
        if let tempSupport { try? FileManager.default.removeItem(at: tempSupport) }
        super.tearDown()
    }

    // MARK: - Seams

    /// A chat backend that always throws — the seam the Apple provider's
    /// guardrail/infra failures come through (`LLMChatting`).
    private struct ThrowingChat: LLMChatting {
        let error: Error
        var model: String { "test-model" }
        var service: String { "Apple Intelligence" }
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            throw error
        }
        func test() async throws -> Int { 1 }
    }

    /// Records which callbacks the classifier fired (Sendable across the seams).
    private actor Callbacks {
        var verdicts: [(mid: String, spam: Bool)] = []
        var abstains: [String] = []
        func verdict(_ mid: String, _ spam: Bool) { verdicts.append((mid, spam)) }
        func abstain(_ mid: String) { abstains.append(mid) }
    }

    private func writeMessage(messageID: String = "abstain-test@vireo.test") throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("vireo-abstain-\(UUID().uuidString).eml")
        let eml = """
        From: Sender <sender@example.com>
        Subject: Ordinary mail with a foreign snippet
        Message-ID: <\(messageID)>
        Date: Mon, 1 Jan 2026 00:00:00 +0000

        Body text.
        """
        try eml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func classifier(_ log: LLMActivityLog, error: Error, mode: AssistantMode,
                            callbacks: Callbacks) -> LLMClassifier {
        LLMClassifier(client: ThrowingChat(error: error), log: log, mode: mode,
                      onVerdict: { mid, spam in await callbacks.verdict(mid, spam) },
                      onAbstain: { mid in await callbacks.abstain(mid) })
    }

    // MARK: - Error → abstain mapping (the required fix)

    func test_guardrailDecline_recordsAbstain_notAVerdict() async throws {
        let log = LLMActivityLog()
        let callbacks = Callbacks()
        let decline = LLMAbstainError(why: "unsupported language",
                                      detail: "An unsupported language or locale was used")
        let file = try writeMessage()
        let c = classifier(log, error: decline, mode: .fullAuto, callbacks: callbacks)

        let verdict = await c.classify(file: file)

        // Even in Full auto, an abstain returns NO vote to the caller.
        XCTAssertNil(verdict)
        let entry = try XCTUnwrap(log.byMessage["abstain-test@vireo.test"])
        XCTAssertEqual(entry.verdict, "abstain")
        XCTAssertNil(entry.confidence, "an abstain must not look confident")
        XCTAssertEqual(entry.applied, false)
        // The activity row reads as a skip, naming the engine and the cause —
        // and says the other filters still ran.
        XCTAssertEqual(entry.reason,
                       "Apple Intelligence couldn't process this message (unsupported language) — other filters applied")
        // The provider's full error text is preserved as the diagnostic.
        XCTAssertEqual(entry.raw, "An unsupported language or locale was used")
    }

    func test_abstain_firesOnAbstain_neverOnVerdict() async throws {
        let log = LLMActivityLog()
        let callbacks = Callbacks()
        let file = try writeMessage()
        let c = classifier(log, error: LLMAbstainError(why: "content guardrail", detail: "guardrail"),
                           mode: .fullAuto, callbacks: callbacks)

        _ = await c.classify(file: file)

        let verdicts = await callbacks.verdicts
        let abstains = await callbacks.abstains
        XCTAssertTrue(verdicts.isEmpty,
                      "an abstain must never reach onVerdict — that's the llm-spam/llm-ham tag writer")
        XCTAssertEqual(abstains, ["abstain-test@vireo.test"],
                       "the abstain watermark (llm-reviewed only) rides onAbstain")
    }

    func test_infrastructureError_staysARetryableError() async throws {
        let log = LLMActivityLog()
        let callbacks = Callbacks()
        let file = try writeMessage()
        let c = classifier(log, error: URLError(.timedOut), mode: .fullAuto, callbacks: callbacks)

        let verdict = await c.classify(file: file)

        XCTAssertNil(verdict)
        let entry = try XCTUnwrap(log.byMessage["abstain-test@vireo.test"])
        XCTAssertEqual(entry.verdict, "error", "a transient failure keeps the Retry machinery")
        let verdicts = await callbacks.verdicts
        let abstains = await callbacks.abstains
        XCTAssertTrue(verdicts.isEmpty)
        XCTAssertTrue(abstains.isEmpty, "an infra error is not an abstain — it must stay requeueable")
    }

    // MARK: - Abstain never trains, never heals, never persists as a decision

    func test_abstainIsNotATeachableVerdict() {
        // reconcileAssistant only fabricates a correction from a REAL decision
        // the user contradicted — an abstain (or error/trusted/summary) decided
        // nothing, so there is nothing to teach.
        XCTAssertTrue(AppState.teachableVerdict("spam"))
        XCTAssertTrue(AppState.teachableVerdict("ham"))
        XCTAssertFalse(AppState.teachableVerdict("abstain"))
        XCTAssertFalse(AppState.teachableVerdict("error"))
        XCTAssertFalse(AppState.teachableVerdict("trusted"))
        XCTAssertFalse(AppState.teachableVerdict("summary"))
    }

    func test_abstainNeverHealsIntoAVerdict() {
        // The persisted-verdict watermark must not re-tag an abstain as a
        // decision after a maildir tag wipe — it re-reviews instead.
        let entry = LLMActivity(date: Date(), from: "a@b.com", subject: "s",
                                messageID: "m@x", model: "apple-intelligence",
                                verdict: "abstain", confidence: nil, category: nil,
                                reason: "skip", latencyMs: 1, applied: false)
        XCTAssertNil(AppState.persistedVerdict(entry))
    }

    func test_userDecisionOverridesAnAbstain() {
        // The user can still rule on an abstained message; their word replaces
        // the skip and becomes inviolable.
        let log = LLMActivityLog()
        log.record(LLMActivity(date: Date(), from: "a@b.com", subject: "s",
                               messageID: "m@x", model: "apple-intelligence",
                               verdict: "abstain", confidence: nil, category: nil,
                               reason: "skip", latencyMs: 1, applied: false))
        log.setUserDecision(messageID: "m@x", spam: true)
        XCTAssertEqual(log.byMessage["m@x"]?.verdict, "spam")
        XCTAssertEqual(log.byMessage["m@x"]?.userDecided, true)
    }

    // MARK: - Abstain falls through the pipeline

    private struct SilentClassifier: SpamClassifier {
        let name = "abstaining-llm"
        func classify(file: String) async -> SpamVerdict? { nil }   // no opinion
        func train(files: [String], asSpam: Bool) async {}
    }
    private struct SpamVoter: SpamClassifier {
        let name = "later-layer"
        func classify(file: String) async -> SpamVerdict? {
            SpamVerdict(label: .spam, score: 0.97, source: name, reason: "caught it")
        }
        func train(files: [String], asSpam: Bool) async {}
    }

    func test_nilVote_letsLaterClassifiersDecide() async {
        // The SpamClassifier contract an abstain leans on: nil = "no opinion",
        // and the fan-out keeps consulting later layers (rules/bogofilter).
        let filter = SpamFilter(classifiers: [SilentClassifier(), SpamVoter()])
        let verdict = await filter.classify(file: "/nonexistent")
        XCTAssertEqual(verdict?.source, "later-layer")
        XCTAssertEqual(verdict?.isSpam, true)
    }

    // MARK: - The popover never fabricates a verdict (the reported symptom)

    private func entry(verdict: String, reason: String?, raw: String? = nil,
                       confidence: Double? = nil) -> LLMActivity {
        var e = LLMActivity(date: Date(), from: "a@b.com", subject: "s",
                            messageID: "m@x", model: "apple-intelligence",
                            verdict: verdict, confidence: confidence, category: nil,
                            reason: reason, latencyMs: 1, applied: false)
        e.raw = raw
        return e
    }

    func test_responseDisplay_errorWithoutRaw_isNotDressedAsAVerdict() {
        // THE reported symptom: an error entry with no raw rendered as
        // {"reason": "An unsupported language or locale was used", "spam": false}.
        let text = entry(verdict: "error",
                         reason: "An unsupported language or locale was used").responseDisplayText
        XCTAssertFalse(text.contains("\"spam\""), "must not fabricate model JSON: \(text)")
        XCTAssertTrue(text.contains("no model response"))
        XCTAssertTrue(text.contains("An unsupported language or locale was used"))
    }

    func test_responseDisplay_abstainShowsTheDiagnostic() {
        let text = entry(verdict: "abstain",
                         reason: "Apple Intelligence couldn't process this message (unsupported language) — other filters applied",
                         raw: "An unsupported language or locale was used").responseDisplayText
        XCTAssertEqual(text, "An unsupported language or locale was used")
    }

    func test_responseDisplay_realVerdictWithoutRaw_stillSynthesizes() {
        // Pre-raw-capture REAL verdicts keep the labeled synthesis (and the
        // re-scan hint) — that behavior was correct and stays.
        let text = entry(verdict: "ham", reason: "subscribed newsletter",
                         confidence: 0.2).responseDisplayText
        XCTAssertTrue(text.contains("\"spam\" : false"))
        XCTAssertTrue(text.contains("no raw response stored — re-scan to capture"))
    }

    func test_responseDisplay_storedRawWinsAndPrettyPrints() {
        let text = entry(verdict: "spam", reason: "fake invoice",
                         raw: #"{"spam":true,"confidence":0.9}"#).responseDisplayText
        XCTAssertTrue(text.contains("\"spam\" : true"))
        XCTAssertFalse(text.contains("re-scan"))
    }

    // MARK: - Activity feed rendering

    func test_verdictKind_abstainIsASkip_notAnError() {
        let kind = VerdictKind.from(verdict: "abstain", applied: nil, trusted: false)
        XCTAssertEqual(kind, .abstain)
        XCTAssertNotEqual(kind, .error)
        XCTAssertEqual(kind.badge.label, "Skipped")
    }

    func test_verdictKind_trustedStillSupersedesAnAbstain() {
        XCTAssertEqual(VerdictKind.from(verdict: "abstain", applied: nil, trusted: true), .trusted)
    }

    func test_listBadge_abstainPaintsNoPill() {
        // The message list must not imply a decision for an abstained message —
        // no pill at all (same as mail the assistant never saw).
        let a = LLMActivity(date: Date(), from: "a@b.com", subject: "s", model: "test",
                            verdict: "abstain", confidence: nil, category: nil,
                            reason: "skip", latencyMs: 1, applied: false)
        XCTAssertNil(AssistantBadge(a))
    }
}
