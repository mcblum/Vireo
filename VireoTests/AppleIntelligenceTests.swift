import XCTest
@testable import Vireo
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The Apple Intelligence backend's pure parts — config migration and the
/// JSON-Schema → DynamicGenerationSchema mapping. The live model itself isn't
/// unit-testable (needs Apple Intelligence enabled on the runner); the mapping
/// is where the correctness risk lives, and `GenerationSchema(root:dependencies:)`
/// validates the whole tree at construction, so "it builds" is a real assertion.
final class AppleIntelligenceTests: XCTestCase {

    // MARK: - Config

    /// Pre-backend configs (every install before this feature) must decode as
    /// `.api` with their Ollama setup untouched.
    func test_legacyConfig_decodesAsAPIBackend() throws {
        let json = #"{"enabled": true, "baseURL": "https://ollama.example.com", "model": "qwen2.5:7b-instruct"}"#
        let cfg = try JSONDecoder().decode(LLMConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.backend, .api)
        XCTAssertEqual(cfg.baseURL, "https://ollama.example.com")
        XCTAssertTrue(cfg.isConfigured)
    }

    /// On-device needs no endpoint: enabled + appleIntelligence is configured
    /// with an empty base URL (the old dormancy gate keyed on the URL).
    func test_appleIntelligenceBackend_isConfiguredWithoutURL() throws {
        var cfg = LLMConfig()
        cfg.enabled = true
        cfg.backend = .appleIntelligence
        XCTAssertTrue(cfg.isConfigured)
        cfg.backend = .api
        XCTAssertFalse(cfg.isConfigured, "the API backend still requires a URL")
        // Round-trips.
        cfg.backend = .appleIntelligence
        let decoded = try JSONDecoder().decode(LLMConfig.self, from: JSONEncoder().encode(cfg))
        XCTAssertEqual(decoded.backend, .appleIntelligence)
    }

    // MARK: - Schema mapping

    #if canImport(FoundationModels)
    /// FoundationModels is macOS 26+. XCTest invokes `@available` methods
    /// regardless of the running OS, so without an explicit skip these crash the
    /// test host on older macOS (e.g. the Sequoia CI runner). Skip there; they run
    /// for real on macOS 26 (local dev, or a Tahoe runner).
    private func skipUnlessMacOS26() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("FoundationModels requires macOS 26")
        }
    }

    /// The classifier's verdict schema — objects, booleans, numbers, strings,
    /// required lists — must map and validate.
    @available(macOS 26.0, *)
    func test_schemaMapping_verdictShape() throws {
        try skipUnlessMacOS26()
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "spam": ["type": "boolean"],
                "confidence": ["type": "number"],
                "category": ["type": "string"],
                "reason": ["type": "string"],
            ],
            "required": ["spam", "confidence", "category", "reason"],
        ]
        let root = try AppleIntelligenceClient.dynamicSchema(name: "verdict", json: schema)
        XCTAssertNoThrow(try GenerationSchema(root: root, dependencies: []))
    }

    /// A workflow-llm-style schema: enum choice fields (the move-routing
    /// guard's oneOf) and integers.
    @available(macOS 26.0, *)
    func test_schemaMapping_enumAndArray() throws {
        try skipUnlessMacOS26()
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "folder": ["type": "string", "enum": ["Receipts", "School", "Archive"]],
                "count": ["type": "integer"],
                "tags": ["type": "array", "items": ["type": "string"]],
            ],
            "required": ["folder"],
        ]
        let root = try AppleIntelligenceClient.dynamicSchema(name: "response", json: schema)
        XCTAssertNoThrow(try GenerationSchema(root: root, dependencies: []))
    }

    /// Unsupported shapes fail loudly, never silently degrade.
    @available(macOS 26.0, *)
    func test_schemaMapping_rejectsUnknownType() throws {
        try skipUnlessMacOS26()
        XCTAssertThrowsError(try AppleIntelligenceClient.dynamicSchema(
            name: "bad", json: ["type": "object", "properties": ["x": ["type": "widget"]]]))
    }

    // MARK: - Error normalization (guardrail bug, 2026-07-19)

    /// Content-determined declines — the guardrail's "An unsupported language or
    /// locale was used", a safety violation, a refusal — must surface as
    /// `LLMAbstainError` so the classifier ABSTAINS (skip; other filters apply)
    /// instead of logging a bogus verdict or a forever-retrying error.
    @available(macOS 26.0, *)
    func test_normalize_contentDeclinesBecomeAbstains() throws {
        try skipUnlessMacOS26()
        let ctx = LanguageModelSession.GenerationError.Context(debugDescription: "test")
        let language = AppleIntelligenceClient.normalize(.unsupportedLanguageOrLocale(ctx))
        XCTAssertEqual((language as? LLMAbstainError)?.why, "unsupported language")
        // The provider's own error text rides along as the diagnostic detail.
        XCTAssertEqual((language as? LLMAbstainError)?.detail,
                       LanguageModelSession.GenerationError.unsupportedLanguageOrLocale(ctx).errorDescription)

        let guardrail = AppleIntelligenceClient.normalize(.guardrailViolation(ctx))
        XCTAssertEqual((guardrail as? LLMAbstainError)?.why, "content guardrail")

        let refusal = AppleIntelligenceClient.normalize(
            .refusal(.init(transcriptEntries: []), ctx))
        XCTAssertEqual((refusal as? LLMAbstainError)?.why, "the model declined")

        let tooLong = AppleIntelligenceClient.normalize(.exceededContextWindowSize(ctx))
        XCTAssertEqual((tooLong as? LLMAbstainError)?.why, "message too long")
    }

    /// Environmental failures stay plain errors — the existing transient
    /// machinery (llm-error + Retry + the once-per-launch requeue) handles them,
    /// and an abstain here would silently rob the message of a verdict forever.
    @available(macOS 26.0, *)
    func test_normalize_environmentalFailuresStayErrors() throws {
        try skipUnlessMacOS26()
        let ctx = LanguageModelSession.GenerationError.Context(debugDescription: "test")
        for error: LanguageModelSession.GenerationError in
            [.rateLimited(ctx), .concurrentRequests(ctx), .assetsUnavailable(ctx), .decodingFailure(ctx)] {
            let out = AppleIntelligenceClient.normalize(error)
            XCTAssertFalse(out is LLMAbstainError, "\(error) must stay a retryable error")
        }
    }
    #endif
}
