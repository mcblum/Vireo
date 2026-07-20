import Foundation
import AppKit

/// The unsubscribe subsystem, extracted from AppState (decomposition cut #10):
/// subscription harvesting, reader-click routing, the RFC 8058 one-click
/// POST, the browser hand-off with its DNS-blackhole preflights, the blocked
/// sheet's DoH fetch / confirm-form / webhook flow, and the mailto draft. The
/// HTTP client that once lived on the root store is the cautionary tale in
/// DESIGN.md's "AppState stays spare" — it lives here now.
///
/// Owns the blocked-sheet request (`unsubscribeBlockedRequest`) as its own
/// published state — the sheet host observes the engine, so a DNS block
/// invalidates one sheet node, not every AppState observer.
///
/// Stays in AppState: the `SubscriptionStore` itself (`state.subscriptions` —
/// the Subscriptions tab and `newsletterSenders` read it there) and the thin
/// `unsubscribe` / `noteSubscription` / `handleUnsubscribeClick` forwarders
/// the reader and list call.
@MainActor
final class UnsubscribeEngine: ObservableObject {

    /// Everything the engine needs from the app. All main-actor.
    struct Hooks {
        /// Minimize any open composer before the unsubscribe draft replaces it.
        var stashCurrent: @MainActor () -> Void
        /// Present a compose draft (sets AppState's `composeDraft` — bound UI).
        var presentDraft: @MainActor (ComposeDraft) -> Void
        /// The From: address for a drafted unsubscribe mail.
        var sendingAccountAddress: @MainActor () -> String?
        /// Browser hand-off (NSWorkspace) — injected so tests never open tabs.
        var openInBrowser: @MainActor (URL) -> Void
        /// Redirect-chain preflight + page-load verification (see
        /// `UnsubscribePreflight.probeHandOff`) — injected so tests never
        /// touch the network.
        var probeHandOff: (URL) async -> UnsubscribePreflight.HandOffProbeResult = {
            await UnsubscribePreflight.probeHandOff(from: $0)
        }
    }

    private let subscriptions: SubscriptionStore
    private let hooks: Hooks

    init(subscriptions: SubscriptionStore, hooks: Hooks) {
        self.subscriptions = subscriptions
        self.hooks = hooks
    }

    // MARK: - Harvesting & click routing

    /// Remember a list the user is on, when a message advertises List-Unsubscribe.
    /// Called as mail is opened; repeats from the same sender collapse to one entry.
    /// No header? Scavenge the body for an unsubscribe link (footer links are
    /// common on senders that skip the header) — browser hand-off only.
    func noteSubscription(_ m: ParsedMessage) {
        var info = m.unsubscribe
        if info == nil, m.isHTML, let link = UnsubscribeLinkScanner.scan(html: m.body) {
            info = UnsubscribeInfo(httpURL: link, fromBody: true)
        }
        guard let info else { return }
        let key = m.from.address.lowercased()
        guard !key.isEmpty else { return }
        subscriptions.record(Subscription(id: key, senderName: m.from.name ?? m.from.address,
                                          senderEmail: m.from.address, info: info,
                                          lastSubject: m.subject, lastSeen: m.date))
    }

    /// How a reader link click routes. Pure (tests pin it): a click on the
    /// sender's KNOWN unsubscribe target is a real hand-off the engine owns
    /// (preflight + blocked sheet — never a dead browser tab); a merely
    /// unsubscribe-LOOKING link is recorded on the attempt log but opens
    /// normally ("manage preferences" clicks aren't proof of intent);
    /// everything else isn't ours. An already-unsubscribed sender's links all
    /// open normally — there is no live unsubscribe to protect.
    enum ReaderClickDisposition { case handOff, recordOnly, ignore }
    nonisolated static func readerClickDisposition(clicked: String, knownTarget: String?,
                                                   alreadyUnsubscribed: Bool) -> ReaderClickDisposition {
        guard !alreadyUnsubscribed else { return .ignore }
        if let target = knownTarget, sameUnsubscribeTarget(clicked, target) { return .handOff }
        if UnsubscribeLinkScanner.hrefMatches(clicked) { return .recordOnly }
        return .ignore
    }

    /// A link the reader is about to hand to the browser. Returns true when
    /// the engine CONSUMED the click — the caller must NOT open it; the engine
    /// runs the same preflighted hand-off as the Unsubscribe button (field
    /// incident 2026-07-19: a DNS-filtered unsubscribe page died in a browser
    /// tab with no alternatives offered). False = open it normally.
    @discardableResult
    func handleUnsubscribeClick(_ url: URL, in message: ParsedMessage?) -> Bool {
        guard let message else { return false }
        let key = message.from.address.lowercased()
        guard let sub = subscriptions.items[key] else { return false }
        let clicked = url.absoluteString
        switch Self.readerClickDisposition(clicked: clicked, knownTarget: sub.info.httpURL,
                                           alreadyUnsubscribed: sub.unsubscribed) {
        case .handOff:
            DebugLog.info("unsubscribe: reader click on known target \(clicked) (\(key))")
            browserHandOff(url, info: sub.info, sender: message.from)
            return true
        case .recordOnly:
            DebugLog.info("unsubscribe: reader click on unsubscribe-looking link \(clicked) (\(key))")
            subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .browser, target: clicked),
                                        for: key, markUnsubscribed: false)
            return false
        case .ignore:
            return false
        }
    }

    /// Same endpoint, tolerant of query-string differences (per-message tokens).
    nonisolated static func sameUnsubscribeTarget(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let ua = URL(string: a), let ub = URL(string: b),
              let ha = ua.host?.lowercased(), let hb = ub.host?.lowercased() else { return false }
        return ha == hb && ua.path == ub.path
    }

    // MARK: - The unsubscribe verb

    /// An unsubscribe hand-off whose host (or redirect target) the SYSTEM DNS
    /// blackholes (Pi-hole & friends) — the sheet at the window root offers
    /// alternatives instead of a browser tab that's doomed to a connection
    /// error (or a POST that can only fail).
    struct UnsubscribeBlockedRequest: Identifiable {
        let id = UUID()
        let info: UnsubscribeInfo
        let sender: EmailAddress
        /// The link as clicked — what "Open Anyway" opens and the DoH fetch
        /// fetches (redirects follow through DoH end-to-end).
        let url: URL
        /// When the block sits on a redirect HOP (click trackers → the real
        /// marketing domain), the hop's host — the one the webhook should
        /// whitelist and the unblock wait should poll. Nil = the clicked host.
        var blockedHost: String? = nil
        var host: String { blockedHost ?? url.host ?? "" }
    }
    @Published var unsubscribeBlockedRequest: UnsubscribeBlockedRequest?

    /// Sender keys whose LAST unsubscribe action this app-run was an
    /// unverifiable hand-off (browser tab opened / mailto drafted) — the
    /// reader header shows a quiet acknowledgment (`Method.label`, tertiary
    /// text) instead of silently re-offering the link right after the click
    /// (owner feedback 2026-07-19: "I would think the text would then turn
    /// into 'Unsubscribed' or something"). Set on unverified opens, cleared
    /// when a knowable outcome replaces it (verified/DoH flip, a blocked
    /// divert whose sheet IS the feedback, or a fresh flow starting). No
    /// timers: the note lasts the app run — the menus keep the live verb
    /// throughout, so retry is never blocked.
    @Published private(set) var acknowledgedHandOffs: [String: UnsubscribeAttempt.Method] = [:]

    /// The most recent hand-off/one-click task — a test seam so the async
    /// preflight can be awaited deterministically.
    private(set) var lastFlowTask: Task<Void, Never>?

    /// Unsubscribe from a list: prefer RFC 8058 one-click (a silent POST — https
    /// targets only, the RFC mandates it; `info.silentOneClickURL` re-checks the
    /// scheme so a legacy store's http one-click entry is demoted too), else open
    /// the page in the browser (where an http target lands), else open a
    /// pre-filled unsubscribe email the user sends. Every attempt is recorded on
    /// the subscription — the drawer row shows the raw result — and one-click
    /// only marks unsubscribed on a 2xx, so a failed POST leaves the button in
    /// place to retry. Both network paths preflight the system DNS and divert to
    /// the blocked sheet instead of failing dead.
    @discardableResult
    func unsubscribe(_ info: UnsubscribeInfo, from sender: EmailAddress) -> Task<Void, Never>? {
        let key = sender.address.lowercased()
        if let url = info.silentOneClickURL {
            return oneClickFlow(url, info: info, sender: sender, key: key)
        } else if let s = info.httpURL, let url = URL(string: s) {
            return browserHandOff(url, info: info, sender: sender)
        } else if info.mailto != nil {
            draftUnsubscribeEmail(info, key: key)
        }
        return nil
    }

    /// One-click only helps when the POST can actually reach the endpoint —
    /// with a DoH resolver picked in Settings the local filter is never
    /// consulted, so only the system-DNS path needs the blackhole preflight.
    nonisolated static func oneClickNeedsPreflight(dns: UnsubscribeDNS) -> Bool {
        dns.resolver == nil
    }

    /// The RFC 8058 flow: preflight (system DNS only), then the silent POST.
    /// A blackholed endpoint skips the doomed POST and offers the blocked
    /// sheet's alternatives instead of a silent "Could not connect" failure.
    private func oneClickFlow(_ url: URL, info: UnsubscribeInfo, sender: EmailAddress,
                              key: String) -> Task<Void, Never> {
        let dns = UnsubscribeDNS.current
        setAcknowledgedHandOff(nil, for: key)   // a fresh flow supersedes any stale note
        let task = Task { [weak self] in
            guard let self else { return }
            if Self.oneClickNeedsPreflight(dns: dns), let host = url.host,
               await UnsubscribePreflight.hostBlackholed(host) {
                DebugLog.warn("unsubscribe: \(host) blackholed by system DNS — skipping doomed one-click POST (\(key))")
                self.recordBlockedAttempt(method: .oneClick, target: url.absoluteString, key: key)
                self.unsubscribeBlockedRequest = UnsubscribeBlockedRequest(info: info, sender: sender, url: url)
                return
            }
            DebugLog.info("unsubscribe: one-click POST \(url.absoluteString) (\(key))\(dns.attemptNote.map { " \($0)" } ?? "")")
            let attempt = await Self.performOneClick(url, dns: dns)
            let ok = attempt.succeeded == true
            if ok {
                DebugLog.info("unsubscribe: \(key) HTTP \(attempt.httpStatus ?? 0) — marked unsubscribed")
            } else {
                let why = attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "no response")
                DebugLog.warn("unsubscribe FAILED: \(key) — \(why); left subscribed for retry")
            }
            self.subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
        }
        lastFlowTask = task
        return task
    }

    /// The browser hand-off — shared by the Unsubscribe verb's page path and a
    /// reader click on the known target. Preflights before any tab opens:
    /// 1. The clicked host itself (DNS only, milliseconds).
    /// 2. The REDIRECT CHAIN probe: unsubscribe links are typically click
    ///    trackers whose landing domain is the one the filter blocks — the
    ///    tracker preflights clean and the browser still dies (field incident
    ///    2026-07-19: clicks-paws.chewy.com resolved fine; its redirect
    ///    target paws.chewy.com answered 0.0.0.0). Fail-open: the probe only
    ///    ever cancels a doomed tab, never a viable one.
    /// The probe doubles as VERIFICATION (owner's ruling 2026-07-19): a
    /// terminal 2xx proves the page loads, so the row toggles unsubscribed
    /// optimistically — recorded as exactly that, with the drawer row's "Mark
    /// as Still Subscribed" as the correction path. An unverifiable chain
    /// hands off without claiming anything, as before.
    @discardableResult
    func browserHandOff(_ url: URL, info: UnsubscribeInfo, sender: EmailAddress) -> Task<Void, Never> {
        let key = sender.address.lowercased()
        setAcknowledgedHandOff(nil, for: key)   // a fresh flow supersedes any stale note
        let task = Task { [weak self] in
            guard let self else { return }
            if let host = url.host, await UnsubscribePreflight.hostBlackholed(host) {
                DebugLog.warn("unsubscribe: \(host) blackholed by system DNS — offering alternatives (\(key))")
                self.recordBlockedAttempt(method: .browser, target: url.absoluteString, key: key)
                self.unsubscribeBlockedRequest = UnsubscribeBlockedRequest(info: info, sender: sender, url: url)
                return
            }
            switch await self.hooks.probeHandOff(url) {
            case .blocked(let hop):
                DebugLog.warn("unsubscribe: \(url.absoluteString) redirects to DNS-blocked \(hop.host ?? "?") — offering alternatives (\(key))")
                self.recordBlockedAttempt(method: .browser, target: url.absoluteString, key: key)
                self.unsubscribeBlockedRequest = UnsubscribeBlockedRequest(info: info, sender: sender,
                                                                           url: url, blockedHost: hop.host)
            case .pageLoads(let status):
                self.hooks.openInBrowser(url)
                DebugLog.info("unsubscribe: opened \(url.absoluteString) in browser — page verified HTTP \(status), marked unsubscribed optimistically (\(key))")
                // The page verifiably loads — toggle the row, honestly labeled
                // as optimistic so the attempt popover shows its provenance.
                var attempt = UnsubscribeAttempt(date: Date(), method: .browserOptimistic,
                                                 target: url.absoluteString)
                attempt.httpStatus = status
                attempt.succeeded = true
                attempt.via = "optimistic — page verified HTTP \(status) via system DNS"
                self.subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: true)
            case .unverified:
                self.hooks.openInBrowser(url)   // open the page; the user confirms there
                DebugLog.info("unsubscribe: opened \(url.absoluteString) in browser (unverified) (\(key))")
                // Hand-off only — an unverified "opened the page" is not
                // "unsubscribed". The header still ACKNOWLEDGES the click
                // with quiet "Opened in browser" text.
                self.subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .browser,
                                                                    target: url.absoluteString),
                                                 for: key, markUnsubscribed: false)
                self.setAcknowledgedHandOff(.browser, for: key)
            }
        }
        lastFlowTask = task
        return task
    }

    /// Equality-guarded write to the header-acknowledgment map (a same-value
    /// publish is a free invalidation — house rule). Nil clears.
    private func setAcknowledgedHandOff(_ method: UnsubscribeAttempt.Method?, for key: String) {
        guard acknowledgedHandOffs[key] != method else { return }
        acknowledgedHandOffs[key] = method
    }

    /// The honest log entry for a preflight-diverted attempt: failed, never
    /// unsubscribed — the sheet's actions write their own results.
    private func recordBlockedAttempt(method: UnsubscribeAttempt.Method, target: String, key: String) {
        var attempt = UnsubscribeAttempt(date: Date(), method: method, target: target)
        attempt.error = "Blocked by the network's DNS filter"
        attempt.succeeded = false
        subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
    }

    /// The mailto path: open a pre-filled unsubscribe draft. Shared by the
    /// normal fallback chain and the DNS-blocked sheet's "email instead".
    private func draftUnsubscribeEmail(_ info: UnsubscribeInfo, key: String) {
        guard let mailto = info.mailto else { return }
        hooks.stashCurrent()
        let draft = ComposeDraft(to: [EmailAddress(name: nil, address: mailto)],
                                 subject: info.mailtoSubject ?? "unsubscribe",
                                 fromAddress: hooks.sendingAccountAddress())
        draft.allowsBlankSend = true   // unsubscribe mails are empty by convention
        hooks.presentDraft(draft)
        DebugLog.info("unsubscribe: drafted mailto \(mailto) (\(key))")
        // Hand-off only — the draft may never be sent. Header acknowledges.
        subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .mailto, target: mailto),
                                    for: key, markUnsubscribed: false)
        setAcknowledgedHandOff(.mailto, for: key)
    }

    /// Blocked-sheet escape hatches: the user overrides the preflight (maybe
    /// they're off the filtered network), or falls back to the mailto draft.
    func openUnsubscribeInBrowserAnyway(_ request: UnsubscribeBlockedRequest) {
        let key = request.sender.address.lowercased()
        hooks.openInBrowser(request.url)
        DebugLog.info("unsubscribe: opened \(request.url.absoluteString) in browser DESPITE DNS block (\(key))")
        subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .browser,
                                                       target: request.url.absoluteString),
                                    for: key, markUnsubscribed: false)   // hand-off only
        setAcknowledgedHandOff(.browser, for: key)                       // header acknowledges
    }
    func draftUnsubscribeEmail(for request: UnsubscribeBlockedRequest) {
        draftUnsubscribeEmail(request.info, key: request.sender.address.lowercased())
    }

    /// The RFC 8058 silent POST itself. System DNS goes through URLSession; an
    /// alternate resolver (Settings ▸ Subscriptions) goes through
    /// `UnsubscribeHTTP`, whose connection resolves names via DNS-over-HTTPS —
    /// the fix for Pi-hole-style blockers blackholing unsubscribe domains.
    private static func performOneClick(_ url: URL, dns: UnsubscribeDNS) async -> UnsubscribeAttempt {
        let body = Data("List-Unsubscribe=One-Click".utf8)
        let contentType = "application/x-www-form-urlencoded"
        var attempt = UnsubscribeAttempt(date: Date(), method: .oneClick, target: url.absoluteString)
        attempt.via = dns.attemptNote
        if let resolver = dns.resolver {
            do {
                let resp = try await UnsubscribeHTTP.post(url, body: body, contentType: contentType,
                                                          resolver: resolver)
                attempt.httpStatus = resp.status
                attempt.responseSnippet = responseSnippet(resp.body)
                attempt.succeeded = (200..<300).contains(resp.status)
            } catch {
                attempt.error = error.localizedDescription
                attempt.succeeded = false
            }
        } else {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            req.timeoutInterval = 20
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode
                attempt.httpStatus = code
                attempt.responseSnippet = responseSnippet(data)
                attempt.succeeded = code.map { (200..<300).contains($0) } ?? false
            } catch {
                attempt.error = error.localizedDescription
                attempt.succeeded = false
            }
        }
        return attempt
    }

    // MARK: - The blocked sheet's network actions

    /// The blocked sheet's primary for a ONE-CLICK list: the RFC 8058 POST
    /// itself, through the sheet's DoH resolver — exactly what the Settings ▸
    /// Subscriptions resolver option would have done. Same honesty rule as
    /// everywhere: only a 2xx marks the row unsubscribed.
    func retryOneClick(_ request: UnsubscribeBlockedRequest, dns: UnsubscribeDNS) async -> UnsubscribeAttempt {
        let key = request.sender.address.lowercased()
        let attempt = await Self.performOneClick(request.url, dns: dns)
        let ok = attempt.succeeded == true
        DebugLog.info("unsubscribe: blocked-sheet one-click \(request.url.absoluteString) (\(key)) → "
                      + (attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "?"))
                      + (ok ? " — marked unsubscribed" : ""))
        subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
        return attempt
    }

    /// The blocked-page sheet's "fetch it for me" action: GET the unsubscribe
    /// page through `dns`'s DoH resolver and record the honest result. Marked
    /// unsubscribed ONLY when the response actually READS as a completed
    /// unsubscribe — a bare 200 may just be the confirmation form, and claiming
    /// success on it would be the dishonesty the attempt log exists to prevent.
    /// When the page ISN'T confirmed done, the fetched HTML is scanned for a
    /// simple confirm form (`UnsubscribeLinkScanner.confirmForm`) so the sheet
    /// can offer "Confirm for Me". Returns both for inline display.
    func fetchUnsubscribePage(_ request: UnsubscribeBlockedRequest,
                              dns: UnsubscribeDNS) async -> (attempt: UnsubscribeAttempt, confirmForm: UnsubscribeForm?) {
        let key = request.sender.address.lowercased()
        var attempt = UnsubscribeAttempt(date: Date(), method: .dohFetch, target: request.url.absoluteString)
        attempt.via = dns.attemptNote
        guard let resolver = dns.resolver else {
            attempt.error = "No DoH resolver selected"
            attempt.succeeded = false
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
            return (attempt, nil)
        }
        var form: UnsubscribeForm?
        do {
            let resp = try await UnsubscribeHTTP.get(request.url, resolver: resolver)
            attempt.httpStatus = resp.status
            attempt.responseSnippet = Self.responseSnippet(resp.body)
            if (200..<300).contains(resp.status) {
                if Self.readsAsUnsubscribed(html: resp.body) {
                    attempt.succeeded = true
                } else {
                    // nil = fetched but unknowable; a detected confirm form is
                    // the sheet's next move.
                    attempt.succeeded = nil
                    form = UnsubscribeLinkScanner.confirmForm(
                        inHTML: String(decoding: resp.body, as: UTF8.self), pageURL: request.url)
                }
            } else {
                attempt.succeeded = false
            }
        } catch {
            attempt.error = error.localizedDescription
            attempt.succeeded = false
        }
        let ok = attempt.succeeded == true
        DebugLog.info("unsubscribe: DoH fetch \(request.url.absoluteString) (\(key)) → "
                      + (attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "?"))
                      + (ok ? " — confirmed unsubscribed" : form != nil ? " — confirm form found" : ""))
        subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
        return (attempt, form)
    }

    /// "Confirm for Me": submit the detected confirm form through DoH — what a
    /// browser would do on that one click, nothing more. Same honesty rule and
    /// logging as the fetch.
    func submitUnsubscribeForm(_ form: UnsubscribeForm, for request: UnsubscribeBlockedRequest,
                               dns: UnsubscribeDNS) async -> UnsubscribeAttempt {
        let key = request.sender.address.lowercased()
        var attempt = UnsubscribeAttempt(date: Date(), method: .dohFetch, target: form.action.absoluteString)
        attempt.via = dns.attemptNote
        guard let resolver = dns.resolver else {
            attempt.error = "No DoH resolver selected"
            attempt.succeeded = false
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
            return attempt
        }
        do {
            let resp = form.method == "POST"
                ? try await UnsubscribeHTTP.post(form.action, body: Data(form.encodedFields.utf8),
                                                 contentType: "application/x-www-form-urlencoded",
                                                 resolver: resolver)
                : try await UnsubscribeHTTP.get(form.getURL, resolver: resolver)
            attempt.httpStatus = resp.status
            attempt.responseSnippet = Self.responseSnippet(resp.body)
            if (200..<300).contains(resp.status) {
                attempt.succeeded = Self.readsAsUnsubscribed(html: resp.body) ? true : nil
            } else {
                attempt.succeeded = false
            }
        } catch {
            attempt.error = error.localizedDescription
            attempt.succeeded = false
        }
        let ok = attempt.succeeded == true
        DebugLog.info("unsubscribe: confirm-form \(form.method) \(form.action.absoluteString) (\(key)) → "
                      + (attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "?"))
                      + (ok ? " — confirmed unsubscribed" : ""))
        subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
        return attempt
    }

    /// Fire the user's blocked-page webhook (Settings ▸ Subscriptions) so home
    /// automation can whitelist the domain. Explicit-click only; plain
    /// URLSession/system DNS — the target is typically ON the filtered LAN.
    /// Returns whether the webhook answered 2xx.
    func fireUnsubscribeBlockedWebhook(_ request: UnsubscribeBlockedRequest) async -> Bool {
        guard let endpoint = UnsubscribeWebhook.url else { return false }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.blockedWebhookPayload(host: request.host,
                                                  url: request.url.absoluteString,
                                                  sender: request.sender.address)
        req.timeoutInterval = 10
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DebugLog.info("unsubscribe: blocked-page webhook → HTTP \(code) (\(request.host))")
            return (200..<300).contains(code)
        } catch {
            DebugLog.warn("unsubscribe: blocked-page webhook failed — \(error.localizedDescription)")
            return false
        }
    }

    /// The webhook's JSON body. Pure (tests pin the shape).
    nonisolated static func blockedWebhookPayload(host: String, url: String, sender: String) -> Data {
        let payload: [String: String] = ["event": "unsubscribe-page-blocked",
                                         "host": host, "url": url, "sender": sender]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
    }

    /// Does a fetched unsubscribe page SAY the unsubscribe completed? Positive
    /// phrases only, matched on the page's visible text — conservative on
    /// purpose: false negatives leave the row subscribed with the snippet to
    /// judge by; a false positive silently lies.
    nonisolated static func readsAsUnsubscribed(html body: Data) -> Bool {
        guard !body.isEmpty else { return false }
        let text = HTMLSanitizer.plainText(from: String(decoding: body.prefix(64 * 1024), as: UTF8.self))
            .lowercased()
        // Past/completed formulations only — "click here to be removed from
        // this list" is an INSTRUCTION and must not read as done.
        let phrases = ["unsubscribed", "been removed", "successfully removed",
                       "no longer receive", "opt-out successful",
                       "successfully opted out", "unsubscribe successful"]
        return phrases.contains { text.contains($0) }
    }

    /// First ~2 KB of an unsubscribe response, printable text only — enough to see
    /// "you have been removed" vs an error page in the attempt detail, bounded so
    /// the subscriptions store can't bloat.
    private static func responseSnippet(_ body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        let text = String(decoding: body.prefix(2048), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
