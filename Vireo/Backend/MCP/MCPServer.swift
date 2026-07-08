import Foundation
import Network

/// The in-app MCP server — agents connect to Vireo (roadmap vision #2).
///
/// Speaks MCP's streamable-HTTP transport: JSON-RPC 2.0 messages POSTed to a
/// single endpoint. Deliberately STATELESS and SSE-free — every POST carries one
/// message and gets one `application/json` reply (valid per spec, and what keeps
/// this a few hundred lines with zero dependencies). Server-initiated streams
/// (GET) are declined with 405, which spec-compliant clients handle.
///
/// Two hard rules, enforced here:
///   • Binds 127.0.0.1 ONLY — never reachable off-box (the Ollama model).
///     `requiredLocalEndpoint` pins the loopback interface. Optionally
///     (Settings ▸ MCP ▸ Require authentication) every request must also carry
///     `Authorization: Bearer <token>` — defense against other local processes
///     driving your mail.
///   • Tools run through AppState's own verbs on the main actor (see MCPTools)
///     — the mailEvents bus keeps undo, spam training, and the assistant's
///     reconcile working exactly as if the user clicked the button.
///
/// Connect with: `claude mcp add --transport http vireo http://127.0.0.1:<port>/mcp`
final class MCPServer {

    /// Tool execution target. Weak — AppState owns the server, not vice versa.
    @MainActor weak var state: AppState?

    /// When non-nil, every request must present `Authorization: Bearer <this>`
    /// or it's refused with 401 before any JSON-RPC dispatch. Set (with the
    /// Keychain-held token) by AppState before start(); nil = open loopback.
    var requiredToken: String?

    private var listener: NWListener?
    private(set) var port: UInt16?
    private(set) var lastError: String?

    /// Protocol revisions we'll echo back; anything else negotiates down to the
    /// oldest streamable-HTTP revision.
    private static let supportedVersions: Set<String> = ["2025-03-26", "2025-06-18"]
    private static let fallbackVersion = "2025-03-26"

    func start(port: UInt16) {
        stop()
        lastError = nil
        do {
            let params = NWParameters.tcp
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                lastError = "invalid port \(port)"; return
            }
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] st in
                if case .failed(let err) = st {
                    self?.lastError = err.localizedDescription
                    DebugLog.log("mcp: listener failed: \(err)")
                }
            }
            l.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
            l.start(queue: .global(qos: .userInitiated))
            listener = l
            self.port = port
            DebugLog.log("mcp: listening on 127.0.0.1:\(port)")
        } catch {
            lastError = error.localizedDescription
            DebugLog.log("mcp: listen failed on \(port): \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
    }

    /// Refuse to start and surface why (e.g. auth required but no token could
    /// be created) — the Settings status line shows `lastError`.
    func failWithoutStarting(_ message: String) {
        stop()
        lastError = message
        DebugLog.error("mcp: \(message)")
    }

    var isRunning: Bool { listener != nil }

    // MARK: - HTTP plumbing

    private func serve(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        readRequest(conn, buffer: Data())
    }

    /// Accumulate until one full HTTP request (headers + Content-Length body) is
    /// buffered, then handle it. One request per connection (`Connection: close`)
    /// — local clients reconnect per message and the code stays trivial.
    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let request = HTTPRequest.parse(buf) {
                self.handle(request, on: conn)
            } else if complete || error != nil || buf.count > (4 << 20) {
                conn.cancel()
            } else {
                self.readRequest(conn, buffer: buf)
            }
        }
    }

    private func handle(_ request: HTTPRequest, on conn: NWConnection) {
        if let token = requiredToken,
           !Self.authorized(header: request.headers["authorization"], token: token) {
            send(conn, status: "401 Unauthorized",
                 body: Self.encode(["jsonrpc": "2.0", "id": NSNull(),
                                    "error": ["code": -32001,
                                              "message": "unauthorized: this Vireo requires Authorization: Bearer <token> (Settings ▸ MCP)"]]))
            return
        }
        guard request.method == "POST" else {
            send(conn, status: "405 Method Not Allowed", body: Data())
            return
        }
        guard let rpc = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] else {
            send(conn, status: "400 Bad Request",
                 body: Self.encode(["jsonrpc": "2.0", "id": NSNull(),
                                    "error": ["code": -32700, "message": "parse error"]]))
            return
        }
        // A notification (no id) gets 202 and no body, per streamable HTTP.
        guard rpc["id"] != nil else {
            send(conn, status: "202 Accepted", body: Data())
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { conn.cancel(); return }
            let response = await self.dispatch(rpc)
            self.send(conn, status: "200 OK", body: Self.encode(response))
        }
    }

    private func send(_ conn: NWConnection, status: String, body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    /// `Authorization: Bearer <token>` check — scheme case-insensitive, value
    /// exact. Pure and unit-tested (MCPServerTests).
    static func authorized(header: String?, token: String) -> Bool {
        guard let header else { return false }
        let parts = header.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        return parts[1].trimmingCharacters(in: .whitespaces) == token
    }

    // MARK: - JSON-RPC / MCP dispatch

    @MainActor
    private func dispatch(_ rpc: [String: Any]) async -> [String: Any] {
        let id = rpc["id"] ?? NSNull()
        func result(_ r: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": r] }
        func failure(_ code: Int, _ message: String) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        }

        switch rpc["method"] as? String ?? "" {
        case "initialize":
            let requested = (rpc["params"] as? [String: Any])?["protocolVersion"] as? String ?? ""
            let version = Self.supportedVersions.contains(requested) ? requested : Self.fallbackVersion
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
            return result([
                "protocolVersion": version,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "vireo", "version": appVersion],
            ])
        case "ping":
            return result([:])
        case "tools/list":
            return result(["tools": MCPTools.definitions])
        case "tools/call":
            guard let state else { return failure(-32603, "Vireo is not ready") }
            let params = rpc["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            do {
                let text = try await MCPTools.call(name, arguments: args, state: state)
                return result(["content": [["type": "text", "text": text]], "isError": false])
            } catch {
                let message = (error as? MCPToolError)?.message ?? error.localizedDescription
                return result(["content": [["type": "text", "text": "Error: \(message)"]], "isError": true])
            }
        case let method:
            return failure(-32601, "method not found: \(method)")
        }
    }
}

/// A tool-level failure surfaced to the agent as an isError result (not a
/// protocol error — the agent should read it and adjust).
struct MCPToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Minimal HTTP/1.1 request framing: returns nil until the buffer holds the
/// complete request (headers + Content-Length body). Pure — unit-testable.
struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]   // names lowercased
    let body: Data

    static func parse(_ data: Data) -> HTTPRequest? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else { return nil }   // still streaming in
        return HTTPRequest(method: String(requestLine[0]),
                           path: String(requestLine[1]),
                           headers: headers,
                           body: Data(body.prefix(length)))
    }
}
