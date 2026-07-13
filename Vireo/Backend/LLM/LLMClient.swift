import Foundation

/// Minimal client for an Ollama server (native `/api/chat`). Used for the
/// optional LLM assistant — spam/phishing detection today, more later. Kept tiny
/// and dependency-free; structured output is requested via `format: "json"`.
struct LLMClient: Sendable {
    let baseURL: String
    let model: String

    enum LLMError: LocalizedError {
        case badURL, http(Int, String), badResponse, modelMissing(String)
        var errorDescription: String? {
            switch self {
            case .badURL: return "Invalid server URL."
            case .http(let code, let body):
                return "Server returned \(code): \(body.prefix(200))"
            case .badResponse: return "Unexpected response from the model server."
            case .modelMissing(let m): return "Model “\(m)” isn't installed on the server."
            }
        }
    }

    private var root: String { baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL }

    /// Dedicated session with a HARD whole-request cap. `URLRequest.timeoutInterval`
    /// is only an *idle* timer (it resets on every byte and never fires on a stalled,
    /// half-open connection), and `URLSession.shared` defaults `timeoutIntervalForResource`
    /// to 7 days — which is how a single classify call once hung ~49 minutes before the
    /// TCP connection finally dropped. This caps the entire call regardless.
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForResource = 90   // absolute ceiling per call
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    /// One non-streaming chat turn. Returns the assistant message content.
    func chat(system: String, user: String, jsonFormat: Bool = true,
              schema: [String: Any]? = nil, timeout: TimeInterval = 60) async throws -> String {
        guard let url = URL(string: root + "/api/chat") else { throw LLMError.badURL }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "model": model,
            "stream": false,
            // Keep the model RESIDENT between assistant passes. Ollama's
            // default unloads after ~5 idle minutes; every next pass then paid
            // a cold load (measured live: 24s cold vs 1.3s warm on the same
            // box), calls queued behind it, and bursts blew the request
            // timeout — on a second machine that read as 100% error verdicts.
            "keep_alive": "30m",
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        // Ollama structured outputs: a JSON Schema object as `format` constrains the
        // model to exactly that shape (right keys + types, not merely valid JSON).
        // Falls back to plain "json" mode when no schema is supplied.
        if let schema { body["format"] = schema }
        else if jsonFormat { body["format"] = "json" }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw LLMError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["message"] as? [String: Any],
              let content = message["content"] as? String else { throw LLMError.badResponse }
        return content
    }

    /// Installed model names via `/api/tags` (sorted). Used by the model picker.
    func availableModels() async throws -> [String] {
        guard let url = URL(string: root + "/api/tags") else { throw LLMError.badURL }
        let req = URLRequest(url: url, timeoutInterval: 15)
        let (data, resp) = try await Self.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw LLMError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let models = (obj?["models"] as? [[String: Any]]) ?? []
        return models.compactMap { $0["name"] as? String }.sorted()
    }

    /// Connectivity + model check. Returns the installed model count on success.
    func test() async throws -> Int {
        let names = try await availableModels()
        // Ollama tags names like "qwen2.5:7b-instruct"; match exact or base name.
        let present = names.contains(model) || names.contains { $0.hasPrefix(model + ":") }
        guard present else { throw LLMError.modelMissing(model) }
        return names.count
    }
}
