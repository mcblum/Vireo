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
    case system, cloudflare, google, quad9

    static let storageKey = "pmUnsubscribeDNS"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system:     "System default"
        case .cloudflare: "Cloudflare (1.1.1.1)"
        case .google:     "Google (8.8.8.8)"
        case .quad9:      "Quad9 (9.9.9.9)"
        }
    }

    /// The user's current choice (Settings ▸ Subscriptions). Unknown stored
    /// values (e.g. the briefly-shipped "custom") fall back to system.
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
        }
    }

    /// Short provenance note stored on the attempt ("via Cloudflare DNS") so the
    /// attempt log shows which resolver a result came through. Nil for system.
    var attemptNote: String? {
        switch self {
        case .system:     nil
        case .cloudflare: "via Cloudflare DNS"
        case .google:     "via Google DNS"
        case .quad9:      "via Quad9 DNS"
        }
    }
}

/// The user's blocked-page webhook (Settings ▸ Subscriptions): called — only on
/// an explicit click in the blocked sheet, never silently — when a DNS filter
/// blackholes an unsubscribe page, so home automation (n8n, Home Assistant, a
/// Pi-hole API script) can whitelist the domain; the sheet then polls until the
/// host resolves and opens the page in the browser. Typing the URL here IS the
/// egress authorization (the workflow-webhook model). Plain system DNS on
/// purpose: the webhook target is typically ON the filtered LAN.
enum UnsubscribeWebhook {
    static let storageKey = "pmUnsubscribeBlockedWebhook"

    /// The configured endpoint, or nil when unset/invalid. http(s) only.
    static var url: URL? {
        let raw = UserDefaults.standard.string(forKey: storageKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else { return nil }
        return url
    }

    /// The exact request the webhook receives — shown in Settings ▸
    /// Subscriptions so an endpoint can be built against it without reading
    /// Vireo's source. A test pins its keys to `UnsubscribeEngine.blockedWebhookPayload`.
    static let payloadExample = """
    POST <your webhook URL>
    Content-Type: application/json

    {
      "event": "unsubscribe-page-blocked",
      "host": "pages.example.com",
      "sender": "news@example.com",
      "url": "https://pages.example.com/unsubscribe?token=abc123"
    }
    """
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

    /// Plain GET of an unsubscribe page through the given resolver — the
    /// blocked-page sheet's "fetch it for me" action, for targets with no RFC
    /// 8058 one-click promise. Same connection/redirect/parse machinery as the
    /// POST; many header-derived unsubscribe links complete on a bare GET.
    static func get(_ url: URL,
                    resolver: NWParameters.PrivacyContext.ResolverConfiguration,
                    timeout: TimeInterval = defaultTimeout) async throws -> Response {
        var target = url
        for _ in 0...maxRedirects {
            let resp = try await fetchOnce(method: "GET", url: target, body: nil,
                                           contentType: "", resolver: resolver, timeout: timeout)
            guard redirectAction(status: resp.status, method: "GET") != nil,
                  let location = resp.headers["location"],
                  let next = URL(string: location, relativeTo: target) else { return resp }
            target = next.absoluteURL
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

/// Detects a local DNS filter blackholing a host BEFORE we hand the URL to the
/// browser: Pi-hole's default "null blocking" answers `0.0.0.0`/`::` (some
/// blockers use loopback), and NXDOMAIN-style blocking (Pi-hole's "nxdomain"
/// mode, Unbound `local-zone … static`) answers name-not-found for a domain
/// that publicly exists. A browser tab opened on such a host dies with a
/// connection error the user can't interpret. Transient resolver FAILURE is
/// not "blocked" — offline should still take the normal browser path (and
/// fail there honestly).
enum UnsubscribePreflight {
    /// What the system resolver said about a host — the raw material for the
    /// blocked verdict, kept separate so the classification stays pure.
    enum Lookup: Equatable {
        case answers([String])   // resolved to these A/AAAA addresses
        case nxdomain            // authoritative "no such name" (EAI_NONAME)
        case failure             // transient resolver trouble — not evidence
    }

    /// True when the system resolver's answer means "a DNS filter killed this
    /// host": every returned address is a blackhole, or the name NXDOMAINs.
    static func hostBlackholed(_ host: String) async -> Bool {
        blockedVerdict(systemLookup: await systemLookup(host))
    }

    /// The verdict itself. Pure so tests can pin every branch: blackhole
    /// answers and NXDOMAIN are blocks; real answers, mixed answers, empty
    /// answer sets, and transient failures are not.
    static func blockedVerdict(systemLookup lookup: Lookup) -> Bool {
        switch lookup {
        case .answers(let ips): return !ips.isEmpty && ips.allSatisfy(isBlackholeAddress)
        case .nxdomain:         return true
        case .failure:          return false
        }
    }

    /// A blackhole answer: unspecified (0.0.0.0 / ::) or loopback (127/8 / ::1).
    /// Pure so tests can pin the classification.
    static func isBlackholeAddress(_ ip: String) -> Bool {
        if ip == "0.0.0.0" || ip == "::" || ip == "::1" { return true }
        if ip.hasPrefix("127.") { return true }
        return false
    }

    /// The system resolver's A/AAAA answers (or NXDOMAIN/failure), as strings.
    /// Blocking getaddrinfo runs off the cooperative pool.
    private static func systemLookup(_ host: String) async -> Lookup {
        await Task.detached(priority: .userInitiated) { () -> Lookup in
            var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC,
                                 ai_socktype: SOCK_STREAM, ai_protocol: 0,
                                 ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, nil, &hints, &result)
            guard status == 0, let first = result else {
                return status == EAI_NONAME ? .nxdomain : .failure
            }
            defer { freeaddrinfo(first) }
            var out: [String] = []
            var node: UnsafeMutablePointer<addrinfo>? = first
            while let info = node {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen,
                               &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    out.append(String(cString: buffer))
                }
                node = info.pointee.ai_next
            }
            return .answers(out)
        }.value
    }
}

// MARK: - Redirect-chain preflight

extension UnsubscribePreflight {
    /// Unsubscribe links are typically CLICK TRACKERS (`clicks-paws.chewy.com`)
    /// that 30x to the sender's real marketing domain (`paws.chewy.com`) — and
    /// it's the LANDING domain DNS filters block, so the tracker itself
    /// preflights clean and the browser still dies (field incident 2026-07-19,
    /// the Chewy mail). Walk the redirect chain with HEAD requests over SYSTEM
    /// DNS — the same lookups the browser is about to make; the user's click
    /// already authorized reaching these hosts — and report what the browser
    /// is about to experience:
    ///
    /// - `.blocked(hop)` — a hop the DNS filter kills → divert to the sheet.
    /// - `.pageLoads(status)` — the terminal hop answered 2xx: the page
    ///   VERIFIABLY loads (owner's ruling 2026-07-19: that's enough to toggle
    ///   the row unsubscribed, optimistically and labeled as such). Servers
    ///   that refuse HEAD (405/501 — common on unsubscribe pages) are retried
    ///   once with a status-only GET whose body is abandoned unread.
    /// - `.unverified` — anything else (timeouts, TLS trouble, 4xx/5xx, too
    ///   many hops): FAIL-OPEN — hand off to the browser without claiming
    ///   anything, exactly as before.
    enum HandOffProbeResult: Equatable {
        case blocked(URL)
        case pageLoads(Int)
        case unverified
    }

    static let maxRedirectHops = 5
    private static let hopTimeout: TimeInterval = 5

    static func probeHandOff(from url: URL) async -> HandOffProbeResult {
        let session = URLSession(configuration: .ephemeral,
                                 delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var current = url
        var method = "HEAD"
        var hops = 0
        while hops <= maxRedirectHops {
            do {
                let (status, location) = try await hopStatus(session, url: current, method: method)
                switch hopStep(status: status, hasLocation: location != nil, isHEAD: method == "HEAD") {
                case .verified(let code):
                    return .pageLoads(code)
                case .retryAsGET:
                    method = "GET"   // same hop, once — hopStep never asks again for GET
                case .follow:
                    guard let next = nextHop(status: status, location: location, base: current) else {
                        return .unverified
                    }
                    if let host = next.host, await hostBlackholed(host) { return .blocked(next) }
                    current = next
                    method = "HEAD"
                    hops += 1
                case .unverified:
                    return .unverified
                }
            } catch let e as URLError where e.code == .cannotFindHost {
                return .blocked(current)   // resolver killed this hop under our feet
            } catch {
                return .unverified         // fail-open on anything else
            }
        }
        return .unverified
    }

    /// One hop's disposition from its HTTP answer. Pure (tests pin it):
    /// 2xx verifies the page; a genuine redirect (3xx + Location, 304 is a
    /// cache answer not a hop) continues the walk; 405/501 on HEAD retries the
    /// hop with a status-only GET; everything else ends the probe unverified.
    enum HopStep: Equatable {
        case verified(Int)
        case follow
        case retryAsGET
        case unverified
    }
    static func hopStep(status: Int, hasLocation: Bool, isHEAD: Bool) -> HopStep {
        if (200..<300).contains(status) { return .verified(status) }
        if (300...399).contains(status), status != 304, hasLocation { return .follow }
        if isHEAD, status == 405 || status == 501 { return .retryAsGET }
        return .unverified
    }

    /// One request's status + Location. GET is STATUS-ONLY: the response body
    /// is abandoned unread (the task cancels after the headers arrive), so the
    /// fallback for HEAD-refusing servers sends nothing more than the browser
    /// was about to and reads nothing at all.
    private static func hopStatus(_ session: URLSession, url: URL,
                                  method: String) async throws -> (status: Int, location: String?) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = hopTimeout
        if method == "GET" {
            let (bytes, resp) = try await session.bytes(for: req)
            bytes.task.cancel()
            guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (http.statusCode, http.value(forHTTPHeaderField: "Location"))
        }
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (http.statusCode, http.value(forHTTPHeaderField: "Location"))
    }

    /// One redirect hop, resolved against the current URL. Pure (tests pin
    /// it): only genuine 3xx-with-Location responses continue the chain, 304
    /// isn't a redirect, and only http(s) targets are followable.
    static func nextHop(status: Int, location: String?, base: URL) -> URL? {
        guard (300...399).contains(status), status != 304,
              let location, !location.isEmpty,
              let next = URL(string: location, relativeTo: base)?.absoluteURL,
              let scheme = next.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return next
    }

    /// Refuses WKWebView-less URLSession's automatic redirect following so
    /// each hop's Location surfaces to the walker (and each hop's DNS verdict
    /// is checked BEFORE any request goes to it).
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
