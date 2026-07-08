import Foundation
import Network

/// Minimal SMTP-over-implicit-TLS submission client (e.g. smtp.gmail.com:465).
/// Speaks just enough of the protocol to authenticate (AUTH LOGIN) and submit a
/// single message. Built on Network.framework so it needs only the
/// network.client entitlement.
actor SMTPClient {
    enum SMTPError: LocalizedError {
        case connectionClosed
        case unexpectedReply(expected: String, got: String)
        case connectTimeout(String)
        var errorDescription: String? {
            switch self {
            case .connectionClosed: return "The server closed the connection."
            case .unexpectedReply(let e, let g): return "Expected \(e), got: \(g.trimmingCharacters(in: .whitespacesAndNewlines))"
            case .connectTimeout(let host): return "Couldn't reach \(host) — the connection timed out."
            }
        }
    }

    private let host: String
    private let port: UInt16
    private var conn: NWConnection?
    private var buffer = Data()

    init(host: String, port: UInt16) { self.host = host; self.port = port }

    enum Auth {
        case login(password: String)
        case xoauth2(accessToken: String)
    }

    /// Verify credentials only — EHLO + AUTH + QUIT, no message sent.
    func verify(username: String, auth: Auth) async throws {
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: port)!,
                                      using: .tls)
        conn = connection
        defer { connection.cancel() }
        try await start(connection)
        try await expect("220")
        try await send("EHLO Vireo"); try await expect("250")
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
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: port)!,
                                      using: .tls)
        conn = connection
        defer { connection.cancel() }

        try await start(connection)
        try await expect("220")                                   // greeting
        try await send("EHLO Vireo");        try await expect("250")
        try await authenticate(username: username, auth: auth)
        try await send("MAIL FROM:<\(from)>");  try await expect("250")
        for rcpt in recipients {
            try await send("RCPT TO:<\(rcpt)>"); try await expect("250")
        }
        try await send("DATA");                 try await expect("354")
        try await sendRaw(dataPayload(message)); try await expect("250")
        try await send("QUIT")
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

    /// Read one (possibly multi-line) reply and assert its code prefix.
    private func expect(_ code: String) async throws {
        let reply = try await readReply()
        let finalLine = reply.split(separator: "\r\n").last.map(String.init) ?? reply
        guard finalLine.hasPrefix(code) else {
            throw SMTPError.unexpectedReply(expected: code, got: reply)
        }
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

    /// Connect timeout — same defect (and fix) as IMAPClient.start: an
    /// unreachable host parks NWConnection in `.waiting` forever, so a send
    /// attempted during a network flap hung silently instead of failing.
    private func start(_ connection: NWConnection, timeout: TimeInterval = IMAPClient.connectTimeout) async throws {
        let host = self.host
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
                    case .failed(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(SMTPError.connectionClosed))
                    // .waiting keeps retrying until the deadline below.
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
