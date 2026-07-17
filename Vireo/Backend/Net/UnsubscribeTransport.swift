import Foundation
import Network

/// Which DNS answers the one-click unsubscribe POST. Unsubscribe endpoints are
/// typically marketing/tracking domains (Pardot, Mailchimp, SendGrid…), exactly
/// what network-wide ad blockers (Pi-hole, AdGuard Home) blackhole — so the
/// silent POST dies with "Could not connect to the server" while the rest of the
/// network hums along. Picking a public resolver routes ONLY Vireo's unsubscribe
/// requests around the local blocker, via DNS-over-HTTPS on that one connection
/// (Network.framework privacy context — SNI and certificate checks stay intact).
enum UnsubscribeDNS: String, CaseIterable, Identifiable {
    case system, cloudflare, google, quad9, custom

    static let storageKey = "pmUnsubscribeDNS"
    static let customURLKey = "pmUnsubscribeDoHURL"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system:     "System default"
        case .cloudflare: "Cloudflare (1.1.1.1)"
        case .google:     "Google (8.8.8.8)"
        case .quad9:      "Quad9 (9.9.9.9)"
        case .custom:     "Custom resolver…"
        }
    }

    /// The user's current choice (Settings ▸ Subscriptions).
    static var current: UnsubscribeDNS {
        UserDefaults.standard.string(forKey: storageKey).flatMap(UnsubscribeDNS.init) ?? .system
    }

    /// The DoH resolver for this choice — nil means "use the system path"
    /// (plain URLSession). Known resolvers carry literal server IPs so the DoH
    /// host itself never needs the (possibly filtering) system resolver.
    var resolver: NWParameters.PrivacyContext.ResolverConfiguration? {
        func endpoints(_ ips: [String]) -> [NWEndpoint] {
            ips.map { .hostPort(host: .init($0), port: 443) }
        }
        switch self {
        case .system:
            return nil
        case .cloudflare:
            return .https(URL(string: "https://cloudflare-dns.com/dns-query")!,
                          serverAddresses: endpoints(["1.1.1.1", "1.0.0.1"]))
        case .google:
            return .https(URL(string: "https://dns.google/dns-query")!,
                          serverAddresses: endpoints(["8.8.8.8", "8.8.4.4"]))
        case .quad9:
            return .https(URL(string: "https://dns.quad9.net/dns-query")!,
                          serverAddresses: endpoints(["9.9.9.9", "149.112.112.112"]))
        case .custom:
            return Self.customResolver(from: UserDefaults.standard.string(forKey: Self.customURLKey) ?? "")
        }
    }

    /// Parse the custom-resolver field: an `https://` URL is DNS-over-HTTPS; a
    /// bare host or IP (optionally `host:port`) is DNS-over-TLS, port 853 by
    /// default — which is what every public resolver speaks at its plain address
    /// (1.1.1.1, 8.8.8.8, 9.9.9.9…). Plain port-53 DNS can't be used here:
    /// Network.framework's per-connection resolver override is encrypted-only.
    /// Anything unparsable returns nil and the system path is used.
    static func customResolver(from raw: String) -> NWParameters.PrivacyContext.ResolverConfiguration? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.lowercased().hasPrefix("https://") {
            guard let url = URL(string: text), url.host != nil else { return nil }
            return .https(url, serverAddresses: [])
        }
        guard !text.contains("/"), !text.contains(" "), !text.contains("@") else { return nil }
        var host = text
        var port: UInt16 = 853
        // host:port — a single colon only, so an IPv6 literal (rare in a hand-typed
        // field) isn't mangled into host+port.
        if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            guard let parsed = UInt16(text[text.index(after: colon)...]) else { return nil }
            host = String(text[..<colon])
            port = parsed
        }
        guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return .tls(.hostPort(host: .init(host), port: nwPort), serverAddresses: [])
    }

    /// True when the custom entry names its resolver by HOSTNAME (or a DoH URL
    /// with one) — meaning that name itself needs one bootstrap lookup through
    /// the system resolver. False for bare-IP entries, which need no DNS at all.
    static func customEntryNeedsBootstrap(_ raw: String) -> Bool {
        guard customResolver(from: raw) != nil else { return false }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = text
        if text.lowercased().hasPrefix("https://") {
            guard let h = URL(string: text)?.host else { return false }
            host = h
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = String(text[..<colon])
        }
        return IPv4Address(host) == nil && IPv6Address(host) == nil
    }

    /// Short provenance note stored on the attempt ("via Cloudflare DNS") so the
    /// attempt log shows which resolver a result came through. Nil for system.
    var attemptNote: String? {
        switch self {
        case .system:     nil
        case .cloudflare: "via Cloudflare DNS"
        case .google:     "via Google DNS"
        case .quad9:      "via Quad9 DNS"
        case .custom:     "via custom resolver"
        }
    }
}

/// Minimal HTTP client over NWConnection for the one-click unsubscribe POST —
/// exists ONLY because URLSession cannot use a per-request DNS resolver. The
/// connection's privacy context requires encrypted name resolution with the
/// chosen DoH server as fallback, which is what routes around a local blocker.
/// One request per connection (`Connection: close`), redirects followed the way
/// URLSession would, response parsing kept lenient — we need the status code and
/// a diagnostic snippet, not a browser engine.
enum UnsubscribeHTTP {
    struct Response {
        var status: Int
        var headers: [String: String]   // keys lowercased
        var body: Data
    }

    enum FetchError: LocalizedError {
        case badURL
        case timeout
        case connection(String)
        case malformedResponse
        case tooManyRedirects

        var errorDescription: String? {
            switch self {
            case .badURL:            "Invalid unsubscribe URL."
            case .timeout:           "The unsubscribe server did not respond in time."
            case .connection(let s): s
            case .malformedResponse: "The unsubscribe server sent an unreadable response."
            case .tooManyRedirects:  "Too many redirects from the unsubscribe server."
            }
        }
    }

    static let maxRedirects = 3
    static let maxResponseBytes = 256 * 1024
    static let defaultTimeout: TimeInterval = 20

    /// RFC 8058 one-click POST through the given resolver, following redirects.
    static func post(_ url: URL, body: Data, contentType: String,
                     resolver: NWParameters.PrivacyContext.ResolverConfiguration,
                     timeout: TimeInterval = defaultTimeout) async throws -> Response {
        var method = "POST"
        var target = url
        var payload: Data? = body
        for _ in 0...maxRedirects {
            let resp = try await fetchOnce(method: method, url: target, body: payload,
                                           contentType: contentType, resolver: resolver, timeout: timeout)
            guard let action = redirectAction(status: resp.status, method: method),
                  let location = resp.headers["location"],
                  let next = URL(string: location, relativeTo: target) else { return resp }
            target = next.absoluteURL
            if action == .get { method = "GET"; payload = nil }
        }
        throw FetchError.tooManyRedirects
    }

    enum Redirect: Equatable { case get, resend }

    /// How to follow a redirect — mirrors URLSession: 301/302/303 turn a POST
    /// into a GET; 307/308 repeat the original method and body.
    static func redirectAction(status: Int, method: String) -> Redirect? {
        switch status {
        case 301, 302, 303: .get
        case 307, 308:      .resend
        default:            nil
        }
    }

    // MARK: - Single exchange

    private static func fetchOnce(method: String, url: URL, body: Data?, contentType: String,
                                  resolver: NWParameters.PrivacyContext.ResolverConfiguration,
                                  timeout: TimeInterval) async throws -> Response {
        guard let host = url.host, !host.isEmpty else { throw FetchError.badURL }
        let scheme = url.scheme?.lowercased() ?? "https"
        let port = UInt16(url.port ?? (scheme == "http" ? 80 : 443))
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw FetchError.badURL }

        let params: NWParameters = scheme == "http" ? .tcp : .tls
        let privacy = NWParameters.PrivacyContext(description: "vireo-unsubscribe")
        privacy.requireEncryptedNameResolution(true, fallbackResolver: resolver)
        params.setPrivacyContext(privacy)

        let request = requestBytes(method: method, url: url, host: host, port: port,
                                   defaultPort: scheme == "http" ? 80 : 443,
                                   body: body, contentType: contentType)

        let raw: Data = try await withCheckedThrowingContinuation { cont in
            let conn = NWConnection(host: .init(host), port: nwPort, using: params)
            let finished = Locked(false)
            let received = Locked(Data())
            func finish(_ result: Result<Data, Error>) {
                guard finished.swap(true) == false else { return }
                conn.cancel()
                cont.resume(with: result)
            }
            func readLoop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { chunk, _, isComplete, error in
                    var total = 0
                    if let chunk { total = received.append(chunk) }
                    if isComplete || total >= maxResponseBytes {
                        finish(.success(received.snapshot()))
                    } else if let error {
                        // Bytes already in hand beat a transport error — servers
                        // often slam the connection right after the response.
                        let data = received.snapshot()
                        if data.isEmpty { finish(.failure(FetchError.connection(error.localizedDescription))) }
                        else { finish(.success(data)) }
                    } else {
                        readLoop()
                    }
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: request, completion: .contentProcessed { error in
                        if let error { finish(.failure(FetchError.connection(error.localizedDescription))) }
                    })
                    readLoop()
                case .failed(let error):
                    finish(.failure(FetchError.connection(error.localizedDescription)))
                case .waiting(let error):
                    // No usable path (blocked / unreachable) — fail fast.
                    finish(.failure(FetchError.connection(error.localizedDescription)))
                default:
                    break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(FetchError.timeout))
            }
        }
        return try parse(raw)
    }

    static func requestBytes(method: String, url: URL, host: String, port: UInt16,
                             defaultPort: Int, body: Data?, contentType: String) -> Data {
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query { path += "?\(query)" }
        let hostHeader = Int(port) == defaultPort ? host : "\(host):\(port)"
        var head = "\(method) \(path) HTTP/1.1\r\n"
        head += "Host: \(hostHeader)\r\n"
        head += "User-Agent: Vireo\r\n"
        head += "Accept: */*\r\n"
        head += "Connection: close\r\n"
        if let body {
            head += "Content-Type: \(contentType)\r\n"
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "\r\n"
        var out = Data(head.utf8)
        if let body { out.append(body) }
        return out
    }

    // MARK: - Response parsing (lenient — status + headers + best-effort body)

    static func parse(_ raw: Data) throws -> Response {
        guard let headerEnd = raw.range(of: Data("\r\n\r\n".utf8)) else { throw FetchError.malformedResponse }
        let headText = String(decoding: raw[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = headText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let statusLine = lines.first else { throw FetchError.malformedResponse }
        // "HTTP/1.1 200 OK" — the second token is the code.
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else {
            throw FetchError.malformedResponse
        }
        lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { headers[key] = value }
        }
        var body = raw[headerEnd.upperBound...]
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true,
           let decoded = dechunk(Data(body)) {
            body = decoded[...]
        }
        return Response(status: status, headers: headers, body: Data(body))
    }

    /// Strip chunked transfer framing so the diagnostic snippet reads as the
    /// server's actual text. Lenient: any surprise returns nil and the caller
    /// keeps the raw bytes — a snippet with hex chunk sizes still beats nothing.
    static func dechunk(_ data: Data) -> Data? {
        var out = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while index < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else { return nil }
            let sizeText = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
            if size == 0 { return out }
            let bodyStart = lineEnd.upperBound
            guard let bodyEnd = data.index(bodyStart, offsetBy: size, limitedBy: data.endIndex) else {
                // Truncated capture (we cap reads) — keep what we have.
                out.append(data[bodyStart...])
                return out
            }
            out.append(data[bodyStart..<bodyEnd])
            index = data.index(bodyEnd, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return out
    }
}

/// Thread-safe append buffer for the receive loop.
private extension Locked where Value == Data {
    /// Append and return the new total byte count.
    func append(_ chunk: Data) -> Int {
        var total = 0
        mutate { data in data.append(chunk); total = data.count }
        return total
    }
    func snapshot() -> Data {
        var copy = Data()
        mutate { copy = $0 }
        return copy
    }
}
