import XCTest
@testable import Vireo

/// End-to-end MODEL eval: runs the labeled Flock corpus through a live model and asserts
/// classification accuracy clears a ship bar. This is a scored benchmark, not a
/// deterministic unit test — so it is OPT-IN and never runs in the normal suite:
///
///   TEST_RUNNER_VIREO_FLOCK_EVAL=1 \
///   xcodebuild test -project Vireo.xcodeproj -scheme Vireo -derivedDataPath build/dd \
///     -only-testing:VireoTests/FlockClassificationEvalTests
///
/// Target is **Apple Intelligence** — the on-device backend every macOS-26 user gets with
/// zero setup, so its accuracy is the realistic baseline. It needs macOS 26 + Apple
/// Intelligence enabled; it XCTSkips cleanly otherwise (incl. the Sequoia CI runner), so it
/// only produces a number where the model is actually live (local dev, or a Tahoe runner).
/// The ship bar is `VIREO_FLOCK_EVAL_MIN` (default 0.80).
final class FlockClassificationEvalTests: XCTestCase {

    private var enabled: Bool { ProcessInfo.processInfo.environment["VIREO_FLOCK_EVAL"] == "1" }
    private var threshold: Double {
        Double(ProcessInfo.processInfo.environment["VIREO_FLOCK_EVAL_MIN"] ?? "") ?? 0.80
    }

    @MainActor
    func test_appleIntelligence_flockAccuracyMeetsShipBar() async throws {
        try XCTSkipUnless(enabled, "opt-in model eval — set TEST_RUNNER_VIREO_FLOCK_EVAL=1")
        let availability = AppleIntelligenceAvailability.probe()
        try XCTSkipUnless(availability == .available, "Apple Intelligence unavailable — \(availability.explanation)")
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { throw XCTSkip("Apple Intelligence needs macOS 26") }
        let cases = FlockEvalCorpus.bundled()
        try XCTSkipUnless(!cases.isEmpty, "flock-eval-corpus.json not bundled in the app")

        // Isolated throwaway store — the eval must never touch the real llm-verdicts.json.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("flock-eval-\(UUID().uuidString).json")
        let classifier = LLMClassifier(client: AppleIntelligenceClient(), log: LLMActivityLog(url: tmp))

        let result = await FlockEvalRunner.run(cases, using: classifier)
        print("\n===== Flock classification eval · Apple Intelligence =====\n"
              + result.report(threshold: threshold))

        XCTAssertGreaterThanOrEqual(
            result.accuracy, threshold,
            "Apple Intelligence Flock accuracy \(Int((result.accuracy * 100).rounded()))% is below the "
            + "\(Int(threshold * 100))% ship bar — see the per-kind report above for where it slips.")
        #else
        throw XCTSkip("FoundationModels not available in this SDK build")
        #endif
    }

    /// Same corpus + scoring against an **Ollama** backend, for a head-to-head with the
    /// on-device default. Point it at a server via env: `VIREO_FLOCK_EVAL_OLLAMA_URL`
    /// (required) and `VIREO_FLOCK_EVAL_OLLAMA_MODEL` (default `qwen2.5:7b-instruct`).
    @MainActor
    func test_ollama_flockAccuracyMeetsShipBar() async throws {
        try XCTSkipUnless(enabled, "opt-in model eval — set TEST_RUNNER_VIREO_FLOCK_EVAL=1")
        let env = ProcessInfo.processInfo.environment
        guard let url = env["VIREO_FLOCK_EVAL_OLLAMA_URL"], !url.isEmpty else {
            throw XCTSkip("set TEST_RUNNER_VIREO_FLOCK_EVAL_OLLAMA_URL (+ _MODEL) to eval an Ollama backend")
        }
        let model = env["VIREO_FLOCK_EVAL_OLLAMA_MODEL"] ?? "qwen2.5:7b-instruct"
        let cases = FlockEvalCorpus.bundled()
        try XCTSkipUnless(!cases.isEmpty, "flock-eval-corpus.json not bundled in the app")

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("flock-eval-\(UUID().uuidString).json")
        let classifier = LLMClassifier(client: LLMClient(baseURL: url, model: model),
                                       log: LLMActivityLog(url: tmp))

        let result = await FlockEvalRunner.run(cases, using: classifier)
        print("\n===== Flock classification eval · Ollama (\(model)) =====\n"
              + result.report(threshold: threshold))

        XCTAssertGreaterThanOrEqual(
            result.accuracy, threshold,
            "Ollama (\(model)) Flock accuracy \(Int((result.accuracy * 100).rounded()))% is below the "
            + "\(Int(threshold * 100))% ship bar — see the per-kind report above.")
    }
}
