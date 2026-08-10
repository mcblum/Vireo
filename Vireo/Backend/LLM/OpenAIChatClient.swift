import Foundation

/// Chat client for any OpenAI-compatible endpoint — OpenAI itself, Groq,
/// Mistral, OpenRouter, LM Studio, llama.cpp's server, and friends all speak
/// POST {base}/v1/chat/completions. Speaks the same `LLMChatting` contract as
/// the Ollama and Apple Intelligence clients, so every assistant pass runs
/// unchanged against it.
///
/// JSON discipline: `response_format: {type: "json_object"}` when the caller
/// wants JSON — the one structured-output knob ALL compatibles implement.
/// A supplied schema additionally rides in the system prompt as text;
/// vendor-specific `json_schema` constrained decoding is deliberately not
/// used because half the compatibles reject it, and the classifiers already
/// parse defensively.
struct OpenAIChatClient: LLMChatting, Sendable {
    let baseURL: String
    let model: String
    /// Bearer token, or nil for unauthenticated local servers (LM Studio).
    let apiKey: String?

    var service: String { URL(string: baseURL)?.host ?? baseURL }

    enum ClientError: LocalizedError {
        case badURL, badResponse
        case http(Int, String)
        var errorDescription: String? {
            switch self {
            case .badURL: return "Invalid server URL."
            case .badResponse: return "Unexpected response from the model server."
            case .http(let code, let body): return "Server returned \(code): \(body.prefix(200))"
            }
        }
    }

    /// Same hard whole-request ceiling as LLMClient — `timeoutInterval` alone
    /// is an idle timer and once let a call hang ~49 minutes.
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForResource = 90
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    func chat(system: String, user: String, jsonFormat: Bool,
              schema: [String: Any]?, timeout: TimeInterval) async throws -> String {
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

    /// Installed model ids via GET /v1/models (sorted). Feeds the provider
    /// editor's model dropdown.
    func availableModels() async throws -> [String] {
        guard let url = URL(string: Self.trimmed(baseURL) + "/v1/models") else { throw ClientError.badURL }
        var req = URLRequest(url: url, timeoutInterval: 15)
        if let apiKey, !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ClientError.badResponse
        }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((obj?["data"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }.sorted()
    }

    func test() async throws -> Int {
        guard let url = URL(string: Self.trimmed(baseURL) + "/v1/models") else { throw ClientError.badURL }
        var req = URLRequest(url: url, timeoutInterval: 15)
        if let apiKey, !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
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
        base.hasSuffix("/") ? String(base.dropLast()) : base
    }

    nonisolated static func buildRequest(baseURL: String, model: String, apiKey: String?,
                                         system: String, user: String, jsonFormat: Bool,
                                         schema: [String: Any]?, timeout: TimeInterval) throws -> URLRequest {
        guard let url = URL(string: trimmed(baseURL) + "/v1/chat/completions") else {
            throw ClientError.badURL
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        var systemText = system
        if let schema,
           let schemaData = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
           let schemaJSON = String(data: schemaData, encoding: .utf8) {
            systemText += "\nRespond with a single JSON object matching this JSON Schema exactly:\n\(schemaJSON)"
        }
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemText],
                ["role": "user", "content": user],
            ],
        ]
        if jsonFormat || schema != nil {
            body["response_format"] = ["type": "json_object"]
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    nonisolated static func parseContent(_ data: Data) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw ClientError.badResponse
        }
        return content
    }
}
