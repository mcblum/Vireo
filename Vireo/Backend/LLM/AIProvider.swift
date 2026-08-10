import Foundation

/// A configured AI engine the assistant's tasks can be pointed at: the
/// on-device model, an Ollama box, any OpenAI-compatible endpoint (OpenAI,
/// Groq, Mistral, LM Studio…), or the Claude API. Providers are named and
/// listed in Settings ▸ Assistant ▸ AI Providers; each AI task (detection,
/// summaries, compose) can use the default provider or override to a
/// specific one (`LLMConfig` holds the assignments).
///
/// API keys are NOT stored here — config.json carries no secrets (the
/// LLMConfig rule). Keys live in the macOS Keychain under the provider's id
/// (`AIProviderKeyStore`), so an exported or synced config never leaks one.
enum AIProviderKind: String, Codable, CaseIterable, Identifiable {
    case appleIntelligence   // on-device, FoundationModels
    case ollama              // Ollama-native /api/chat
    case openAICompatible    // /v1/chat/completions (OpenAI, Groq, Mistral, LM Studio…)
    case anthropic           // Claude API /v1/messages

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appleIntelligence: return "Apple Intelligence (on-device)"
        case .ollama: return "Ollama"
        case .openAICompatible: return "OpenAI-compatible API"
        case .anthropic: return "Claude (Anthropic)"
        }
    }

    /// Whether the kind takes an endpoint URL the user must supply.
    /// Anthropic has a fixed public endpoint (overridable for proxies);
    /// on-device has none.
    var needsBaseURL: Bool { self == .ollama || self == .openAICompatible }
    /// Whether the kind authenticates with an API key.
    var usesAPIKey: Bool { self == .openAICompatible || self == .anthropic }

    /// Sensible starting model when the user adds a provider of this kind.
    var defaultModel: String {
        switch self {
        case .appleIntelligence: return ""
        case .ollama: return "qwen2.5:7b-instruct"
        case .openAICompatible: return ""
        case .anthropic: return "claude-opus-5"
        }
    }

    /// Pre-filled endpoint for kinds with a fixed public API (the field stays
    /// editable for proxy setups); empty where the URL is genuinely the
    /// user's to know.
    var defaultBaseURL: String {
        self == .anthropic ? AnthropicChatClient.defaultBaseURL : ""
    }
}

struct AIProvider: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    /// User-facing label ("Work Claude", "Big Ollama") — what the per-task
    /// pickers show.
    var name: String = ""
    var kind: AIProviderKind = .ollama
    /// Endpoint origin for URL-based kinds. Empty for on-device; empty for
    /// Anthropic means the public API (`AnthropicChatClient.defaultBaseURL`).
    var baseURL: String = ""
    var model: String = ""

    /// Whether this provider has what it needs to take a call. API keys are
    /// deliberately NOT part of this check — key presence requires a Keychain
    /// read, and a missing key should surface as a clear call-time error, not
    /// as a silently hidden feature.
    var isReady: Bool {
        switch kind {
        case .appleIntelligence: return true
        case .ollama, .openAICompatible:
            return !baseURL.trimmingCharacters(in: .whitespaces).isEmpty
        case .anthropic: return true
        }
    }

    var displayName: String {
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return kind.title
    }
}

/// Keychain home for provider API keys — one entry per provider id, service
/// shared with the app's other secrets. Deleting a provider must delete its
/// key (Settings does this) so orphaned secrets don't accumulate.
enum AIProviderKeyStore {
    static let service = "Vireo"
    static func account(_ id: UUID) -> String { "ai-provider-\(id.uuidString)" }

    static func read(_ id: UUID) -> String? {
        (try? Keychain.get(account: account(id), service: service)) ?? nil
    }

    static func write(_ key: String, for id: UUID) {
        let trimmed = key.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { delete(id); return }
        try? Keychain.set(trimmed, account: account(id), service: service)
    }

    static func delete(_ id: UUID) {
        Keychain.delete(account: account(id), service: service)
    }
}
