import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Whether Apple Intelligence can serve as the assistant's engine on this
/// machine — and if not, WHY, because the Settings UI treats the reasons
/// differently: an ineligible chipset disables the option outright, while
/// "the user just hasn't switched it on" gets a button into System Settings.
enum AppleIntelligenceAvailability: Equatable {
    case available
    case deviceNotEligible      // Intel / pre-Apple-Intelligence hardware
    case notEnabled             // eligible, but off in System Settings
    case modelNotReady          // enabled; model still downloading
    case osTooOld               // pre-macOS 26 — no FoundationModels at all

    static func probe() -> AppleIntelligenceAvailability {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return .osTooOld }
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(.deviceNotEligible): return .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled): return .notEnabled
        case .unavailable(.modelNotReady): return .modelNotReady
        case .unavailable: return .deviceNotEligible
        }
        #else
        return .osTooOld
        #endif
    }

    /// Settings-facing one-liner for the current state.
    var explanation: String {
        switch self {
        case .available: return "On-device. Mail content never leaves this Mac."
        case .deviceNotEligible: return "This Mac's hardware doesn't support Apple Intelligence."
        case .notEnabled: return "Apple Intelligence is turned off in System Settings."
        case .modelNotReady: return "Apple Intelligence is still downloading its model — try again shortly."
        case .osTooOld: return "Requires macOS 26 or later."
        }
    }
}

#if canImport(FoundationModels)
/// The assistant's on-device engine: Apple Intelligence via the FoundationModels
/// framework. Speaks the same `LLMChatting` contract as the Ollama client, so
/// every pass — spam classification, trusted-sender metadata, summaries, the
/// workflow `llm` action — runs unchanged against it. Structured output maps
/// our runtime JSON Schemas onto `DynamicGenerationSchema` (guided generation:
/// the model cannot produce anything outside the schema, which is strictly
/// stronger than Ollama's `format` constraint).
@available(macOS 26.0, *)
struct AppleIntelligenceClient: LLMChatting, Sendable {
    var model: String { "apple-intelligence" }
    var service: String { "Apple Intelligence" }

    enum AIError: LocalizedError {
        case unavailable(AppleIntelligenceAvailability)
        case unsupportedSchema(String)
        var errorDescription: String? {
            switch self {
            case .unavailable(let a): return a.explanation
            case .unsupportedSchema(let what): return "Schema shape not supported on-device: \(what)"
            }
        }
    }

    func chat(system: String, user: String, jsonFormat: Bool,
              schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
        guard AppleIntelligenceAvailability.probe() == .available else {
            throw AIError.unavailable(AppleIntelligenceAvailability.probe())
        }
        // A fresh session per call: our passes are single-turn (no dialogue
        // state), and per-message prompts must not bleed into each other.
        let session = LanguageModelSession(instructions: system)
        if let schema {
            let root = try Self.dynamicSchema(name: "response", json: schema)
            let generation = try GenerationSchema(root: root, dependencies: [])
            let response = try await session.respond(to: user, schema: generation)
            return response.content.jsonString
        }
        let response = try await session.respond(to: user)
        return response.content
    }

    /// "Connectivity" check for parity with the Ollama client: on-device has no
    /// server, so this is an availability probe. Returns 1 (one model).
    func test() async throws -> Int {
        let state = AppleIntelligenceAvailability.probe()
        guard state == .available else { throw AIError.unavailable(state) }
        return 1
    }

    // MARK: - JSON Schema → DynamicGenerationSchema

    /// Maps the subset of JSON Schema our prompts use (objects with typed
    /// properties + required lists, string enums, scalars, arrays) onto the
    /// FoundationModels schema tree. Static + internal so tests can pin the
    /// mapping without a model call.
    static func dynamicSchema(name: String, json: [String: Any]) throws -> DynamicGenerationSchema {
        // String enum — with or without an explicit type key.
        if let choices = json["enum"] as? [String] {
            return DynamicGenerationSchema(name: name, description: json["description"] as? String,
                                           anyOf: choices)
        }
        let type = json["type"] as? String ?? "object"
        switch type {
        case "object":
            let properties = json["properties"] as? [String: [String: Any]] ?? [:]
            let required = Set(json["required"] as? [String] ?? [])
            // Sorted for determinism — property order shapes the model's output order.
            let props = try properties.sorted { $0.key < $1.key }.map { key, sub in
                DynamicGenerationSchema.Property(name: key,
                                                 description: sub["description"] as? String,
                                                 schema: try dynamicSchema(name: key, json: sub),
                                                 isOptional: !required.contains(key))
            }
            return DynamicGenerationSchema(name: name, description: json["description"] as? String,
                                           properties: props)
        case "string":  return DynamicGenerationSchema(type: String.self)
        case "boolean": return DynamicGenerationSchema(type: Bool.self)
        case "integer": return DynamicGenerationSchema(type: Int.self)
        case "number":  return DynamicGenerationSchema(type: Double.self)
        case "array":
            guard let items = json["items"] as? [String: Any] else {
                throw AIError.unsupportedSchema("array without items")
            }
            return DynamicGenerationSchema(arrayOf: try dynamicSchema(name: name + "Item", json: items))
        default:
            throw AIError.unsupportedSchema("type \(type)")
        }
    }
}
#endif
