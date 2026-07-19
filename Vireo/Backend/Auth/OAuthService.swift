import Foundation
import CryptoKit
import Network
import AppKit

/// Gmail OAuth 2.0 for desktop apps: Authorization Code + PKCE with a loopback
/// redirect. Yields a refresh token (stored in Keychain) and mints short-lived
/// access tokens for IMAP/SMTP XOAUTH2.
actor OAuthService {
    enum OAuthError: LocalizedError {
        case listener(String), browser, noCode, token(String)
        var errorDescription: String? {
            switch self {
            case .listener(let s): return "Local listener failed: \(s)"
            case .browser: return "Couldn't open the browser."
            case .noCode: return "No authorization code returned."
            case .token(let s): return "Token request failed: \(s)"
            }
        }
    }

    private static let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    private let tokenEndpoint = "https://oauth2.googleapis.com/token"
    private static let scope = "https://mail.google.com/"

    /// Refresh-token Keychain service.
    static let refreshService = "Vireo-oauth-refresh"
    /// Pre-rebrand service name; read-only fallback so existing logins survive the
    /// PureMail → Vireo rename (the on-disk token migrates with the support dir; this
    /// covers installs whose token only ever lived in the Keychain bootstrap).
    static let legacyRefreshService = "PureMail-oauth-refresh"

    // MARK: - Interactive sign-in

    /// Run the consent flow; returns the refresh token (also stored in Keychain
    /// under `email`).
    @discardableResult
    func signIn(email: String, clientID: String, clientSecret: String) async throws -> String {
        let verifier = Self.randomURLSafe(64)
        let challenge = Self.codeChallenge(verifier)
        // CSRF `state` nonce (RFC 6749 §10.12): the redirect that comes back to
        // the loopback listener must echo it, or its code is refused — a forged
        // redirect (login CSRF: attacker plants THEIR code so mail gets synced
        // into an account they read) can't know the nonce.
        let state = Self.randomURLSafe(32)

        let (port, codeTask) = try await startLoopback(expectedState: state)
        let redirect = "http://127.0.0.1:\(port)"

        guard let url = Self.authRequestURL(clientID: clientID, redirect: redirect,
                                            challenge: challenge, email: email, state: state),
              NSWorkspace.shared.open(url) else { throw OAuthError.browser }

        let code = try await codeTask.value
        let tokens = try await exchange(grant: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirect,
            "client_id": clientID,
            "client_secret": clientSecret,
            "code_verifier": verifier,
        ])
        guard let refresh = tokens.refreshToken else {
            throw OAuthError.token("No refresh token (revoke prior grant and retry).")
        }
        try Keychain.set(refresh, account: email, service: Self.refreshService)
        Self.writeRefresh(refresh, email: email)   // also keep a 0600 file so sync never reads the Keychain
        return refresh
    }

    /// Mint a fresh access token from the stored refresh token.
    func accessToken(email: String, clientID: String, clientSecret: String) async throws -> String {
        guard let refresh = try Self.refreshToken(email: email) else {
            throw OAuthError.token("Not signed in (no refresh token for \(email)).")
        }
        let tokens = try await exchange(grant: [
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": clientID,
            "client_secret": clientSecret,
        ])
        return tokens.accessToken
    }

    // MARK: - Refresh-token storage (0600 file, Keychain-bootstrapped)
    //
    // The refresh token mints an access token on every sync. Reading it from the
    // Keychain each time prompts on a self-signed dev build (and "Always Allow"
    // won't stick) — same problem the password accounts hit. So it lives in a 0600
    // file the app reads directly; the Keychain stays the canonical store and the
    // one-time bootstrap source for an account that signed in before this existed.

    private static func refreshURL(email: String) -> URL {
        let safe = String(email.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        let dir = BundledTools.supportDirectory.appendingPathComponent("tokens", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("\(safe).refresh")
    }

    private static func writeRefresh(_ token: String, email: String) {
        let url = refreshURL(email: email)
        try? token.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// The refresh token — file first (no prompt), Keychain as the one-time bootstrap.
    private static func refreshToken(email: String) throws -> String? {
        let url = refreshURL(email: email)
        if let fromFile = (try? String(contentsOf: url, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !fromFile.isEmpty {
            return fromFile
        }
        var keychainToken = try Keychain.get(account: email, service: refreshService)
        if keychainToken == nil {   // rebrand fallback: read the pre-Vireo service once
            keychainToken = try Keychain.get(account: email, service: legacyRefreshService)
        }
        guard let fromKeychain = keychainToken, !fromKeychain.isEmpty else { return nil }
        writeRefresh(fromKeychain, email: email)   // seed the file → future reads skip the Keychain
        return fromKeychain
    }

    /// The base64 SASL XOAUTH2 token for AUTH XOAUTH2.
    nonisolated static func xoauth2(user: String, accessToken: String) -> String {
        let raw = "user=\(user)\u{01}auth=Bearer \(accessToken)\u{01}\u{01}"
        return Data(raw.utf8).base64EncodedString()
    }

    // MARK: - Token endpoint

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        var accessToken: String { access_token }
        var refreshToken: String? { refresh_token }
    }

    private func exchange(grant: [String: String]) async throws -> TokenResponse {
        var req = URLRequest(url: URL(string: tokenEndpoint)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = grant.map { "\($0.key)=\(Self.formEncode($0.value))" }.joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw OAuthError.token(String(decoding: data, as: UTF8.self))
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    // MARK: - Loopback listener

    /// Listener parameters pinned to 127.0.0.1 with an OS-assigned ephemeral
    /// port — the redirect listener must never accept connections from other
    /// hosts on the network (same pinning as `MCPServer`). Internal (not
    /// private) so OAuthServiceTests can assert the pin and live-bind it.
    static func loopbackListenerParameters() -> NWParameters {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        return params
    }

    /// Start an HTTP listener on an ephemeral loopback port. Returns the port and
    /// a task that resolves to the `code` query param once a redirect carrying
    /// the expected `state` nonce arrives.
    private func startLoopback(expectedState: String) async throws -> (UInt16, Task<String, Error>) {
        let listener = try NWListener(using: Self.loopbackListenerParameters())
        let box = CodeBox()
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let code = Self.code(fromRedirect: request, expectedState: expectedState)
                let body = "<html><body style='font:15px -apple-system'>You can close this window and return to Vireo.</body></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
                box.resolve(code)
            }
        }
        listener.start(queue: .global())
        // Wait for the OS-assigned port.
        for _ in 0..<50 {
            if let port = listener.port?.rawValue, port != 0 {
                let task = Task<String, Error> {
                    let code = await box.wait()
                    listener.cancel()
                    guard let code else { throw OAuthError.noCode }
                    return code
                }
                return (port, task)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        listener.cancel()
        throw OAuthError.listener("no port assigned")
    }

    /// The consent-page URL. Internal so tests can pin that PKCE and the CSRF
    /// `state` nonce ride every authorization request.
    static func authRequestURL(clientID: String, redirect: String, challenge: String,
                               email: String, state: String) -> URL? {
        var comps = URLComponents(string: authEndpoint)!
        comps.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent"),
            .init(name: "login_hint", value: email),
            .init(name: "state", value: state),
        ]
        return comps.url
    }

    /// The `code` from a loopback redirect request — but ONLY when the request
    /// echoes the `state` nonce this sign-in generated. A redirect without the
    /// nonce (login CSRF, or any other local page poking the listener) yields
    /// nil, exactly like a redirect with no code at all. Internal for tests.
    static func code(fromRedirect request: String, expectedState: String) -> String? {
        guard let line = request.split(separator: "\r\n").first,
              let pathPart = line.split(separator: " ").dropFirst().first,
              let comps = URLComponents(string: "http://x\(pathPart)") else { return nil }
        let items = comps.queryItems ?? []
        guard items.first(where: { $0.name == "state" })?.value == expectedState else { return nil }
        return items.first(where: { $0.name == "code" })?.value
    }

    // MARK: - PKCE helpers

    private static func randomURLSafe(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return base64URL(Data(bytes))
    }
    private static func codeChallenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    private static func formEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }
}

/// One-shot async box for the redirect code.
private final class CodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String??
    private var continuation: CheckedContinuation<String?, Never>?

    func resolve(_ code: String?) {
        lock.lock()
        if let cont = continuation { continuation = nil; lock.unlock(); cont.resume(returning: code); return }
        value = .some(code); lock.unlock()
    }
    func wait() async -> String? {
        await withCheckedContinuation { cont in
            lock.lock()
            if let v = value { lock.unlock(); cont.resume(returning: v); return }
            continuation = cont; lock.unlock()
        }
    }
}
