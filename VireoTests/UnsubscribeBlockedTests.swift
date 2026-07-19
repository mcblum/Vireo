import XCTest
@testable import Vireo

/// The DNS-blocked unsubscribe flow (Pi-hole blackholes marketing domains):
/// preflight classification, and the honesty rule for the in-app DoH fetch —
/// a fetched page only counts as unsubscribed when it SAYS the unsubscribe
/// completed.
final class UnsubscribeBlockedTests: XCTestCase {

    // MARK: - Blackhole classification (pure)

    func test_blackholeAddresses() {
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("0.0.0.0"))    // Pi-hole default
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("::"))
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("::1"))
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("127.0.0.1"))
        XCTAssertTrue(UnsubscribePreflight.isBlackholeAddress("127.53.53.53"))
        XCTAssertFalse(UnsubscribePreflight.isBlackholeAddress("104.16.0.1"))
        XCTAssertFalse(UnsubscribePreflight.isBlackholeAddress("192.168.50.1"))
        XCTAssertFalse(UnsubscribePreflight.isBlackholeAddress("2606:4700::1111"))
    }

    func test_hostBlackholed_localhostIsBlackholed_realHostIsNot() async {
        // localhost deterministically resolves to loopback — the one safe
        // end-to-end exercise of the getaddrinfo path without network reliance.
        let loopback = await UnsubscribePreflight.hostBlackholed("localhost")
        XCTAssertTrue(loopback)
        // A numeric non-blackhole "host" resolves to itself.
        let real = await UnsubscribePreflight.hostBlackholed("192.0.2.1")
        XCTAssertFalse(real)
    }

    func test_blockedVerdict_coversEveryResolverOutcome() {
        // Answer sets: all-blackhole = blocked, any real answer = not.
        XCTAssertTrue(UnsubscribePreflight.blockedVerdict(systemLookup: .answers(["0.0.0.0"])))
        XCTAssertTrue(UnsubscribePreflight.blockedVerdict(systemLookup: .answers(["0.0.0.0", "::"])))
        XCTAssertFalse(UnsubscribePreflight.blockedVerdict(systemLookup: .answers(["23.38.252.113"])))
        XCTAssertFalse(UnsubscribePreflight.blockedVerdict(systemLookup: .answers(["0.0.0.0", "23.38.252.113"])))
        XCTAssertFalse(UnsubscribePreflight.blockedVerdict(systemLookup: .answers([])))
        // NXDOMAIN blocking (Pi-hole "nxdomain" mode, Unbound local-zone
        // static) is a block — field find 2026-07-19: it read as "not blocked"
        // and the browser opened a dead tab.
        XCTAssertTrue(UnsubscribePreflight.blockedVerdict(systemLookup: .nxdomain))
        // Transient resolver trouble (offline) is NOT evidence of a block.
        XCTAssertFalse(UnsubscribePreflight.blockedVerdict(systemLookup: .failure))
    }

    // MARK: - Redirect-chain hop resolution (the Chewy field incident:
    // clicks-paws.chewy.com resolved fine; its redirect target paws.chewy.com
    // was the blackholed host)

    func test_nextHop_followsGenuineRedirectsOnly() {
        let base = URL(string: "https://clicks.example.com/f/a/token")!
        for status in [301, 302, 303, 307, 308] {
            XCTAssertEqual(UnsubscribePreflight.nextHop(status: status,
                                                        location: "https://pages.example.com/u?x=1",
                                                        base: base)?.absoluteString,
                           "https://pages.example.com/u?x=1", "\(status)")
        }
        XCTAssertNil(UnsubscribePreflight.nextHop(status: 200, location: "https://x.com/", base: base))
        XCTAssertNil(UnsubscribePreflight.nextHop(status: 404, location: "https://x.com/", base: base))
        XCTAssertNil(UnsubscribePreflight.nextHop(status: 304, location: "https://x.com/", base: base),
                     "304 is a cache answer, not a hop")
    }

    func test_nextHop_resolvesRelativeLocations_andRefusesNonHTTP() {
        let base = URL(string: "https://clicks.example.com/f/a/token")!
        XCTAssertEqual(UnsubscribePreflight.nextHop(status: 302, location: "/landing?ok=1", base: base)?.absoluteString,
                       "https://clicks.example.com/landing?ok=1")
        XCTAssertNil(UnsubscribePreflight.nextHop(status: 302, location: nil, base: base))
        XCTAssertNil(UnsubscribePreflight.nextHop(status: 302, location: "", base: base))
        XCTAssertNil(UnsubscribePreflight.nextHop(status: 302, location: "ftp://weird.example.com/x", base: base))
    }

    // MARK: - "Reads as unsubscribed" honesty rule

    private func data(_ s: String) -> Data { Data(s.utf8) }

    func test_confirmationPages_readAsUnsubscribed() {
        XCTAssertTrue(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<html><body><h1>Unsubscribe Successful</h1></body></html>")))
        XCTAssertTrue(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<html><body>You have been removed from our mailing list.</body></html>")))
        XCTAssertTrue(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<p>You will no longer receive emails from Chewy.</p>")))
    }

    func test_formAndInstructionPages_doNotReadAsUnsubscribed() {
        // A confirm-form page: the verb appears, the completion doesn't.
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<html><body>Do you want to unsubscribe? <button>Confirm</button></body></html>")))
        // An instruction is not a completion.
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<p>Click here to be removed from this list.</p>")))
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data("")))
        // Success words inside markup attributes don't count — only visible text.
        XCTAssertFalse(UnsubscribeEngine.readsAsUnsubscribed(html: data(
            "<a href=\"https://x.test/unsubscribed-page\">Manage preferences</a>")))
    }

    // MARK: - GET redirect handling reuses the POST's rules

    func test_getRedirects_followEveryRedirectClass() {
        // 301/302/303 and 307/308 all continue a GET (no method to downgrade).
        for status in [301, 302, 303, 307, 308] {
            XCTAssertNotNil(UnsubscribeHTTP.redirectAction(status: status, method: "GET"), "\(status)")
        }
        XCTAssertNil(UnsubscribeHTTP.redirectAction(status: 200, method: "GET"))
        XCTAssertNil(UnsubscribeHTTP.redirectAction(status: 404, method: "GET"))
    }
}

/// The engine's hand-off flows end-to-end (network-free: "localhost" is the
/// deterministically-blackholed host, TEST-NET addresses the clean one, and
/// the redirect walk is injected via Hooks): a blocked hand-off shows the
/// sheet instead of a dead tab, records an honest failed attempt, and NEVER
/// claims success; a clean hand-off opens the browser and still doesn't claim
/// success. This is the 2026-07-19 Chewy field incident, pinned.
@MainActor
final class UnsubscribeHandOffTests: XCTestCase {
    private var tempRoot: URL!
    private var store: SubscriptionStore!
    private var opened: [URL] = []

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("unsub-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        store = SubscriptionStore()
        opened = []
    }

    override func tearDown() async throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeEngine(redirectHop: @escaping (URL) async -> URL? = { _ in nil }) -> UnsubscribeEngine {
        UnsubscribeEngine(subscriptions: store,
                          hooks: .init(stashCurrent: {},
                                       presentDraft: { _ in },
                                       sendingAccountAddress: { nil },
                                       openInBrowser: { self.opened.append($0) },
                                       blockedRedirectHop: redirectHop))
    }

    private func record(url: String, oneClick: Bool = false) {
        store.record(Subscription(id: "list@x.com", senderName: "List", senderEmail: "list@x.com",
                                  info: UnsubscribeInfo(httpURL: url, oneClick: oneClick),
                                  lastSubject: "s", lastSeen: Date()))
    }

    private var sender: EmailAddress { EmailAddress(name: "List", address: "list@x.com") }

    private func message() -> ParsedMessage {
        ParsedMessage(id: "m1", from: sender, to: [], cc: [], subject: "s",
                      date: Date(timeIntervalSince1970: 1_784_400_000),
                      tags: ["inbox"], body: "", isHTML: false,
                      attachments: [], filenames: [])
    }

    func test_blockedHandOff_offersSheetInsteadOfDeadTab() async {
        record(url: "https://localhost/unsub")
        let engine = makeEngine()
        await engine.browserHandOff(URL(string: "https://localhost/unsub")!,
                                    info: store.items["list@x.com"]!.info, sender: sender).value
        XCTAssertTrue(opened.isEmpty, "a doomed tab must not open")
        XCTAssertEqual(engine.unsubscribeBlockedRequest?.host, "localhost")
        let attempt = store.items["list@x.com"]?.attemptLog.last
        XCTAssertEqual(attempt?.method, .browser)
        XCTAssertEqual(attempt?.succeeded, false)
        XCTAssertNotNil(attempt?.error)
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, false)
    }

    func test_redirectHopBlock_sheetTargetsTheBlockedHop() async {
        // The tracker resolves; its landing domain is the blackholed one — the
        // sheet's webhook/poll must name the HOP, while Open Anyway / the DoH
        // fetch keep the ORIGINAL clicked link.
        record(url: "https://192.0.2.1/unsub")
        let engine = makeEngine(redirectHop: { _ in URL(string: "https://localhost/landing") })
        await engine.browserHandOff(URL(string: "https://192.0.2.1/unsub")!,
                                    info: store.items["list@x.com"]!.info, sender: sender).value
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(engine.unsubscribeBlockedRequest?.host, "localhost")
        XCTAssertEqual(engine.unsubscribeBlockedRequest?.url.absoluteString, "https://192.0.2.1/unsub")
        XCTAssertEqual(store.items["list@x.com"]?.attemptLog.last?.succeeded, false)
    }

    func test_cleanHandOff_opensBrowser_neverClaimsSuccess() async {
        record(url: "https://192.0.2.1/unsub")
        let engine = makeEngine()
        await engine.browserHandOff(URL(string: "https://192.0.2.1/unsub")!,
                                    info: store.items["list@x.com"]!.info, sender: sender).value
        XCTAssertEqual(opened.map(\.absoluteString), ["https://192.0.2.1/unsub"])
        XCTAssertNil(engine.unsubscribeBlockedRequest)
        let attempt = store.items["list@x.com"]?.attemptLog.last
        XCTAssertEqual(attempt?.method, .browser)
        XCTAssertNil(attempt?.succeeded, "a hand-off's outcome is unknowable")
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, false,
                       "hand-offs never claim success")
    }

    func test_readerClick_onKnownTarget_isConsumedAndPreflighted() async {
        record(url: "https://localhost/unsub")
        let engine = makeEngine()
        let consumed = engine.handleUnsubscribeClick(URL(string: "https://localhost/unsub?token=fresh")!,
                                                     in: message())
        XCTAssertTrue(consumed, "the engine owns the known-target click")
        await engine.lastFlowTask?.value
        XCTAssertTrue(opened.isEmpty, "no dead tab for a blocked click")
        XCTAssertNotNil(engine.unsubscribeBlockedRequest)
        XCTAssertEqual(engine.unsubscribeBlockedRequest?.url.absoluteString,
                       "https://localhost/unsub?token=fresh",
                       "the hand-off keeps the CLICKED link (live token)")
    }

    func test_readerClick_ordinaryAndUnsubscribedClicks_passThrough() async {
        record(url: "https://localhost/unsub")
        let engine = makeEngine()
        XCTAssertFalse(engine.handleUnsubscribeClick(URL(string: "https://x.com/deals")!, in: message()),
                       "not ours — the web view opens it")
        store.setUnsubscribed("list@x.com", true)
        XCTAssertFalse(engine.handleUnsubscribeClick(URL(string: "https://localhost/unsub")!, in: message()),
                       "already unsubscribed — nothing to protect")
        XCTAssertNil(engine.unsubscribeBlockedRequest)
    }

    func test_oneClickBlockedUnderSystemDNS_offersSheetInsteadOfDoomedPOST() async {
        // Pin the resolver preference to system for the duration.
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: UnsubscribeDNS.storageKey)
        defer { defaults.set(saved, forKey: UnsubscribeDNS.storageKey) }
        defaults.set(UnsubscribeDNS.system.rawValue, forKey: UnsubscribeDNS.storageKey)

        record(url: "https://localhost/one-click", oneClick: true)
        let engine = makeEngine()
        await engine.unsubscribe(store.items["list@x.com"]!.info, from: sender)?.value
        XCTAssertTrue(opened.isEmpty)
        XCTAssertNotNil(engine.unsubscribeBlockedRequest, "the sheet offers DoH/webhook alternatives")
        let attempt = store.items["list@x.com"]?.attemptLog.last
        XCTAssertEqual(attempt?.method, .oneClick)
        XCTAssertEqual(attempt?.succeeded, false)
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, false)
    }
}
