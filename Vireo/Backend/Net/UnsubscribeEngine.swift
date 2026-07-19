import Foundation
import AppKit

/// The unsubscribe subsystem, extracted from AppState (decomposition cut #10):
/// subscription harvesting, reader-click matching, the RFC 8058 one-click
/// POST, the browser hand-off with its DNS-blackhole preflight, the blocked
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
/// `unsubscribe` / `noteSubscription` / `noteUnsubscribeClick` forwarders the
/// reader and list call.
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
    }

    private let subscriptions: SubscriptionStore
    private let hooks: Hooks

    init(subscriptions: SubscriptionStore, hooks: Hooks) {
        self.subscriptions = subscriptions
        self.hooks = hooks
    }

    // MARK: - Harvesting & click matching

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

    /// A link the reader just handed to the browser. If it's the sender's known
    /// unsubscribe target, that click IS the unsubscribe hand-off — record it
    /// exactly like the Unsubscribe button's browser path. A merely
    /// unsubscribe-looking link still gets an attempt on the log, but doesn't
    /// flip the flag: "manage preferences" clicks aren't proof of intent.
    func noteUnsubscribeClick(_ url: URL, in message: ParsedMessage?) {
        guard let message else { return }
        let key = message.from.address.lowercased()
        guard let sub = subscriptions.items[key], !sub.unsubscribed else { return }
        let clicked = url.absoluteString
        let attempt = UnsubscribeAttempt(date: Date(), method: .browser, target: clicked)
        if let target = sub.info.httpURL, Self.sameUnsubscribeTarget(clicked, target) {
            DebugLog.info("unsubscribe: reader click on known target \(clicked) (\(key))")
            // A click is a hand-off, not a completion — the flag stays down until
            // something knowable confirms it (or the user says so via the row menu).
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
        } else if UnsubscribeLinkScanner.hrefMatches(clicked) {
            DebugLog.info("unsubscribe: reader click on unsubscribe-looking link \(clicked) (\(key))")
            subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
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

    /// A browser unsubscribe hand-off whose host the SYSTEM DNS blackholes
    /// (Pi-hole & friends) — the sheet at the window root offers alternatives
    /// instead of opening a browser tab that's doomed to a connection error.
    struct UnsubscribeBlockedRequest: Identifiable {
        let id = UUID()
        let info: UnsubscribeInfo
        let sender: EmailAddress
        let url: URL
        var host: String { url.host ?? "" }
    }
    @Published var unsubscribeBlockedRequest: UnsubscribeBlockedRequest?

    /// Unsubscribe from a list: prefer RFC 8058 one-click (a silent POST), else open
    /// the https page in the browser, else open a pre-filled unsubscribe email the
    /// user sends. Every attempt is recorded on the subscription — the drawer row
    /// shows the raw result — and one-click only marks unsubscribed on a 2xx, so a
    /// failed POST leaves the button in place to retry.
    func unsubscribe(_ info: UnsubscribeInfo, from sender: EmailAddress) {
        let key = sender.address.lowercased()
        if info.oneClick, let s = info.httpURL, let url = URL(string: s) {
            let dns = UnsubscribeDNS.current
            DebugLog.info("unsubscribe: one-click POST \(s) (\(key))\(dns.attemptNote.map { " \($0)" } ?? "")")
            Task { [weak self] in
                let attempt = await Self.performOneClick(url, dns: dns)
                let ok = attempt.succeeded == true
                if ok {
                    DebugLog.info("unsubscribe: \(key) HTTP \(attempt.httpStatus ?? 0) — marked unsubscribed")
                } else {
                    let why = attempt.httpStatus.map { "HTTP \($0)" } ?? (attempt.error ?? "no response")
                    DebugLog.warn("unsubscribe FAILED: \(key) — \(why); left subscribed for retry")
                }
                self?.subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: ok)
            }
        } else if let s = info.httpURL, let url = URL(string: s) {
            // Preflight the hand-off: if the system DNS blackholes the host, a
            // browser tab dies with an inscrutable connection error — surface
            // the block and offer real alternatives instead (the DoH fetch /
            // browser-anyway / mailto sheet). Milliseconds when unblocked.
            Task { [weak self] in
                guard let self else { return }
                if let host = url.host, await UnsubscribePreflight.hostBlackholed(host) {
                    DebugLog.warn("unsubscribe: \(host) blackholed by system DNS — offering alternatives (\(key))")
                    var attempt = UnsubscribeAttempt(date: Date(), method: .browser, target: s)
                    attempt.error = "Blocked by the network's DNS filter"
                    attempt.succeeded = false
                    self.subscriptions.recordAttempt(attempt, for: key, markUnsubscribed: false)
                    self.unsubscribeBlockedRequest = UnsubscribeBlockedRequest(info: info, sender: sender, url: url)
                } else {
                    self.hooks.openInBrowser(url)   // open the page; the user confirms there
                    DebugLog.info("unsubscribe: opened \(s) in browser (\(key))")
                    // Hand-off only — "opened the page" is not "unsubscribed".
                    self.subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .browser, target: s),
                                                     for: key, markUnsubscribed: false)
                }
            }
        } else if info.mailto != nil {
            draftUnsubscribeEmail(info, key: key)
        }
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
        // Hand-off only — the draft may never be sent.
        subscriptions.recordAttempt(UnsubscribeAttempt(date: Date(), method: .mailto, target: mailto),
                                    for: key, markUnsubscribed: false)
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
