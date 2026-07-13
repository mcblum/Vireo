import Foundation
import Network
import XCTest

/// An in-process fake of the Ollama HTTP API for headless E2E tests — the
/// Layer-2 counterpart of the Dovecot fixture. `LLMClient` needs exactly two
/// routes: `GET /api/tags` (the connectivity/model check) and `POST /api/chat`
/// (one non-streaming turn). The stub serves both on a loopback ephemeral port
/// and records every chat request so tests can assert on the PROMPTS the app
/// sent (which corrections were injected, what context rode along) — the seam
/// the spam-learning work is verified through.
///
/// Responses come from a handler function, not a queue: the app classifies
/// concurrently and self-schedules (detached catch-up passes), so the stub must
/// answer by CONTENT, deterministically, regardless of call order or retries.
final class FakeOllama: @unchecked Sendable {

    /// One recorded `/api/chat` call, decomposed the way tests want to assert.
    struct ChatRequest {
        let model: String
        let system: String
        let user: String
        /// The `format` field verbatim (a JSON-Schema dict, "json", or absent).
        let format: Any?
        /// When the stub received it — lets a test distinguish a duplicated
        /// pass (seconds apart) from an HTTP-level retry (milliseconds apart).
        let receivedAt = Date()
    }

    /// Decides the assistant `message.content` returned for a chat request.
    /// Return a JSON string in the classifier's verdict shape, e.g.
    /// `FakeOllama.verdict(spam: true, reason: "fake pharma")`.
    typealias ChatHandler = @Sendable (ChatRequest) -> String

    let modelName: String
    private let handler: ChatHandler
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private let lock = NSLock()
    private var recorded: [ChatRequest] = []
    private(set) var port: UInt16 = 0

    var baseURL: String { "http://127.0.0.1:\(port)" }

    /// Every `/api/chat` call received so far, oldest first.
    var requests: [ChatRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    init(modelName: String = "fake-model", handler: @escaping ChatHandler) {
        self.modelName = modelName
        self.handler = handler
    }

    /// A canned verdict body in the exact shape `LLMClassifier` parses.
    static func verdict(spam: Bool, confidence: Double = 0.95,
                        category: String = "test", reason: String = "fixture verdict",
                        summary: String? = nil) -> String {
        var obj: [String: Any] = ["spam": spam, "confidence": confidence,
                                  "category": category, "reason": reason]
        if let summary { obj["summary"] = summary }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Lifecycle

    func start() throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            self.lock.lock(); self.connections.append(conn); self.lock.unlock()
            conn.start(queue: .global())
            self.receiveRequest(on: conn, buffer: Data())
        }
        let ready = ReadySignal()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
            if case let .failed(err) = state { XCTFail("FakeOllama listener failed: \(err)") }
        }
        listener.start(queue: .global())
        self.listener = listener
        ready.wait(timeout: 5)
        port = listener.port?.rawValue ?? 0
        precondition(port != 0, "FakeOllama got no port")
    }

    func stop() {
        listener?.cancel()
        listener = nil
        lock.lock(); let conns = connections; connections = []; lock.unlock()
        conns.forEach { $0.cancel() }
    }

    // MARK: - HTTP plumbing (minimal: one request per connection, Connection: close)

    private func receiveRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.completeRequest(in: buffer) {
                self.respond(to: request, on: conn)
            } else if error != nil || isComplete {
                conn.cancel()
            } else {
                self.receiveRequest(on: conn, buffer: buffer)
            }
        }
    }

    /// Returns (head, body) once `buffer` holds the full request per Content-Length.
    private static func completeRequest(in buffer: Data) -> (head: String, body: Data)? {
        guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self)
        let contentLength = head.split(separator: "\r\n")
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
        let body = buffer[headEnd.upperBound...]
        guard body.count >= contentLength else { return nil }
        return (head, Data(body.prefix(contentLength)))
    }

    private func respond(to request: (head: String, body: Data), on conn: NWConnection) {
        let requestLine = request.head.split(separator: "\r\n").first.map(String.init) ?? ""
        let body: String
        if requestLine.hasPrefix("GET /api/tags") {
            body = #"{"models":[{"name":"\#(modelName)"}]}"#
        } else if requestLine.hasPrefix("POST /api/chat") {
            body = chatResponse(bodyData: request.body)
        } else {
            send(status: "404 Not Found", body: #"{"error":"no such route"}"#, on: conn)
            return
        }
        send(status: "200 OK", body: body, on: conn)
    }

    private func chatResponse(bodyData: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
              let messages = obj["messages"] as? [[String: Any]] else {
            return #"{"error":"unparseable chat request"}"#
        }
        let system = messages.first { ($0["role"] as? String) == "system" }?["content"] as? String ?? ""
        let user = messages.first { ($0["role"] as? String) == "user" }?["content"] as? String ?? ""
        let req = ChatRequest(model: obj["model"] as? String ?? "",
                              system: system, user: user, format: obj["format"])
        lock.lock(); recorded.append(req); lock.unlock()
        let content = handler(req)
        let payload: [String: Any] = ["model": req.model, "done": true,
                                      "message": ["role": "assistant", "content": content]]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    private func send(status: String, body: String, on conn: NWConnection) {
        let response = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n" +
            "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        // Do NOT cancel right after send: `.contentProcessed` fires when the bytes
        // reach the transport, not the peer — an immediate cancel can RST and
        // discard the response before URLSession reads it, and URLSession then
        // silently RETRIES the POST (three classify calls for one message, seen
        // live). Drain until the client closes its side, then cancel.
        conn.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
            self.drainUntilPeerCloses(conn)
        })
    }

    private func drainUntilPeerCloses(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil { conn.cancel() }
            else { self?.drainUntilPeerCloses(conn) }
        }
    }
}

/// Tiny wait-until-ready helper (no XCTestExpectation — FakeOllama isn't a test case).
private final class ReadySignal: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func fulfill() { semaphore.signal() }
    func wait(timeout: TimeInterval) {
        _ = semaphore.wait(timeout: .now() + timeout)
    }
}
