import XCTest
@testable import Vireo

/// AI Providers: task→provider resolution and its built-in-engine fallback,
/// the two new clients' request/response shapes (pure builders — no network),
/// the Anthropic refusal→abstain mapping, and config round-trips. Keychain is
/// deliberately untouched: clients take keys as plain parameters.
final class AIProviderTests: XCTestCase {

    private func ollamaProvider(name: String = "Big Ollama") -> AIProvider {
        var p = AIProvider()
        p.name = name
        p.kind = .ollama
        p.baseURL = "http://big.local:11434"
        p.model = "qwen3:32b"
        return p
    }

    private func baseConfig() -> LLMConfig {
        var c = LLMConfig()
        c.enabled = true
        c.baseURL = "http://ollama.local:11434"
        c.model = "small"
        return c
    }

    // MARK: - Resolution

    func testNoProvidersFallsBackToBuiltInEngine() {
        var c = baseConfig()
        c.providers = []   // a cleared roster must not strand the assistant
        XCTAssertEqual((c.makeClient() as? LLMClient)?.model, "small")
        XCTAssertEqual((c.makeClient() as? LLMClient)?.baseURL, "http://ollama.local:11434")
    }

    // MARK: - Legacy-engine migration

    func testFreshConfigAlwaysListsAppleIntelligence() {
        let c = LLMConfig()
        XCTAssertEqual(c.providers.map(\.kind), [.appleIntelligence])
        // No engine was ever chosen — the default stays unset so a fresh
        // config remains dormant even when the toggle is flipped on.
        XCTAssertNil(c.defaultProviderID)
    }

    func testLegacyAPIEngineMigratesToServerDefault() throws {
        let json = #"{"enabled":true,"baseURL":"http://x:11434","model":"m"}"#
        let c = try JSONDecoder().decode(LLMConfig.self, from: Data(json.utf8))
        XCTAssertEqual(c.providers.map(\.kind), [.appleIntelligence, .ollama])
        XCTAssertEqual(c.defaultProviderID, LLMConfig.migratedServerProviderID)
        XCTAssertEqual((c.makeClient() as? LLMClient)?.model, "m")
        XCTAssertTrue(c.isConfigured)
    }

    func testLegacyAppleEngineMigratesToAppleDefault() throws {
        let json = #"{"enabled":true,"backend":"appleIntelligence","baseURL":"http://x:11434","model":"m"}"#
        let c = try JSONDecoder().decode(LLMConfig.self, from: Data(json.utf8))
        XCTAssertEqual(c.defaultProviderID, LLMConfig.migratedAppleProviderID)
        // The old server rides along as a listed (non-default) provider.
        XCTAssertTrue(c.providers.contains { $0.kind == .ollama && $0.baseURL == "http://x:11434" })
    }

    func testLegacyDormantConfigStaysDormantAfterMigration() throws {
        let json = #"{"enabled":true,"baseURL":"","model":"m"}"#
        let c = try JSONDecoder().decode(LLMConfig.self, from: Data(json.utf8))
        XCTAssertNil(c.defaultProviderID)
        XCTAssertFalse(c.isConfigured)
    }

    func testLegacySummaryModelBecomesItsOwnProvider() throws {
        let json = #"{"enabled":true,"baseURL":"http://x:11434","model":"m","summaries":true,"summaryModel":"tiny"}"#
        let c = try JSONDecoder().decode(LLMConfig.self, from: Data(json.utf8))
        XCTAssertEqual(c.summaryProviderID, LLMConfig.migratedSummaryProviderID)
        XCTAssertEqual((c.makeSummaryClient() as? LLMClient)?.model, "tiny")
    }

    func testSavedRosterIsAuthoritativeOverMigration() throws {
        var c = baseConfig()
        let p = ollamaProvider()
        c.providers = [p]
        c.defaultProviderID = p.id
        let back = try JSONDecoder().decode(LLMConfig.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.providers, [p])   // no synthesized entries appended
    }

    func testDefaultProviderCarriesEveryUnassignedTask() {
        var c = baseConfig()
        let p = ollamaProvider()
        c.providers = [p]
        c.defaultProviderID = p.id
        XCTAssertEqual((c.makeClient() as? LLMClient)?.model, "qwen3:32b")
        XCTAssertEqual((c.makeSummaryClient() as? LLMClient)?.model, "qwen3:32b")
        XCTAssertEqual((c.makeComposeClient() as? LLMClient)?.model, "qwen3:32b")
    }

    func testTaskOverrideBeatsDefault() {
        var c = baseConfig()
        let big = ollamaProvider()
        var small = ollamaProvider(name: "Fast")
        small.model = "qwen2.5:3b-instruct"
        c.providers = [big, small]
        c.defaultProviderID = big.id
        c.summaryProviderID = small.id
        XCTAssertEqual((c.makeClient() as? LLMClient)?.model, "qwen3:32b")
        XCTAssertEqual((c.makeSummaryClient() as? LLMClient)?.model, "qwen2.5:3b-instruct")
    }

    func testUnknownAssignmentFallsBackSafely() {
        var c = baseConfig()
        c.summaryProviderID = UUID()   // provider was deleted out from under it
        XCTAssertEqual((c.makeSummaryClient() as? LLMClient)?.model, "small")
    }

    func testComposeProviderBeatsLegacyComposeFields() {
        var c = baseConfig()
        c.composeModel = "legacy-compose"
        let p = ollamaProvider()
        c.providers = [p]
        c.composeProviderID = p.id
        XCTAssertEqual((c.makeComposeClient() as? LLMClient)?.model, "qwen3:32b")
        // Without the assignment, the legacy compose override still rules.
        c.composeProviderID = nil
        XCTAssertEqual((c.makeComposeClient() as? LLMClient)?.model, "legacy-compose")
    }

    func testWorkflowModelChoiceAppliesOnDefaultProvider() {
        var c = baseConfig()
        let p = ollamaProvider()
        c.providers = [p]
        c.defaultProviderID = p.id
        XCTAssertEqual((c.makeWorkflowClient(model: "mistral") as? LLMClient)?.model, "mistral")
        XCTAssertEqual((c.makeWorkflowClient(model: "mistral") as? LLMClient)?.baseURL,
                       "http://big.local:11434")
    }

    func testProviderKindsRouteToTheirClients() {
        var c = baseConfig()
        var oai = AIProvider(); oai.kind = .openAICompatible
        oai.baseURL = "https://api.groq.com/openai"; oai.model = "llama-3.3-70b"
        var claude = AIProvider(); claude.kind = .anthropic; claude.model = "claude-opus-5"
        c.providers = [oai, claude]
        c.detectionProviderID = oai.id
        c.summaryProviderID = claude.id
        XCTAssertTrue(c.makeClient() is OpenAIChatClient)
        XCTAssertTrue(c.makeSummaryClient() is AnthropicChatClient)
    }

    // MARK: - Readiness / gating

    func testURLKindsNeedAURLToBeReady() {
        var p = AIProvider(); p.kind = .openAICompatible
        XCTAssertFalse(p.isReady)
        p.baseURL = "https://api.openai.com"
        XCTAssertTrue(p.isReady)
        var claude = AIProvider(); claude.kind = .anthropic
        XCTAssertTrue(claude.isReady)   // fixed public endpoint; key checked at call time
    }

    func testDefaultProviderReadinessDrivesTheDormancyGate() {
        var c = LLMConfig()
        c.enabled = true
        var p = AIProvider(); p.kind = .openAICompatible   // no URL yet
        c.providers = [p]
        c.defaultProviderID = p.id
        XCTAssertFalse(c.isConfigured)
        c.providers[0].baseURL = "https://api.openai.com"
        XCTAssertTrue(c.isConfigured)
    }

    // MARK: - OpenAI-compatible request shape

    func testOpenAIRequestShape() throws {
        let req = try OpenAIChatClient.buildRequest(
            baseURL: "https://api.groq.com/openai/", model: "llama-3.3-70b", apiKey: "sk-test",
            system: "You judge mail.", user: "the mail", jsonFormat: true, schema: nil, timeout: 60)
        XCTAssertEqual(req.url?.absoluteString, "https://api.groq.com/openai/v1/chat/completions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertEqual(body?["model"] as? String, "llama-3.3-70b")
        XCTAssertEqual((body?["response_format"] as? [String: Any])?["type"] as? String, "json_object")
        let messages = body?["messages"] as? [[String: Any]]
        XCTAssertEqual(messages?.first?["role"] as? String, "system")
        XCTAssertEqual(messages?.last?["content"] as? String, "the mail")
    }

    func testOpenAINoKeyOmitsAuthorizationHeader() throws {
        let req = try OpenAIChatClient.buildRequest(
            baseURL: "http://localhost:1234", model: "local", apiKey: nil,
            system: "s", user: "u", jsonFormat: false, schema: nil, timeout: 60)
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertNil(body?["response_format"])
    }

    func testOpenAISchemaRidesInSystemPrompt() throws {
        let req = try OpenAIChatClient.buildRequest(
            baseURL: "https://api.openai.com", model: "m", apiKey: "k",
            system: "s", user: "u", jsonFormat: true,
            schema: ["type": "object", "properties": ["spam": ["type": "boolean"]]], timeout: 60)
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        let system = (body?["messages"] as? [[String: Any]])?.first?["content"] as? String
        XCTAssertTrue(system?.contains("JSON Schema") == true)
        XCTAssertTrue(system?.contains("\"spam\"") == true)
    }

    func testOpenAIParseContent() throws {
        let json = #"{"choices":[{"message":{"role":"assistant","content":"{\"spam\":false}"}}]}"#
        XCTAssertEqual(try OpenAIChatClient.parseContent(Data(json.utf8)), #"{"spam":false}"#)
    }

    // MARK: - Anthropic request shape

    func testAnthropicRequestShape() throws {
        let req = try AnthropicChatClient.buildRequest(
            baseURL: "", model: "claude-opus-5", apiKey: "sk-ant-test",
            system: "You judge mail.", user: "the mail", jsonFormat: false, schema: nil, timeout: 60)
        XCTAssertEqual(req.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-api-key"), "sk-ant-test")
        XCTAssertEqual(req.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertEqual(body?["model"] as? String, "claude-opus-5")
        XCTAssertNotNil(body?["max_tokens"])
        XCTAssertEqual(body?["system"] as? String, "You judge mail.")
        let messages = body?["messages"] as? [[String: Any]]
        XCTAssertEqual(messages?.count, 1)
        XCTAssertEqual(messages?.first?["role"] as? String, "user")
    }

    func testAnthropicJSONModeRidesInSystemPrompt() throws {
        let req = try AnthropicChatClient.buildRequest(
            baseURL: "", model: "m", apiKey: "k",
            system: "s", user: "u", jsonFormat: true, schema: nil, timeout: 60)
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any]
        XCTAssertTrue((body?["system"] as? String)?.contains("ONLY valid JSON") == true)
    }

    func testAnthropicParseConcatenatesTextBlocks() throws {
        let json = #"{"stop_reason":"end_turn","content":[{"type":"text","text":"Hel"},{"type":"text","text":"lo"}]}"#
        XCTAssertEqual(try AnthropicChatClient.parseContent(Data(json.utf8)), "Hello")
    }

    func testAnthropicRefusalBecomesAbstain() {
        let json = #"{"stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber","explanation":"declined"},"content":[]}"#
        XCTAssertThrowsError(try AnthropicChatClient.parseContent(Data(json.utf8))) { error in
            let abstain = error as? LLMAbstainError
            XCTAssertNotNil(abstain, "refusal must abstain, not error or parse")
            XCTAssertEqual(abstain?.detail, "declined")
        }
    }

    func testAnthropicEmptyBaseURLUsesPublicAPI() {
        XCTAssertEqual(AnthropicChatClient.trimmed(""), "https://api.anthropic.com")
        XCTAssertEqual(AnthropicChatClient.trimmed("https://proxy.corp/"), "https://proxy.corp")
    }

    // MARK: - Codable

    func testProvidersRoundTrip() throws {
        var c = baseConfig()
        let p = ollamaProvider()
        c.providers = [p]
        c.defaultProviderID = p.id
        c.composeProviderID = p.id
        let back = try JSONDecoder().decode(LLMConfig.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.providers, [p])
        XCTAssertEqual(back.defaultProviderID, p.id)
        XCTAssertEqual(back.composeProviderID, p.id)
    }

    func testConfigJSONNeverCarriesAPIKeys() throws {
        var c = baseConfig()
        var claude = AIProvider(); claude.kind = .anthropic
        c.providers = [claude]
        let encoded = String(decoding: try JSONEncoder().encode(c), as: UTF8.self)
        XCTAssertFalse(encoded.lowercased().contains("apikey"))
        XCTAssertFalse(encoded.lowercased().contains("api_key"))
    }
}
