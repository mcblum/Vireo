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
        /// Connected, then the server went silent mid-dialogue (see `ioTimeout`).
        case responseTimeout(String)
        /// The whole message was handed over, but the server's final verdict
        /// never arrived (silence, a hang-up, a socket error) — it may or may
        /// not have been accepted.
        case deliveryUnconfirmed(String)
        case starttlsUnavailable(String)
        var errorDescription: String? {
            switch self {
            case .connectionClosed: return "The server closed the connection."
            case .unexpectedReply(let e, let g): return "Expected \(e), got: \(g.trimmingCharacters(in: .whitespacesAndNewlines))"
            case .connectTimeout(let host): return "Couldn't reach \(host) — the connection timed out."
            case .responseTimeout(let host): return "\(host) stopped responding — the connection timed out."
            // No "check your Sent folder": for most servers Vireo files the
            // Sent copy itself, and only after a CONFIRMED send — so an empty
            // Sent folder says nothing here, and saying otherwise invites the
            // duplicate this error exists to prevent.
            case .deliveryUnconfirmed(let host): return "\(host) took the message but never confirmed it, so it may already have been sent. Vireo didn't file a Sent copy, so an empty Sent folder doesn't mean it failed. Sending it again could deliver it twice."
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
    /// scripted-socket suite must not wait out the production deadline), and
    /// so are the two reply deadlines below.
    private let timeout: TimeInterval
    private let ioTimeout: TimeInterval
    private let finalReplyTimeout: TimeInterval
    /// TEST SEAM — see `isLoopbackHost`. Never set by app code.
    private let plaintextLoopbackForTesting: Bool
    init(host: String, port: UInt16, tlsMode: TLSMode = .implicitTLS,
         connectTimeout: TimeInterval = IMAPClient.connectTimeout,
         ioTimeout: TimeInterval = SMTPClient.ioTimeout,
         finalReplyTimeout: TimeInterval = SMTPClient.finalReplyTimeout,
         plaintextLoopbackForTesting: Bool = false) {
        self.host = host; self.port = port; self.tlsMode = tlsMode; self.timeout = connectTimeout
        self.ioTimeout = ioTimeout; self.finalReplyTimeout = finalReplyTimeout
        self.plaintextLoopbackForTesting = plaintextLoopbackForTesting
    }

    /// The send dialogue (what counts as sent, failed, or unconfirmed) is the
    /// part of this client where a mistake delivers a message twice, and the
    /// scripted loopback test server cannot speak TLS. So tests may ask for a
    /// plaintext transport — and ONLY toward the local machine: `open()`
    /// refuses the seam for any other host, so it cannot carry credentials
    /// off this Mac. No app code path sets it; real servers are TLS-only.
    nonisolated static func isLoopbackHost(_ host: String) -> Bool {
        ["127.0.0.1", "::1", "localhost"].contains(host.lowercased())
    }

    /// Read/write deadline for every exchange AFTER the connection is up —
    /// the same defect (and fix) as `IMAPClient.ioTimeout`: a server that goes
    /// silent mid-dialogue never completes an NWConnection read, so a send
    /// sat on "Sending…" until the app was quit. Two minutes per reply is
    /// well inside what RFC 5321 §4.5.3.2 asks a client to tolerate for
    /// ordinary commands while still failing in a time a person will wait.
    static let ioTimeout: TimeInterval = 120

    /// The reply to the END of the message data gets the RFC's full ten
    /// minutes: this is when the server scans and queues the message, and
    /// giving up early is the expensive mistake — the message may already be
    /// accepted, and a retry then sends it twice.
    static let finalReplyTimeout: TimeInterval = 600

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
        try? await send("QUIT")   // courtesy only — the credentials are already verified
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
        try await sendRaw(dataPayload(message))
        do {
            try await expect("250", within: finalReplyTimeout)
        } catch {
            throw Self.endOfDataFailure(error, host: host)
        }
        // The 250 above IS the send. QUIT is a courtesy on a session we are
        // about to drop anyway: a server that hangs up first, or a goodbye
        // that times out, must never turn an accepted message into "Send
        // failed" — the retry that follows delivers it twice, and the Sent
        // copy is only filed when this returns.
        try? await send("QUIT")
    }

    /// What a failure to read the reply to the END of the message data means.
    /// Only the server SAYING no is a failed send (`unexpectedReply`: it
    /// answered, and the answer wasn't 250). Anything else — silence, a
    /// hang-up, a socket error — leaves the outcome unknown: the server holds
    /// the whole message and we never learned what it did with it. Reporting
    /// that as unconfirmed makes a retry a decision instead of a reflex that
    /// sends twice. Nonisolated + pure so tests can pin it.
    nonisolated static func endOfDataFailure(_ error: Error, host: String) -> Error {
        if case SMTPError.unexpectedReply = error { return error }
        return SMTPError.deliveryUnconfirmed(host)
    }

    // MARK: - Session establishment

    /// Connect and EHLO, leaving the session ready for AUTH. In STARTTLS mode
    /// the `SMTPStartTLSFramer` conducts the plaintext prelude (greeting,
    /// EHLO, STARTTLS) during connection establishment and the connection is
    /// only ready once TLS is up — so this method never touches the plaintext
    /// channel; it EHLOs again on the encrypted channel (RFC 3207 §4.2 voids
    /// the pre-TLS EHLO state) and only then can AUTH follow.
    private func open() async throws -> NWConnection {
        let parameters: NWParameters
        if plaintextLoopbackForTesting {
            // Fail closed: the seam must never reach a real server.
            guard Self.isLoopbackHost(host) else { throw SMTPError.connectionClosed }
            parameters = .tcp
        } else {
            parameters = tlsMode == .starttls ? StartTLS.smtpParameters() : .tls
        }
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: port)!,
                                      using: parameters)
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
        let data = Data(s.utf8)
        // Grows with the payload: the message body is handed over in one piece.
        try await conn.send(data, within: IODeadline.sendDeadline(byteCount: data.count, base: ioTimeout),
                            timeoutError: SMTPError.responseTimeout(host))
    }

    /// Read one (possibly multi-line) reply, assert its code prefix, and
    /// return it. `within` overrides the per-chunk deadline (`ioTimeout`).
    @discardableResult
    private func expect(_ code: String, within deadline: TimeInterval? = nil) async throws -> String {
        let reply = try await readReply(within: deadline ?? ioTimeout)
        let finalLine = reply.split(separator: "\r\n").last.map(String.init) ?? reply
        guard finalLine.hasPrefix(code) else {
            throw SMTPError.unexpectedReply(expected: code, got: reply)
        }
        return reply
    }

    private func readReply(within deadline: TimeInterval) async throws -> String {
        while true {
            if let s = String(data: buffer, encoding: .utf8), Self.isComplete(s) {
                buffer.removeAll()
                return s
            }
            buffer.append(try await receiveChunk(within: deadline))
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

    private func receiveChunk(within deadline: TimeInterval) async throws -> Data {
        guard let conn else { throw SMTPError.connectionClosed }
        return try await conn.receive(within: deadline,
                                      timeoutError: SMTPError.responseTimeout(host),
                                      closedError: SMTPError.connectionClosed)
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
