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
    /// The classifier's verdict schema — objects, booleans, numbers, strings,
    /// required lists — must map and validate.
    @available(macOS 26.0, *)
    func test_schemaMapping_verdictShape() throws {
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
    func test_schemaMapping_rejectsUnknownType() {
        XCTAssertThrowsError(try AppleIntelligenceClient.dynamicSchema(
            name: "bad", json: ["type": "object", "properties": ["x": ["type": "widget"]]]))
    }
    #endif
}
