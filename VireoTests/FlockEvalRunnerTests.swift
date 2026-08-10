import XCTest
@testable import Vireo

/// Offline unit tests for the Flock eval *runner* — its scoring loop and the live
/// progress callback that drives the in-app "Test my model" counter. A fake engine
/// keeps these deterministic and fast, so they run in the normal suite; the real
/// model-accuracy benchmark stays opt-in in `FlockClassificationEvalTests`.
final class FlockEvalRunnerTests: XCTestCase {

    /// A fake engine that always returns one fixed kind, so scoring is deterministic
    /// and offline. Security-signal cases never reach it (`evaluateKind` resolves those
    /// deterministically), so the corpus below deliberately avoids auth phrasing.
    private struct FixedKindChat: LLMChatting {
        let kind: String
        func chat(system: String, user: String, jsonFormat: Bool,
                  schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
            #"{"kind": "\#(kind)", "spam": false, "confidence": 0.9, "reason": "fixed"}"#
        }
    }

    private func corpus() -> [FlockEvalCase] {
        [
            FlockEvalCase(from: "a@x.com", subject: "Lunch Friday?", body: "Want to grab lunch?", expected: "personal"),
            FlockEvalCase(from: "b@x.com", subject: "Team sync", body: "Proposing Thursday 2pm.", expected: "calendar"),
            FlockEvalCase(from: "c@x.com", subject: "Your order", body: "Order total: $10.00.", expected: "receipt"),
        ]
    }

    private func throwawayLog() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("flock-runner-\(UUID().uuidString).json")
    }

    @MainActor
    func test_run_scoresTotalCorrectAndPerKind() async {
        let cases = corpus()
        // The fake labels everything "personal" — only the personal case is right.
        let classifier = LLMClassifier(client: FixedKindChat(kind: "personal"),
                                       log: LLMActivityLog(url: throwawayLog()))
        let r = await FlockEvalRunner.run(cases, using: classifier)

        XCTAssertEqual(r.total, 3)
        XCTAssertEqual(r.correct, 1)
        XCTAssertEqual(r.perKind[.personal]?.correct, 1)
        XCTAssertEqual(r.perKind[.personal]?.total, 1)
        XCTAssertEqual(r.perKind[.receipt]?.correct, 0)
        XCTAssertEqual(r.misses.count, 2, "calendar + receipt cases both mis-sorted to personal")
    }

    @MainActor
    func test_run_firesProgressOncePerCaseInOrder() async {
        let cases = corpus()
        let classifier = LLMClassifier(client: FixedKindChat(kind: "personal"),
                                       log: LLMActivityLog(url: throwawayLog()))
        var ticks: [Int] = []
        let r = await FlockEvalRunner.run(cases, using: classifier) { done, total in
            ticks.append(done)
            XCTAssertEqual(total, cases.count, "total reported to progress must be the corpus size")
        }
        XCTAssertEqual(ticks, [1, 2, 3], "progress fires exactly once per case, monotonically")
        XCTAssertEqual(ticks.last, r.total, "final progress tick equals the scored total")
    }

    /// A perfect model scores 100% and produces no misses — the "up to the task" path.
    @MainActor
    func test_run_perfectModelMeetsBar() async {
        // Each case's expected kind, echoed back — a stand-in for a perfect classifier.
        // (Runs each case through a fake tuned to that case's own label.)
        var correctCount = 0
        for c in corpus() {
            let classifier = LLMClassifier(client: FixedKindChat(kind: c.expected),
                                           log: LLMActivityLog(url: throwawayLog()))
            let r = await FlockEvalRunner.run([c], using: classifier)
            correctCount += r.correct
            XCTAssertTrue(r.meetsBar(0.80), "\(c.expected) case should score 1/1")
            XCTAssertTrue(r.misses.isEmpty)
        }
        XCTAssertEqual(correctCount, 3)
    }

    /// The persisted self-test record survives a JSON round-trip intact — this is
    /// what backs "reopen Settings and the last result is still there".
    @MainActor
    func test_selfTestRecord_roundTripsThroughCodable() async {
        let cases = corpus()
        let classifier = LLMClassifier(client: FixedKindChat(kind: "personal"),
                                       log: LLMActivityLog(url: throwawayLog()))
        let result = await FlockEvalRunner.run(cases, using: classifier)
        let date = Date(timeIntervalSince1970: 1_785_000_000)
        let rec = FlockSelfTestRecord(result: result, backend: "Test · fake", date: date)

        let data = try! JSONEncoder().encode(rec)
        let back = try! JSONDecoder().decode(FlockSelfTestRecord.self, from: data)

        XCTAssertEqual(back, rec)
        XCTAssertEqual(back.total, 3)
        XCTAssertEqual(back.correct, 1)
        XCTAssertEqual(back.score(for: .personal)?.correct, 1)
        XCTAssertEqual(back.score(for: .receipt)?.correct, 0)
        XCTAssertEqual(back.backend, "Test · fake")
        XCTAssertEqual(back.accuracy, 1.0 / 3.0, accuracy: 0.0001)
    }
}
