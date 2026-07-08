import Foundation

/// The `webhook` action's sender — THE one workflow egress (SECURITY.md row 12).
/// Consent is enforced by the caller (the engine checks the per-host
/// authorization list before this is ever reached); this type owns transport
/// policy: 10s timeout, 3 attempts with exponential backoff, then drop + log.
/// Failures never retry into a storm and never block the mail actions around
/// them (the engine awaits only the first attempt inline).
enum WorkflowWebhook {
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    static let timeout: TimeInterval = 10
    static let maxAttempts = 3

    /// One attempt. Success = any 2xx. Throws with a short reason otherwise.
    static func attempt(url: URL, method: String, body: String?,
                        headers: [String: String]?,
                        session: URLSession = .shared) async throws {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.httpBody = body.data(using: .utf8)
            if headers?.keys.contains(where: { $0.caseInsensitiveCompare("Content-Type") == .orderedSame }) != true {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }
        headers?.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure(message: "no HTTP response") }
        guard (200..<300).contains(http.statusCode) else { throw Failure(message: "HTTP \(http.statusCode)") }
    }

    /// Backoff before retry N (1-based): 2s, 4s.
    static func backoff(beforeAttempt n: Int) -> TimeInterval {
        pow(2, Double(n - 1))
    }

    /// Retry attempts 2..maxAttempts detached, so a dead hook never stalls the
    /// engine's per-message loop. Calls `onFinalFailure` (main actor) if every
    /// attempt failed — the activity log gets the receipt either way.
    static func retryDetached(url: URL, method: String, body: String?,
                              headers: [String: String]?,
                              onFinalFailure: @escaping @MainActor (String) -> Void) {
        Task.detached(priority: .utility) {
            var lastError = "unknown"
            for n in 2...maxAttempts {
                try? await Task.sleep(for: .seconds(backoff(beforeAttempt: n)))
                do {
                    try await attempt(url: url, method: method, body: body, headers: headers)
                    DebugLog.log("workflow: webhook \(url.host ?? "?") succeeded on attempt \(n)")
                    return
                } catch {
                    lastError = "\(error)"
                    DebugLog.log("workflow: webhook \(url.host ?? "?") attempt \(n) failed: \(error)")
                }
            }
            await onFinalFailure("webhook \(url.host ?? "?"): \(lastError) after \(maxAttempts) attempts")
        }
    }
}
