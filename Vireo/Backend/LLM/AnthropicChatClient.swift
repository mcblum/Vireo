import Foundation

/// Chat client for the Claude API (POST /v1/messages). Speaks the
/// `LLMChatting` contract, so spam screening, summaries, flocks, workflows,
/// and compose assist all run unchanged against it.
///
/// JSON discipline: schema and json-mode requests ride as system-prompt
/// instructions rather than the API's `output_config` constrained decoding —
/// our runtime schemas don't carry the `additionalProperties: false` the
/// strict mode requires on every object, and the classifiers already parse
/// defensively. Claude's JSON compliance via instruction is strong.
///
/// Refusals: Claude's safety classifiers can decline a request with a normal
/// HTTP 200 and `stop_reason: "refusal"`. That is a content judgment, not an
/// infrastructure failure — it maps onto `LLMAbstainError`, exactly like the
/// on-device guardrail, so the classifier abstains instead of recording a
/// bogus verdict or retrying deterministic content.
struct AnthropicChatClient: LLMChatting, Sendable {
    static let defaultBaseURL = "https://api.anthropic.com"
    static let apiVersion = "2023-06-01"
    /// Assistant outputs are deliberately short (verdict JSON, one-line
    /// summaries, email bodies) — far below this ceiling.
    static let maxTokens = 4096

    let baseURL: String
    let model: String
    let apiKey: String?

    var service: String { URL(string: baseURL)?.host ?? "api.anthropic.com" }

    enum ClientError: LocalizedError {
        case badURL, badResponse, missingKey
        case http(Int, String)
        var errorDescription: String? {
            switch self {
            case .badURL: return "Invalid server URL."
            case .badResponse: return "Unexpected response from the Claude API."
            case .missingKey: return "No API key — add one to this provider in Settings ▸ Assistant."
            case .http(let code, let body): return "Claude API returned \(code): \(body.prefix(200))"
            }
        }
    }

    /// Same hard whole-request ceiling as the other clients.
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForResource = 90
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    func chat(system: String, user: String, jsonFormat: Bool,
              schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
        guard let apiKey, !apiKey.isEmpty else { throw ClientError.missingKey }
        let req = try Self.buildRequest(baseURL: baseURL, model: model, apiKey: apiKey,
                                       system: system, user: user,
                                       jsonFormat: jsonFormat, schema: schema, timeout: timeout)
        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ClientError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        return try Self.parseContent(data)
    }

    /// Model ids via GET /v1/models (the API returns newest-first — keep its
    /// order). Feeds the provider editor's model dropdown.
    func availableModels() async throws -> [String] {
        guard let apiKey, !apiKey.isEmpty else { throw ClientError.missingKey }
        guard let url = URL(string: Self.trimmed(baseURL) + "/v1/models") else { throw ClientError.badURL }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ClientError.badResponse
        }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((obj?["data"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
    }

    /// Reachability probe: the models list also validates the key.
    func test() async throws -> Int {
        guard let apiKey, !apiKey.isEmpty else { throw ClientError.missingKey }
        guard let url = URL(string: Self.trimmed(baseURL) + "/v1/models") else { throw ClientError.badURL }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ClientError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ClientError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((obj?["data"] as? [[String: Any]]) ?? []).count
    }

    // MARK: - Pure request/response shape (tests pin these)

    nonisolated static func trimmed(_ base: String) -> String {
        let b = base.trimmingCharacters(in: .whitespaces)
        if b.isEmpty { return defaultBaseURL }
        return b.hasSuffix("/") ? String(b.dropLast()) : b
    }

    nonisolated static func buildRequest(baseURL: String, model: String, apiKey: String,
                                         system: String, user: String, jsonFormat: Bool,
                                         schema: [String: Any]?, timeout: TimeInterval) throws -> URLRequest {
        guard let url = URL(string: trimmed(baseURL) + "/v1/messages") else {
            throw ClientError.badURL
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        var systemText = system
        if let schema,
           let schemaData = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
           let schemaJSON = String(data: schemaData, encoding: .utf8) {
            systemText += "\nRespond with ONLY a single JSON object matching this JSON Schema exactly — no prose, no code fences:\n\(schemaJSON)"
        } else if jsonFormat {
            systemText += "\nRespond with ONLY valid JSON — no prose, no code fences."
        }
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": systemText,
            "messages": [["role": "user", "content": user]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// Concatenated text blocks — checking `stop_reason` FIRST: a refusal is
    /// a 200 whose content may be empty or partial, and reading it as an
    /// answer is exactly the bug class the abstain path exists to prevent.
    nonisolated static func parseContent(_ data: Data) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClientError.badResponse
        }
        if let stop = obj["stop_reason"] as? String, stop == "refusal" {
            let detail = ((obj["stop_details"] as? [String: Any])?["explanation"] as? String)
                ?? "The model declined this content."
            throw LLMAbstainError(why: "the model declined", detail: detail)
        }
        guard let content = obj["content"] as? [[String: Any]] else { throw ClientError.badResponse }
        let text = content.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }.joined()
        guard !text.isEmpty else { throw ClientError.badResponse }
        return text
    }
}
