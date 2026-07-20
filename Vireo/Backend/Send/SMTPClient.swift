import Foundation
import Network

/// Minimal SMTP submission client (e.g. smtp.gmail.com:465). Speaks just
/// enough of the protocol to authenticate (AUTH LOGIN) and submit a single
/// message. Built on Network.framework so it needs only the network.client
/// entitlement. Two TLS modes, both certificate-validated by default:
/// implicit TLS from byte zero (the default), or STARTTLS (RFC 3207 — connect
/// plaintext, upgrade via `StartTLS`, and only then AUTH; a server that
/// doesn't offer or accept STARTTLS fails hard — credentials NEVER travel the
/// plaintext channel and there is no plaintext-auth fallback).
actor SMTPClient {
    enum SMTPError: LocalizedError {
        case connectionClosed
        case unexpectedReply(expected: String, got: String)
        case connectTimeout(String)
        case starttlsUnavailable(String)
        var errorDescription: String? {
            switch self {
            case .connectionClosed: return "The server closed the connection."
            case .unexpectedReply(let e, let g): return "Expected \(e), got: \(g.trimmingCharacters(in: .whitespacesAndNewlines))"
            case .connectTimeout(let host): return "Couldn't reach \(host) — the connection timed out."
            case .starttlsUnavailable(let host): return "\(host) didn't complete the STARTTLS upgrade, so no credentials were sent. Check the server's TLS mode and port."
            }
        }
    }

    private let host: String
    private let port: UInt16
    private let tlsMode: TLSMode
    private var conn: NWConnection?
    private var buffer = Data()

    /// `connectTimeout` is injectable for tests (mirrors IMAPClient — the
    /// scripted-socket suite must not wait out the production deadline).
    private let timeout: TimeInterval
    init(host: String, port: UInt16, tlsMode: TLSMode = .implicitTLS,
         connectTimeout: TimeInterval = IMAPClient.connectTimeout) {
        self.host = host; self.port = port; self.tlsMode = tlsMode; self.timeout = connectTimeout
    }

    /// The client every app call site should build: TLS mode derived from the
    /// server definition (mirrors `IMAPClient.init(server:)`).
    init(server: MailServer) {
        self.init(host: server.smtpHost, port: UInt16(server.smtpPort),
                  tlsMode: server.smtpTLSMode)
    }

    enum Auth {
        case login(password: String)
        case xoauth2(accessToken: String)
    }

    /// Verify credentials only — EHLO + AUTH + QUIT, no message sent.
    func verify(username: String, auth: Auth) async throws {
        let connection = try await open()
        defer { connection.cancel() }
        try await authenticate(username: username, auth: auth)
        try await send("QUIT")
    }

    private func authenticate(username: String, auth: Auth) async throws {
        switch auth {
        case .login(let password):
            try await send("AUTH LOGIN");        try await expect("334")
            try await send(base64(username));    try await expect("334")
            try await send(base64(password));    try await expect("235")
        case .xoauth2(let accessToken):
            let sasl = OAuthService.xoauth2(user: username, accessToken: accessToken)
            try await send("AUTH XOAUTH2 \(sasl)"); try await expect("235")
        }
    }

    /// Authenticate and submit. `recipients` is the full envelope (To + Cc + Bcc).
    func submit(message: String, from: String, recipients: [String],
                username: String, auth: Auth) async throws {
        let connection = try await open()
        defer { connection.cancel() }

        try await authenticate(username: username, auth: auth)
        try await send("MAIL FROM:<\(from)>");  try await expect("250")
        for rcpt in recipients {
            try await send("RCPT TO:<\(rcpt)>"); try await expect("250")
        }
        try await send("DATA");                 try await expect("354")
        try await sendRaw(dataPayload(message)); try await expect("250")
        try await send("QUIT")
    }

    // MARK: - Session establishment

    /// Connect and EHLO, leaving the session ready for AUTH. In STARTTLS mode
    /// the `SMTPStartTLSFramer` conducts the plaintext prelude (greeting,
    /// EHLO, STARTTLS) during connection establishment and the connection is
    /// only ready once TLS is up — so this method never touches the plaintext
    /// channel; it EHLOs again on the encrypted channel (RFC 3207 §4.2 voids
    /// the pre-TLS EHLO state) and only then can AUTH follow.
    private func open() async throws -> NWConnection {
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: port)!,
                                      using: tlsMode == .starttls ? StartTLS.smtpParameters() : .tls)
        conn = connection
        do {
            try await establish(connection)
            if tlsMode != .starttls {
                try await expect("220")                           // greeting
            }
            try await send("EHLO Vireo")
            try await expect("250")
            return connection
        } catch {
            connection.cancel()
            throw error
        }
    }

    // MARK: - Protocol helpers

    /// Send a command line (CRLF appended).
    private func send(_ line: String) async throws { try await sendRaw(line + "\r\n") }

    private func sendRaw(_ s: String) async throws {
        guard let conn else { throw SMTPError.connectionClosed }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: s.data(using: .utf8), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Read one (possibly multi-line) reply, assert its code prefix, and
    /// return it.
    @discardableResult
    private func expect(_ code: String) async throws -> String {
        let reply = try await readReply()
        let finalLine = reply.split(separator: "\r\n").last.map(String.init) ?? reply
        guard finalLine.hasPrefix(code) else {
            throw SMTPError.unexpectedReply(expected: code, got: reply)
        }
        return reply
    }

    private func readReply() async throws -> String {
        while true {
            if let s = String(data: buffer, encoding: .utf8), Self.isComplete(s) {
                buffer.removeAll()
                return s
            }
            buffer.append(try await receiveChunk())
        }
    }

    /// A reply is complete when its last CRLF-terminated line is "NNN " (space,
    /// not "-", after the 3-digit code).
    private static func isComplete(_ s: String) -> Bool {
        guard s.hasSuffix("\r\n") else { return false }
        let lines = s.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        guard let last = lines.last, last.count >= 4 else { return false }
        return last[last.index(last.startIndex, offsetBy: 3)] == " "
    }

    private func receiveChunk() async throws -> Data {
        guard let conn else { throw SMTPError.connectionClosed }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if isComplete { cont.resume(throwing: SMTPError.connectionClosed); return }
                cont.resume(returning: Data())
            }
        }
    }

    /// Run `start` inside the STARTTLS establishment slot when applicable —
    /// the framer reads the server name to validate from there (see
    /// `StartTLS.beginEstablishment`); balanced on every exit path.
    private func establish(_ connection: NWConnection) async throws {
        guard tlsMode == .starttls else { return try await start(connection) }
        await StartTLS.beginEstablishment(serverName: host)
        do {
            try await start(connection)
            await StartTLS.endEstablishment()
        } catch {
            await StartTLS.endEstablishment()
            throw error
        }
    }

    /// Connect timeout — same defect (and fix) as IMAPClient.start: an
    /// unreachable host parks NWConnection in `.waiting` forever, so a send
    /// attempted during a network flap hung silently instead of failing.
    private func start(_ connection: NWConnection) async throws {
        let host = self.host, timeout = self.timeout, mode = self.tlsMode
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "smtp.connect")
            var resumed = false
            func finish(_ result: Result<Void, Error>) {
                guard !resumed else { return }
                resumed = true
                connection.stateUpdateHandler = nil
                cont.resume(with: result)
            }
            connection.stateUpdateHandler = { state in
                queue.async {
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error):
                        // A STARTTLS framer refusal (no capability / tagged
                        // refusal / prelude violation) deserves better than a
                        // bare errno — and must say credentials never left.
                        finish(.failure(mode == .starttls && StartTLS.isNegotiationFailure(error)
                                        ? SMTPError.starttlsUnavailable(host) : error))
                    case .cancelled: finish(.failure(SMTPError.connectionClosed))
                    case .waiting(let error):
                        // A STARTTLS negotiation refusal surfaces as .waiting
                        // (NWConnection retries establishment) — but it is
                        // deterministic; retrying can't fix a server that
                        // won't do TLS. Fail now with the real cause instead
                        // of burning the connect deadline on a generic error.
                        if mode == .starttls && StartTLS.isNegotiationFailure(error) {
                            connection.cancel()
                            finish(.failure(SMTPError.starttlsUnavailable(host)))
                        } else if mode == .starttls && StartTLS.isTLSFailure(error) {
                            // A rejected certificate is deterministic too —
                            // surface the TLS error, never a generic timeout
                            // (the 2026-07 iCloud field failure).
                            connection.cancel()
                            finish(.failure(error))
                        }
                        // Other .waiting causes keep retrying until the deadline.
                    default: break
                    }
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                guard !resumed else { return }
                connection.cancel()
                finish(.failure(SMTPError.connectTimeout(host)))
            }
            connection.start(queue: queue)
        }
    }

    // MARK: - Payload

    /// Normalize to CRLF, dot-stuff, and terminate with the lone-dot sentinel.
    private func dataPayload(_ message: String) -> String {
        let normalized = message
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let stuffed = normalized
            .components(separatedBy: "\r\n")
            .map { $0.hasPrefix(".") ? "." + $0 : $0 }
            .joined(separator: "\r\n")
        return (stuffed.hasSuffix("\r\n") ? stuffed : stuffed + "\r\n") + ".\r\n"
    }

    private func base64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
}
