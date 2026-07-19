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
/// Three hard rules, enforced here:
///   • Binds 127.0.0.1 ONLY — never reachable off-box (the Ollama model).
///     `requiredLocalEndpoint` pins the loopback interface. Optionally
///     (Settings ▸ MCP ▸ Require authentication) every request must also carry
///     `Authorization: Bearer <token>` — defense against other local processes
///     driving your mail.
///   • Any request carrying an `Origin` header is refused with 403 (the MCP
///     spec's Origin validation, DNS-rebinding defense): a localhost transport
///     has no legitimate browser clients — native MCP clients never send
///     Origin, browsers always stamp cross-origin fetches with it.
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
    /// Keychain-held token) by AppState — read fresh on every request (see
    /// `handle`), so flipping Settings ▸ MCP ▸ Require authentication takes
    /// effect on the very next request with **no socket rebind**: AppState's
    /// `applyMCPServerState` only calls `start(port:)` when the port or the
    /// enabled flag actually changes.
    var requiredToken: String?

    private var listener: NWListener?
    private(set) var port: UInt16?
    private(set) var lastError: String?
    /// True while a stop-then-bind is in flight (a real port change, or a
    /// retry after a transient EADDRINUSE). Settings shows "Restarting…"
    /// instead of misreporting this as a failure. Never set for auth-only
    /// config changes, which don't touch the socket at all.
    private(set) var isRestarting = false

    /// Fires on the main thread whenever isRunning/lastError/isRestarting
    /// changes. MCPServer is a plain class, not ObservableObject, so SwiftUI
    /// wouldn't otherwise know a background bind/retry finished — AppState
    /// wires this once to its own `objectWillChange.send()`.
    var onStatusChange: (() -> Void)?

    /// Protocol revisions we'll echo back; anything else negotiates down to the
    /// oldest streamable-HTTP revision.
    private static let supportedVersions: Set<String> = ["2025-03-26", "2025-06-18"]
    private static let fallbackVersion = "2025-03-26"
    /// Retries for a bind that fails with EADDRINUSE — our own just-cancelled
    /// listener can still hold the port for a moment (close/TIME_WAIT race),
    /// which is not a real external conflict. Internal (not private) so the
    /// policy itself is asserted in MCPServerTests.
    static let bindRetryAttempts = 5
    static let bindRetryDelay: TimeInterval = 0.35
    /// Safety net if NWListener's cancel→cancelled transition never fires.
    static let releaseTimeout: TimeInterval = 0.5

    /// Bind a fresh listener on `port`, first gracefully releasing any
    /// listener already running — awaiting the OS's `.cancelled`
    /// confirmation (NWListener cancellation is asynchronous) before binding
    /// again. That await is what prevents "port already in use": binding
    /// immediately after `cancel()` used to race the old socket's release.
    func start(port: UInt16) {
        lastError = nil
        isRestarting = listener != nil
        notify()
        releaseCurrentListener { [weak self] in
            self?.bind(port: port, attempt: 0)
        }
    }

    func stop() {
        isRestarting = false
        releaseCurrentListener {}
        notify()
    }

    /// Refuse to start and surface why (e.g. auth required but no token could
    /// be created) — the Settings status line shows `lastError`.
    func failWithoutStarting(_ message: String) {
        stop()
        lastError = message
        DebugLog.error("mcp: \(message)")
        notify()
    }

    var isRunning: Bool { listener != nil }

    // MARK: - bind / release

    /// Cancel the current listener (if any) and wait for the OS to confirm
    /// the port is released before calling `completion`. Safe to call with
    /// nothing running — proceeds straight to `completion`.
    private func releaseCurrentListener(completion: @escaping () -> Void) {
        guard let l = listener else { completion(); return }
        listener = nil
        port = nil
        var finished = false
        let finish = {
            guard !finished else { return }
            finished = true
            completion()
        }
        l.stateUpdateHandler = { st in
            if case .cancelled = st { DispatchQueue.main.async(execute: finish) }
        }
        l.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseTimeout, execute: finish)
    }

    private func bind(port: UInt16, attempt: Int) {
        do {
            let params = NWParameters.tcp
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                isRestarting = false
                lastError = "invalid port \(port)"
                notify()
                return
            }
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] st in
                DispatchQueue.main.async { self?.handleBindState(st, attemptListener: l, port: port, attempt: attempt) }
            }
            l.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
            l.start(queue: .global(qos: .userInitiated))
            listener = l
            self.port = port
            DebugLog.log("mcp: listening on 127.0.0.1:\(port)")
        } catch {
            isRestarting = false
            lastError = error.localizedDescription
            DebugLog.log("mcp: listen failed on \(port): \(error)")
            notify()
        }
    }

    /// Handles a listener's state transitions on the main thread. `attempt`
    /// tracks retries for this one bind; `attemptListener` identifies which
    /// attempt this callback belongs to, so a superseded attempt (port
    /// changed again mid-retry) can't clobber a newer one.
    private func handleBindState(_ state: NWListener.State, attemptListener: NWListener, port: UInt16, attempt: Int) {
        switch state {
        case .ready:
            guard attemptListener === listener else { return }
            isRestarting = false
            notify()
        case .failed(let err):
            guard attemptListener === listener else { return }
            if Self.isAddressInUse(err), attempt < Self.bindRetryAttempts {
                DebugLog.log("mcp: bind busy on \(port), retry \(attempt + 1)/\(Self.bindRetryAttempts)")
                listener = nil
                self.port = nil
                attemptListener.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.bindRetryDelay) { [weak self] in
                    self?.bind(port: port, attempt: attempt + 1)
                }
            } else {
                isRestarting = false
                lastError = Self.isAddressInUse(err)
                    ? "port \(port) is in use by another app — choose a different port above"
                    : err.localizedDescription
                listener = nil
                self.port = nil
                DebugLog.log("mcp: listener failed: \(err)")
                notify()
            }
        default:
            break
        }
    }

    /// Internal (not private) so MCPServerTests can pin the EADDRINUSE
    /// detection directly — the thing that decides "retry" vs. "real
    /// conflict, report it."
    static func isAddressInUse(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .EADDRINUSE { return true }
        return false
    }

    private func notify() {
        if Thread.isMainThread { onStatusChange?() }
        else { DispatchQueue.main.async { [weak self] in self?.onStatusChange?() } }
    }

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
        // DNS-rebinding / browser-CSRF gate, before auth and dispatch: a web
        // page (whose DNS the attacker can point at 127.0.0.1 after the
        // browser's origin check) always sends an Origin header; the real MCP
        // clients (Claude Desktop / `claude mcp`, native processes) never do.
        guard Self.allowsOrigin(request.headers["origin"]) else {
            send(conn, status: "403 Forbidden",
                 body: Self.encode(["jsonrpc": "2.0", "id": NSNull(),
                                    "error": ["code": -32003,
                                              "message": "forbidden: browser-originated requests are not accepted (Origin header present)"]]))
            return
        }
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

    /// The MCP spec's Origin validation, in its stateless localhost form: this
    /// transport has NO legitimate browser clients, so any Origin header at
    /// all — including `null` — marks the request as browser-originated and
    /// it is refused. Pure and unit-tested (MCPServerTests).
    static func allowsOrigin(_ origin: String?) -> Bool { origin == nil }

    /// `Authorization: Bearer <token>` check — scheme case-insensitive, value
    /// exact (constant-time). Pure and unit-tested (MCPServerTests).
    static func authorized(header: String?, token: String) -> Bool {
        guard let header else { return false }
        let parts = header.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        return constantTimeEquals(parts[1].trimmingCharacters(in: .whitespaces), token)
    }

    /// Constant-time byte comparison for the bearer token — `==` short-circuits
    /// on the first differing byte, letting a local process measure how many
    /// leading characters it has right. Length is still observable (inherent to
    /// the guard), the content is not. Pure and unit-tested (MCPServerTests).
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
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
