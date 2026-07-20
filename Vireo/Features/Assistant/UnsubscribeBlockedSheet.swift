import SwiftUI

/// Shown when an unsubscribe target — the clicked host, a redirect hop it
/// leads to, or a one-click POST endpoint — is blackholed by the network's
/// DNS filter (Pi-hole & friends): instead of a browser tab or POST dying
/// with a connection error, offer real ways out — send the one-click POST or
/// fetch the page in-app through DoH (many unsubscribe links complete on a
/// bare GET), submit a detected confirm form ("Confirm for Me" — the one
/// click a human would have made), call the user's unblock webhook and resume
/// once the host resolves, open the browser anyway, or fall back to the
/// mailto draft. Every network path records an honest attempt on the
/// subscription's log.
///
/// Root-attachment host: parks the sheet on its own clear background node
/// (one sheet-family modifier per node), and keeps the window root's already
/// enormous expression small enough for the type checker.
struct UnsubscribeBlockedSheetHost: View {
    @EnvironmentObject private var engine: UnsubscribeEngine

    var body: some View {
        Color.clear.sheet(item: $engine.unsubscribeBlockedRequest) { request in
            UnsubscribeBlockedSheet(request: request, engine: engine) {
                engine.unsubscribeBlockedRequest = nil
            }
        }
    }
}

struct UnsubscribeBlockedSheet: View {
    let request: UnsubscribeEngine.UnsubscribeBlockedRequest
    let engine: UnsubscribeEngine
    let dismiss: () -> Void

    private enum Phase {
        case idle
        case fetching
        /// Fetched; when not confirmed done, a detected confirm form enables
        /// "Confirm for Me".
        case fetched(UnsubscribeAttempt, UnsubscribeForm?)
        case submitting
        case submitted(UnsubscribeAttempt)
        /// Webhook fired — polling system DNS until the host resolves, then
        /// the page opens in the browser.
        case waitingUnblock
        case stillBlocked
    }
    @State private var phase: Phase = .idle
    @State private var pollTask: Task<Void, Never>?

    /// How long the unblock wait polls before giving up (webhook → Pi-hole
    /// whitelist → DNS TTL expiry usually lands well inside this).
    private static let unblockPolls = 40          // × pollInterval ≈ 2 min
    private static let pollInterval: Duration = .seconds(3)

    /// The resolver the fetch will use: the Settings choice, or Cloudflare when
    /// Settings says "system" (system DNS is exactly what's blocking us).
    private var dns: UnsubscribeDNS {
        UnsubscribeDNS.current == .system ? .cloudflare : UnsubscribeDNS.current
    }

    /// One-click affordances key on the engine's https-only rule (RFC 8058),
    /// not the raw stored flag — a legacy store's http "one-click" entry gets
    /// the page-fetch flow here, matching the browser hand-off that brought
    /// it to this sheet.
    private var isOneClick: Bool { request.info.silentOneClickURL != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Unsubscribe page is blocked").font(.headline)
                    Text("Your network's DNS filter blocks **\(request.host)**, so this page won't load in your browser.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            statusArea

            HStack(spacing: 8) {
                Spacer()
                buttons
            }
        }
        .padding(18)
        .frame(width: 520)
        .onDisappear { pollTask?.cancel() }
    }

    // MARK: - Status

    @ViewBuilder private var statusArea: some View {
        switch phase {
        case .idle:
            Text(isOneClick
                 ? "Vireo can send the one-click unsubscribe for you through \(dns.label), which bypasses the filter for just this request."
                 : "Vireo can fetch the page for you through \(dns.label), which bypasses the filter for just this request.")
                .font(.callout)
        case .fetching:
            progressLine(isOneClick
                         ? "Sending the one-click unsubscribe via \(dns.label)…"
                         : "Fetching via \(dns.label)…")
        case .submitting:
            progressLine("Submitting the confirmation via \(dns.label)…")
        case .fetched(let attempt, let form):
            VStack(alignment: .leading, spacing: 6) {
                resultView(attempt)
                if attempt.succeeded != true, let form {
                    Label("The page has a “\(form.submitLabel)” button — Vireo can press it for you.",
                          systemImage: "hand.point.up.left")
                        .font(.callout)
                }
            }
        case .submitted(let attempt):
            resultView(attempt)
        case .waitingUnblock:
            progressLine(isOneClick
                         ? "Webhook called — waiting for \(request.host) to become reachable, then the unsubscribe sends automatically…"
                         : "Webhook called — waiting for \(request.host) to become reachable, then it opens in your browser…")
        case .stillBlocked:
            Label("Still blocked after two minutes. If your automation allowed the domain, DNS caches may need longer — or open the filter's admin page and allow \(request.host) yourself.",
                  systemImage: "hourglass")
                .font(.callout).foregroundStyle(.orange)
        }
    }

    private func progressLine(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }

    /// Honest outcome line, in the attempt log's vocabulary: confirmed success,
    /// fetched-but-unknowable (a page that needs a human), or failure.
    @ViewBuilder private func resultView(_ attempt: UnsubscribeAttempt) -> some View {
        switch attempt.succeeded {
        case .some(true):
            Label("Unsubscribed — the server confirmed it.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.green)
        case .none:
            VStack(alignment: .leading, spacing: 4) {
                Label("Fetched the page (HTTP \(attempt.httpStatus.map(String.init) ?? "?")), but it didn't confirm an unsubscribe.",
                      systemImage: "questionmark.circle")
                    .font(.callout).foregroundStyle(.orange)
                Text("It may need something Vireo can't do for you. "
                     + (request.info.mailto != nil
                        ? "Try the email option, or allow \(request.host) in your DNS filter."
                        : "Allow \(request.host) in your DNS filter, then open it in your browser."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .some(false):
            Label(attempt.error ?? attempt.httpStatus.map { "The server answered HTTP \($0)." } ?? "The request failed.",
                  systemImage: "xmark.circle")
                .font(.callout).foregroundStyle(.red)
        }
    }

    // MARK: - Buttons

    @ViewBuilder private var buttons: some View {
        switch phase {
        case .idle:
            secondaryButtons
            prominent(isOneClick ? "Unsubscribe for Me" : "Fetch Page for Me") { fetch() }
        case .fetching, .submitting:
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        case .fetched(let attempt, let form):
            if attempt.succeeded == true {
                prominent("Done") { dismiss() }
            } else {
                secondaryButtons
                if let form {
                    prominent("Confirm for Me") { submit(form) }
                } else {
                    Button("Try Again") { fetch() }
                }
            }
        case .submitted(let attempt):
            if attempt.succeeded == true {
                prominent("Done") { dismiss() }
            } else {
                secondaryButtons
                Button("Try Again") { fetch() }
            }
        case .waitingUnblock:
            Button("Cancel") { pollTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
        case .stillBlocked:
            secondaryButtons
            Button("Keep Waiting") { waitForUnblock(fireWebhook: false) }
        }
    }

    /// The always-available escape hatches (Cancel / mailto / browser-anyway /
    /// webhook). One row; the phase-specific primary action sits to their right.
    @ViewBuilder private var secondaryButtons: some View {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        if request.info.mailto != nil {
            Button("Email Instead") {
                engine.draftUnsubscribeEmail(for: request)
                dismiss()
            }
        }
        Button("Open Anyway") {
            engine.openUnsubscribeInBrowserAnyway(request)
            dismiss()
        }
        if UnsubscribeWebhook.url != nil {
            Button("Unblock via Webhook") { waitForUnblock(fireWebhook: true) }
        }
    }

    private func prominent(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
    }

    // MARK: - Actions

    /// The primary DoH action: for a one-click list the RFC 8058 POST itself
    /// (the honest thing — the sheet exists because the system-DNS POST was
    /// doomed); otherwise a page fetch, with confirm-form detection.
    private func fetch() {
        phase = .fetching
        Task {
            if isOneClick {
                let attempt = await engine.retryOneClick(request, dns: dns)
                phase = .fetched(attempt, nil)
            } else {
                let (attempt, form) = await engine.fetchUnsubscribePage(request, dns: dns)
                phase = .fetched(attempt, form)
            }
        }
    }

    private func submit(_ form: UnsubscribeForm) {
        phase = .submitting
        Task {
            let attempt = await engine.submitUnsubscribeForm(form, for: request, dns: dns)
            phase = .submitted(attempt)
        }
    }

    /// Fire the unblock webhook (optionally), then poll system DNS until the
    /// host stops being blackholed — at which point the ORIGINAL intent
    /// resumes: a one-click list sends its silent POST (now resolvable), a
    /// page hand-off re-runs the full preflighted/verified hand-off (probe →
    /// optimistic flip on a 2xx) and the sheet closes.
    private func waitForUnblock(fireWebhook: Bool) {
        phase = .waitingUnblock
        pollTask?.cancel()
        pollTask = Task {
            if fireWebhook {
                _ = await engine.fireUnsubscribeBlockedWebhook(request)
                // A failed webhook still polls: the user may unblock by hand.
            }
            for _ in 0..<Self.unblockPolls {
                guard !Task.isCancelled else { return }
                if await !UnsubscribePreflight.hostBlackholed(request.host) {
                    guard !Task.isCancelled else { return }
                    if isOneClick {
                        let attempt = await engine.retryOneClick(request, dns: .system)
                        guard !Task.isCancelled else { return }
                        phase = .fetched(attempt, nil)
                    } else {
                        // Resume the FULL hand-off, not the blind override:
                        // the host resolves now, so the probe can walk the
                        // redirect chain, verify the page loads, and flip
                        // the row optimistically (field find 2026-07-19: the
                        // post-unblock open skipped verification, so the
                        // Chewy row never flipped and the header gave no
                        // feedback). A still-blocked deeper hop re-presents
                        // this sheet with the new host.
                        engine.browserHandOff(request.url, info: request.info, sender: request.sender)
                        dismiss()
                    }
                    return
                }
                try? await Task.sleep(for: Self.pollInterval)
            }
            if !Task.isCancelled { phase = .stillBlocked }
        }
    }
}
