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

    // MARK: - Hop disposition (page-load verification, owner's ruling 2026-07-19)

    func test_hopStep_2xxVerifiesThePage() {
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 200, hasLocation: false, isHEAD: true),
                       .verified(200))
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 204, hasLocation: false, isHEAD: false),
                       .verified(204))
    }

    func test_hopStep_headRefusalRetriesAsStatusOnlyGET_onceOnly() {
        // Many unsubscribe pages reject HEAD — 405/501 asks again with GET…
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 405, hasLocation: false, isHEAD: true),
                       .retryAsGET)
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 501, hasLocation: false, isHEAD: true),
                       .retryAsGET)
        // …but a GET answering 405/501 ends the probe (no retry loop).
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 405, hasLocation: false, isHEAD: false),
                       .unverified)
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 501, hasLocation: false, isHEAD: false),
                       .unverified)
    }

    func test_hopStep_redirectsFollow_othersEndUnverified() {
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 302, hasLocation: true, isHEAD: true), .follow)
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 308, hasLocation: true, isHEAD: false), .follow)
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 302, hasLocation: false, isHEAD: true),
                       .unverified, "a redirect without a Location goes nowhere")
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 304, hasLocation: true, isHEAD: true),
                       .unverified, "304 is a cache answer, not a hop")
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 404, hasLocation: false, isHEAD: true), .unverified)
        XCTAssertEqual(UnsubscribePreflight.hopStep(status: 500, hasLocation: false, isHEAD: true), .unverified)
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
/// the redirect probe is injected via Hooks): a blocked hand-off shows the
/// sheet instead of a dead tab and records an honest failed attempt; an
/// UNVERIFIED hand-off opens the browser without claiming success; a VERIFIED
/// hand-off (terminal 2xx) opens the browser and flips the row optimistically,
/// labeled as such (owner's ruling 2026-07-19); mailto is never optimistic.
/// This is the 2026-07-19 Chewy field incident, pinned.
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
        drafted = []
    }

    override func tearDown() async throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private var drafted: [ComposeDraft] = []

    private func makeEngine(probe: @escaping (URL) async -> UnsubscribePreflight.HandOffProbeResult
                                = { _ in .unverified }) -> UnsubscribeEngine {
        UnsubscribeEngine(subscriptions: store,
                          hooks: .init(stashCurrent: {},
                                       presentDraft: { self.drafted.append($0) },
                                       sendingAccountAddress: { nil },
                                       openInBrowser: { self.opened.append($0) },
                                       probeHandOff: probe))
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
        let engine = makeEngine(probe: { _ in .blocked(URL(string: "https://localhost/landing")!) })
        await engine.browserHandOff(URL(string: "https://192.0.2.1/unsub")!,
                                    info: store.items["list@x.com"]!.info, sender: sender).value
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(engine.unsubscribeBlockedRequest?.host, "localhost")
        XCTAssertEqual(engine.unsubscribeBlockedRequest?.url.absoluteString, "https://192.0.2.1/unsub")
        XCTAssertEqual(store.items["list@x.com"]?.attemptLog.last?.succeeded, false)
    }

    func test_unverifiedHandOff_opensBrowser_neverClaimsSuccess() async {
        record(url: "https://192.0.2.1/unsub")
        let engine = makeEngine()
        await engine.browserHandOff(URL(string: "https://192.0.2.1/unsub")!,
                                    info: store.items["list@x.com"]!.info, sender: sender).value
        XCTAssertEqual(opened.map(\.absoluteString), ["https://192.0.2.1/unsub"])
        XCTAssertNil(engine.unsubscribeBlockedRequest)
        let attempt = store.items["list@x.com"]?.attemptLog.last
        XCTAssertEqual(attempt?.method, .browser)
        XCTAssertNil(attempt?.succeeded, "an unverified hand-off's outcome is unknowable")
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, false,
                       "unverified hand-offs never claim success")
    }

    func test_verifiedHandOff_opensBrowser_andFlipsOptimistically() async {
        // Owner's ruling 2026-07-19: a terminal 2xx proves the page loads —
        // toggle the row, recorded EXPLICITLY as optimistic provenance.
        record(url: "https://192.0.2.1/unsub")
        let engine = makeEngine(probe: { _ in .pageLoads(200) })
        await engine.browserHandOff(URL(string: "https://192.0.2.1/unsub")!,
                                    info: store.items["list@x.com"]!.info, sender: sender).value
        XCTAssertEqual(opened.map(\.absoluteString), ["https://192.0.2.1/unsub"],
                       "the browser still opens — the user finishes/verifies there")
        XCTAssertNil(engine.unsubscribeBlockedRequest)
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, true)
        let attempt = store.items["list@x.com"]?.attemptLog.last
        XCTAssertEqual(attempt?.method, .browserOptimistic)
        XCTAssertEqual(attempt?.succeeded, true)
        XCTAssertEqual(attempt?.httpStatus, 200)
        XCTAssertTrue(attempt?.via?.contains("optimistic") == true,
                      "the log entry must SAY it's optimistic")
        // The correction path stays live: the user's word wins.
        store.setUnsubscribed("list@x.com", false)
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, false)
    }

    func test_readerClick_verifiedKnownTarget_flipsOptimistically() async {
        // Consistency with readerClickDisposition: the reader-click hand-off
        // is the SAME flow, so a verified page load flips there too.
        record(url: "https://192.0.2.1/unsub")
        let engine = makeEngine(probe: { _ in .pageLoads(204) })
        let consumed = engine.handleUnsubscribeClick(URL(string: "https://192.0.2.1/unsub?token=fresh")!,
                                                     in: message())
        XCTAssertTrue(consumed)
        await engine.lastFlowTask?.value
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, true)
        XCTAssertEqual(store.items["list@x.com"]?.attemptLog.last?.method, .browserOptimistic)
    }

    func test_mailtoHandOff_isNeverOptimistic() async {
        // Nothing verifiable about a drafted mail — state stays subscribed;
        // the header still acknowledges the draft.
        store.record(Subscription(id: "list@x.com", senderName: "List", senderEmail: "list@x.com",
                                  info: UnsubscribeInfo(mailto: "leave@x.com"),
                                  lastSubject: "s", lastSeen: Date()))
        let engine = makeEngine(probe: { _ in .pageLoads(200) })
        _ = engine.unsubscribe(store.items["list@x.com"]!.info, from: sender)
        XCTAssertEqual(drafted.count, 1, "the mailto draft is presented")
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, false)
        let attempt = store.items["list@x.com"]?.attemptLog.last
        XCTAssertEqual(attempt?.method, .mailto)
        XCTAssertNil(attempt?.succeeded)
        XCTAssertEqual(engine.acknowledgedHandOffs["list@x.com"], .mailto)
    }

    // MARK: - Header acknowledgment (owner feedback 2026-07-19: a click that
    // leaves the link unchanged reads as nothing-happened)

    func test_handOffAcknowledgment_setsOnUnverified_clearsWhenAFreshFlowDiverts() async {
        record(url: "https://192.0.2.1/unsub")
        let engine = makeEngine()   // probe: .unverified
        let info = store.items["list@x.com"]!.info
        await engine.browserHandOff(URL(string: "https://192.0.2.1/unsub")!,
                                    info: info, sender: sender).value
        XCTAssertEqual(engine.acknowledgedHandOffs["list@x.com"], .browser,
                       "the header gets its quiet 'Opened in browser' note")
        // A fresh flow that lands on the blocked sheet supersedes the stale
        // note — the sheet is the feedback now, and on dismissal the link
        // is live again.
        await engine.browserHandOff(URL(string: "https://localhost/unsub")!,
                                    info: info, sender: sender).value
        XCTAssertNil(engine.acknowledgedHandOffs["list@x.com"])
        XCTAssertNotNil(engine.unsubscribeBlockedRequest)
    }

    func test_handOffAcknowledgment_verifiedFlipNeedsNoNote_openAnywayDoes() async {
        record(url: "https://192.0.2.1/unsub")
        let engine = makeEngine(probe: { _ in .pageLoads(200) })
        let info = store.items["list@x.com"]!.info
        await engine.browserHandOff(URL(string: "https://192.0.2.1/unsub")!,
                                    info: info, sender: sender).value
        XCTAssertNil(engine.acknowledgedHandOffs["list@x.com"],
                     "the optimistic flip IS the feedback — no transient note")
        XCTAssertEqual(store.items["list@x.com"]?.unsubscribed, true)
        // Open Anyway (user override while still blocked) is unverifiable —
        // it acknowledges like any blind hand-off.
        engine.openUnsubscribeInBrowserAnyway(.init(info: info, sender: sender,
                                                    url: URL(string: "https://192.0.2.1/unsub")!))
        XCTAssertEqual(engine.acknowledgedHandOffs["list@x.com"], .browser)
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
