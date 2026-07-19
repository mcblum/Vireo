import XCTest
@testable import Vireo

/// 0.0.48 unsubscribe upgrades: DoH-routed one-click transport (HTTP parsing +
/// redirect policy), body-link harvesting, click matching, and the
/// Subscriptions-tab state filter. Everything here is pure logic — the live
/// network path is exercised by hand against a real endpoint.
final class UnsubscribeRoutingTests: XCTestCase {

    // MARK: - HTTP response parsing

    func testParsesStatusHeadersAndBody() throws {
        let raw = Data("HTTP/1.1 202 Accepted\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok".utf8)
        let resp = try UnsubscribeHTTP.parse(raw)
        XCTAssertEqual(resp.status, 202)
        XCTAssertEqual(resp.headers["content-type"], "text/plain")
        XCTAssertEqual(String(decoding: resp.body, as: UTF8.self), "ok")
    }

    func testParsesChunkedBody() throws {
        let raw = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\ndone\r\n0\r\n\r\n".utf8)
        let resp = try UnsubscribeHTTP.parse(raw)
        XCTAssertEqual(String(decoding: resp.body, as: UTF8.self), "done")
    }

    func testMalformedResponseThrows() {
        XCTAssertThrowsError(try UnsubscribeHTTP.parse(Data("not http at all".utf8)))
        XCTAssertThrowsError(try UnsubscribeHTTP.parse(Data("BANANA 200\r\n\r\n".utf8)))
    }

    func testDechunkLenientOnGarbage() {
        // Garbage chunk framing → nil (caller keeps raw bytes for the snippet).
        XCTAssertNil(UnsubscribeHTTP.dechunk(Data("zzzz\r\nbody".utf8)))
        // Truncated final chunk keeps what arrived.
        let truncated = UnsubscribeHTTP.dechunk(Data("ff\r\nshort".utf8))
        XCTAssertEqual(truncated.map { String(decoding: $0, as: UTF8.self) }, "short")
    }

    // MARK: - Redirect policy (mirrors URLSession)

    func testRedirectPolicy() {
        XCTAssertEqual(UnsubscribeHTTP.redirectAction(status: 301, method: "POST"), .get)
        XCTAssertEqual(UnsubscribeHTTP.redirectAction(status: 303, method: "POST"), .get)
        XCTAssertEqual(UnsubscribeHTTP.redirectAction(status: 307, method: "POST"), .resend)
        XCTAssertEqual(UnsubscribeHTTP.redirectAction(status: 308, method: "POST"), .resend)
        XCTAssertNil(UnsubscribeHTTP.redirectAction(status: 200, method: "POST"))
        XCTAssertNil(UnsubscribeHTTP.redirectAction(status: 404, method: "POST"))
    }

    func testRequestBytesShape() {
        let url = URL(string: "https://pages.example.net/unsub/123?t=abc")!
        let body = Data("List-Unsubscribe=One-Click".utf8)
        let bytes = UnsubscribeHTTP.requestBytes(method: "POST", url: url, host: "pages.example.net",
                                                 port: 443, defaultPort: 443, body: body,
                                                 contentType: "application/x-www-form-urlencoded")
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("POST /unsub/123?t=abc HTTP/1.1\r\n"))
        XCTAssertTrue(text.contains("Host: pages.example.net\r\n"), "default port stays out of the Host header")
        XCTAssertTrue(text.contains("Content-Length: \(body.count)\r\n"))
        XCTAssertTrue(text.contains("Connection: close\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nList-Unsubscribe=One-Click"))
    }

    // MARK: - DNS preference

    func testUnsubscribeDNSResolvers() {
        XCTAssertNil(UnsubscribeDNS.system.resolver)
        XCTAssertNotNil(UnsubscribeDNS.cloudflare.resolver)
        XCTAssertNotNil(UnsubscribeDNS.google.resolver)
        XCTAssertNotNil(UnsubscribeDNS.quad9.resolver)
        XCTAssertNil(UnsubscribeDNS.system.attemptNote)
        XCTAssertEqual(UnsubscribeDNS.cloudflare.attemptNote, "via Cloudflare DNS")
    }

    func testUnknownStoredPreferenceFallsBackToSystem() {
        // The briefly-shipped "custom" case (and any future junk) must decode
        // to the system path, not crash or wedge the picker.
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: UnsubscribeDNS.storageKey)
        defer { defaults.set(saved, forKey: UnsubscribeDNS.storageKey) }
        defaults.set("custom", forKey: UnsubscribeDNS.storageKey)
        XCTAssertEqual(UnsubscribeDNS.current, .system)
    }

    // MARK: - Body-link scanning

    func testScannerPrefersAnchorTextMatch() {
        let html = """
        <html><body>
        <a href="https://example.com/prefs?u=1">Manage preferences</a>
        <a href="https://example.com/bye?u=1">Unsubscribe</a>
        </body></html>
        """
        XCTAssertEqual(UnsubscribeLinkScanner.scan(html: html), "https://example.com/bye?u=1")
    }

    func testScannerFallsBackToHrefVocabulary() {
        let html = #"<a href="https://x.com/list-manage/leave?u=9">Click here</a>"#
        XCTAssertEqual(UnsubscribeLinkScanner.scan(html: html), "https://x.com/list-manage/leave?u=9")
    }

    func testScannerIgnoresNonHTTPAndPlainMail() {
        XCTAssertNil(UnsubscribeLinkScanner.scan(html: #"<a href="mailto:leave@x.com">unsubscribe</a>"#))
        XCTAssertNil(UnsubscribeLinkScanner.scan(html: "<p>Just a newsletter with no links.</p>"))
    }

    // MARK: - Click matching

    func testSameUnsubscribeTargetToleratesQueryDifferences() {
        XCTAssertTrue(UnsubscribeEngine.sameUnsubscribeTarget("https://a.com/unsub?token=1",
                                                     "https://a.com/unsub?token=2"))
        XCTAssertTrue(UnsubscribeEngine.sameUnsubscribeTarget("https://a.com/unsub", "https://a.com/unsub"))
        XCTAssertFalse(UnsubscribeEngine.sameUnsubscribeTarget("https://a.com/unsub", "https://b.com/unsub"))
        XCTAssertFalse(UnsubscribeEngine.sameUnsubscribeTarget("https://a.com/unsub", "https://a.com/other"))
    }

    // MARK: - Reader-click routing (0.0.49: known-target clicks are hand-offs the engine owns)

    func testReaderClick_knownTargetIsHandOff_evenWithFreshToken() {
        XCTAssertEqual(UnsubscribeEngine.readerClickDisposition(
            clicked: "https://a.com/unsub?token=live", knownTarget: "https://a.com/unsub?token=old",
            alreadyUnsubscribed: false), .handOff)
    }

    func testReaderClick_unsubscribeLookingLinkIsRecordOnly() {
        // "Manage preferences"-style URLs share the vocabulary but aren't the
        // known target — recorded, never intercepted.
        XCTAssertEqual(UnsubscribeEngine.readerClickDisposition(
            clicked: "https://a.com/optout?u=1", knownTarget: "https://a.com/unsub",
            alreadyUnsubscribed: false), .recordOnly)
        XCTAssertEqual(UnsubscribeEngine.readerClickDisposition(
            clicked: "https://x.com/list-manage/prefs", knownTarget: nil,
            alreadyUnsubscribed: false), .recordOnly)
    }

    func testReaderClick_ordinaryLinkIsIgnored() {
        XCTAssertEqual(UnsubscribeEngine.readerClickDisposition(
            clicked: "https://a.com/summer-deals", knownTarget: "https://a.com/unsub",
            alreadyUnsubscribed: false), .ignore)
        XCTAssertEqual(UnsubscribeEngine.readerClickDisposition(
            clicked: "https://a.com/summer-deals", knownTarget: nil,
            alreadyUnsubscribed: false), .ignore)
    }

    func testReaderClick_unsubscribedSenderIsNeverIntercepted() {
        // No live unsubscribe to protect — the click opens like any link.
        XCTAssertEqual(UnsubscribeEngine.readerClickDisposition(
            clicked: "https://a.com/unsub?token=x", knownTarget: "https://a.com/unsub",
            alreadyUnsubscribed: true), .ignore)
    }

    // MARK: - One-click preflight decision

    func testOneClickPreflightsOnlyOnSystemDNS() {
        // A DoH resolver never consults the local filter — only the system
        // path needs the blackhole check before the POST.
        XCTAssertTrue(UnsubscribeEngine.oneClickNeedsPreflight(dns: .system))
        XCTAssertFalse(UnsubscribeEngine.oneClickNeedsPreflight(dns: .cloudflare))
        XCTAssertFalse(UnsubscribeEngine.oneClickNeedsPreflight(dns: .google))
        XCTAssertFalse(UnsubscribeEngine.oneClickNeedsPreflight(dns: .quad9))
    }

    // MARK: - Filter

    private func sub(unsubscribed: Bool, lastSucceeded: Bool?) -> Subscription {
        var s = Subscription(id: "l@x.com", senderName: "L", senderEmail: "l@x.com",
                             info: UnsubscribeInfo(httpURL: "https://x.com/u", oneClick: true),
                             lastSubject: "s", lastSeen: Date(), unsubscribed: unsubscribed)
        if let lastSucceeded {
            s.attempts = [UnsubscribeAttempt(date: Date(), method: .oneClick,
                                             target: "https://x.com/u", succeeded: lastSucceeded)]
        }
        return s
    }

    func testSubscriptionFilterMatches() {
        let live = sub(unsubscribed: false, lastSucceeded: nil)
        let failed = sub(unsubscribed: false, lastSucceeded: false)
        let done = sub(unsubscribed: true, lastSucceeded: true)

        XCTAssertTrue([live, failed, done].allSatisfy { SubscriptionFilter.all.matches($0) })
        XCTAssertTrue(SubscriptionFilter.subscribed.matches(live))
        XCTAssertTrue(SubscriptionFilter.subscribed.matches(failed))
        XCTAssertFalse(SubscriptionFilter.subscribed.matches(done))
        XCTAssertTrue(SubscriptionFilter.unsubscribed.matches(done))
        XCTAssertFalse(SubscriptionFilter.unsubscribed.matches(live))
        XCTAssertTrue(SubscriptionFilter.failed.matches(failed))
        XCTAssertFalse(SubscriptionFilter.failed.matches(live))
        XCTAssertFalse(SubscriptionFilter.failed.matches(done))
    }

    // MARK: - Decode tolerance (0.0.47 stores lack `fromBody` / `via`)

    func testLegacyStoreDecodes() throws {
        let json = """
        {"id":"l@x.com","senderName":"L","senderEmail":"l@x.com",
         "info":{"httpURL":"https://x.com/u","oneClick":true},
         "lastSubject":"s","lastSeen":"2026-07-01T00:00:00Z","unsubscribed":false,
         "attempts":[{"date":"2026-07-01T00:00:00Z","method":"one-click",
                      "target":"https://x.com/u","succeeded":false}]}
        """
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let s = try dec.decode(Subscription.self, from: Data(json.utf8))
        XCTAssertNil(s.info.fromBody)
        XCTAssertNil(s.attemptLog.last?.via)
        XCTAssertTrue(s.lastAttemptFailed)
    }
}

/// Body-harvested subscriptions must never displace real header info.
@MainActor
final class SubscriptionBodyHarvestTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("unsub-harvest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDown() async throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func subscription(fromBody: Bool) -> Subscription {
        let info = fromBody
            ? UnsubscribeInfo(httpURL: "https://x.com/footer-unsub", fromBody: true)
            : UnsubscribeInfo(listUnsubscribe: "<https://x.com/unsub>", post: "List-Unsubscribe=One-Click")!
        return Subscription(id: "l@x.com", senderName: "L", senderEmail: "l@x.com",
                            info: info, lastSubject: "s", lastSeen: Date())
    }

    func testBodyLinkNeverDowngradesHeaderInfo() {
        let store = SubscriptionStore()
        store.record(subscription(fromBody: false))
        store.record(subscription(fromBody: true))
        let kept = store.items["l@x.com"]?.info
        XCTAssertEqual(kept?.oneClick, true, "header one-click info survives a body-only mail")
        XCTAssertEqual(kept?.httpURL, "https://x.com/unsub")
    }

    func testHeaderInfoUpgradesBodyLink() {
        let store = SubscriptionStore()
        store.record(subscription(fromBody: true))
        XCTAssertEqual(store.items["l@x.com"]?.info.fromBody, true)
        store.record(subscription(fromBody: false))
        XCTAssertEqual(store.items["l@x.com"]?.info.oneClick, true, "a header mail upgrades the entry")
    }
}
