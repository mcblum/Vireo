import SwiftUI
import WebKit
import AppKit

/// The single WebKit-based mail renderer, used by both reader modes.
///
/// - JavaScript is disabled.
/// - Remote resources (tracking pixels, remote images/CSS) are **blocked** via a
///   content rule list until `allowRemote` is true — privacy *and* speed.
/// - In Reader mode, `readerCSS` (our typographic reset) is injected so the
///   message inherits Vireo's look instead of the sender's markup.
///
/// Web views come from the pre-warmed `WebViewPool` so opening a message never
/// pays cold-start cost.
/// True while the main window's compose panel covers the reader — every hosted
/// web view swaps to a static snapshot so Tahoe WebKit's web-process cursor IPC
/// can't fight the compose editor's pointer (see PMWebView.setCoveredByOverlay).
/// Set ONCE on the main window's detail pane; message windows never set it, so
/// their readers stay live.
private struct ReaderCoveredByComposeKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var readerCoveredByCompose: Bool {
        get { self[ReaderCoveredByComposeKey.self] }
        set { self[ReaderCoveredByComposeKey.self] = newValue }
    }
}

extension ParsedMessage {
    /// This message's fetched embedded images in the shape the web view's cid:
    /// handler serves (mime looked up from the part inventory).
    var inlineImageResources: [String: CIDSchemeHandler.Resource] {
        var out: [String: CIDSchemeHandler.Resource] = [:]
        for (cid, data) in inlineData {
            let mime = inlineParts.first { $0.contentID == cid }?.mimeType
                ?? orphanImageParts.first { $0.contentID == cid }?.mimeType
                ?? "image/png"
            out[cid] = CIDSchemeHandler.Resource(mimeType: mime, data: data)
        }
        return out
    }
}

struct MailWebView: NSViewRepresentable {
    let html: String
    var readerCSS: String? = nil          // nil = Original mode (sender's own styling)
    var themeVars: [String: String] = [:] // injected as :root CSS vars (Reader mode)
    /// Reader mode only: render the page (and its scrollbars/controls) dark. Original
    /// mode ignores this — sender markup is designed for white and always stays light.
    var prefersDark: Bool = false
    var allowRemote: Bool = false
    /// Embedded (`cid:`) images for the rendered document, bare Content-ID →
    /// bytes. Served by the view's CIDSchemeHandler; always allowed — these
    /// are the message's OWN parts, already on disk, no network involved.
    var inlineImages: [String: CIDSchemeHandler.Resource] = [:]
    /// Called with a message id when the user clicks a message header in the thread
    /// timeline (a `pmfocus:` link). JS is disabled in the web view, so selection rides
    /// on link navigation, not a script bridge.
    var onPick: ((String) -> Void)? = nil
    /// Called with every http(s) link BEFORE the view hands it to the system
    /// browser. Return true to CONSUME the click — the handler owns opening it
    /// (the unsubscribe engine preflights known unsubscribe targets and may
    /// divert to the blocked sheet instead of a dead tab). False = the view
    /// opens it normally.
    var onExternalLink: ((URL) -> Bool)? = nil
    /// Called with the rfc822 part id when the user clicks an embedded
    /// forward card's "Open in New Window" link (`pmembed:` — same
    /// JS-free link-navigation channel as `pmfocus:`). The host view knows
    /// which message carries the part and owns opening the window.
    var onOpenEmbedded: ((Int) -> Void)? = nil
    /// Called with the card INDEX (document order) when the user clicks an
    /// inline forward card's "Open in New Window" link (`pmfwd:`) — the
    /// window re-builds the carrier's reader HTML and extracts that card.
    var onOpenForwardCard: ((Int) -> Void)? = nil
    /// When set, the view reports its rendered content height (so a per-message block in
    /// the conversation can size to its message). Measured via host-initiated
    /// `evaluateJavaScript` — which works even though *content* JS is disabled.
    var onHeight: ((CGFloat) -> Void)? = nil
    /// Tight padding + no internal scroll, for rendering one message inside a block (the
    /// block, not the web view, owns the gutter and the scrolling).
    var compact: Bool = false
    /// Reply/triage actions for this message, surfaced in the body's right-click menu.
    var contextActions: MailContextActions? = nil
    /// True when this view renders the reader's ACTIVE message — it registers
    /// itself as what File ▸ Print… (⌘P) prints. See `MessagePrinter`.
    var printTarget: Bool = false
    /// When set, this view is a ⌘F find target: the rendered block at this
    /// position (0 = top) of the MAIN reader — every conversation block
    /// registers (so find spans the whole thread), a single full-page render
    /// registers at 0. nil = never searchable (standalone message windows:
    /// ⌘F drives the main window's reader, the Message-menu convention — a
    /// window's views registering would clobber the main reader's search).
    /// See `ReaderFindModel.register`.
    var findIndex: Int? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let view = WebViewPool.shared.acquire()
        if printTarget { MessagePrinter.target = view }
        // ⌘F: assign the block's registration SLOT — the view registers
        // itself when (and only while) it is actually in a window (see
        // PMWebView.findRegistrationIndex; owner repro 2026-07-20 16:24:
        // unconditional registration let a hidden twin instance hold the
        // slot while the displayed view kept stale paints).
        if let pm = view as? PMWebView { pm.findRegistrationIndex = findIndex }
        else if let findIndex { ReaderFindModel.register(view, at: findIndex) }
        view.navigationDelegate = context.coordinator
        view.configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        // Original mode: email is designed for a white page, so force a light
        // appearance — the system's dark mode mustn't darken the canvas and leave
        // dark email text on a dark background. Reader mode (prefersDark) is fully
        // restyled by reader.css, so it can follow a dark appearance. Re-applied in
        // updateNSView because pooled views are reused across modes.
        view.appearance = NSAppearance(named: prefersDark ? .darkAqua : .aqua)
        Self.setDrawsBackground(drawsOpaqueCanvas, on: view, coordinator: context.coordinator)
        // Hide until the first content paint (revealed in didFinish). A freshly-acquired
        // pooled view is laid out at 0×0 before SwiftUI sizes it and the content loads;
        // showing that produced the "blank scrollbar flashes mid-pane on first open" jank.
        // A safety timer reveals it even if the load never finishes, so the reader pane
        // can't be left blank.
        view.alphaValue = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak view] in
            if let view, view.alphaValue < 1 { view.alphaValue = 1 }
        }
        // Self-sizing blocks re-measure when their width changes (the content reflows).
        if onHeight != nil {
            view.postsFrameChangedNotifications = true
            context.coordinator.frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: view, queue: .main
            ) { [weak view, weak coordinator = context.coordinator] _ in
                if let view { coordinator?.scheduleMeasure(view) }
            }
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.onPick = onPick       // keep current even when the document is unchanged
        context.coordinator.onExternalLink = onExternalLink
        context.coordinator.onOpenEmbedded = onOpenEmbedded
        context.coordinator.onOpenForwardCard = onOpenForwardCard
        context.coordinator.onHeight = onHeight
        // Keep the ⌘P and ⌘F registrations tracking the current render (before
        // the document guard — the flags can flip without the document changing,
        // and a block's position can shift when the thread splices). The ⌘F
        // slot assignment is idempotent and window-gated — an update pass on a
        // stale off-screen instance can NEVER (re-)register it (16:24 repro).
        if printTarget { MessagePrinter.target = view }
        else if MessagePrinter.target === view { MessagePrinter.target = nil }
        if let pm = view as? PMWebView { pm.findRegistrationIndex = findIndex }
        else if let findIndex { ReaderFindModel.register(view, at: findIndex) }
        else { ReaderFindModel.unregister(view) }
        // Pooled views are reused across modes/messages — set the appearance every
        // render so a view that last showed a dark Reader message can't carry that
        // into a light Original render (or vice versa).
        let wantAppearance: NSAppearance.Name = prefersDark ? .darkAqua : .aqua
        if view.appearance?.name != wantAppearance { view.appearance = NSAppearance(named: wantAppearance) }
        // Same reuse rule for the canvas: Original's white comes from the view.
        Self.setDrawsBackground(drawsOpaqueCanvas, on: view, coordinator: context.coordinator)
        (view as? PMWebView)?.passesScrollToParent = compact   // block bodies don't trap conversation scroll
        (view as? PMWebView)?.contextActions = contextActions  // right-click menu reflects the current message
        // Compose panel up → snapshot-swap (cursor-IPC off-switch); down → live again.
        (view as? PMWebView)?.setCoveredByOverlay(context.environment.readerCoveredByCompose)
        // Link-hover destination capsule (LinkHover.swift) — the reader's sink
        // rides the environment, the `readerCoveredByCompose` idiom, so every
        // rendered block (and standalone windows) inherits it untouched.
        (view as? PMWebView)?.onLinkHover = context.environment.onLinkHover
        // Self-sized blocks re-measure after a click: a quote chip (<details>)
        // toggle changes content height with no frame change and no content JS
        // to report it. Two passes — one right after WebKit toggles, one after
        // layout settles; measure() no-ops when the height is unchanged.
        if onHeight != nil {
            (view as? PMWebView)?.onContentClick = { [weak view, weak coordinator = context.coordinator] in
                guard let view, let coordinator else { return }
                coordinator.scheduleMeasure(view)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak view, weak coordinator] in
                    if let view { coordinator?.scheduleMeasure(view) }
                }
            }
        } else {
            (view as? PMWebView)?.onContentClick = nil
        }
        // Embedded-image bytes for this document — must be in place BEFORE the
        // load below fires the cid: subresource requests.
        (view as? PMWebView)?.cidHandler?.images = inlineImages
        let document = wrap(html)
        // SwiftUI calls updateNSView on EVERY re-render (selection change, hover,
        // any observed state). Reloading the web view each time is a heavy,
        // main-thread reflow for nothing — only reload when what we'd render
        // actually changed. The image fingerprint matters: cid: references
        // leave the DOCUMENT byte-identical before and after inlineData
        // resolves, so bytes arriving late never triggered the reload that
        // would re-request them (2026-08-03 image audit, case #9).
        let imageFingerprint = inlineImages.count &* 1_000_003
            &+ inlineImages.values.reduce(0) { $0 &+ $1.data.count }
        guard document != context.coordinator.lastDocument
                || allowRemote != context.coordinator.lastAllowRemote
                || imageFingerprint != context.coordinator.lastImageFingerprint else { return }
        context.coordinator.lastDocument = document
        context.coordinator.lastAllowRemote = allowRemote
        context.coordinator.lastImageFingerprint = imageFingerprint
        applyRemotePolicy(to: view) {
            // baseURL nil → relative refs don't resolve; remote refs are governed
            // by the content rule list applied above.
            view.loadHTMLString(document, baseURL: nil)
        }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        if let obs = coordinator.frameObserver { NotificationCenter.default.removeObserver(obs) }
        coordinator.frameObserver = nil
        if MessagePrinter.target === view { MessagePrinter.target = nil }
        (view as? PMWebView)?.findRegistrationIndex = nil
        ReaderFindModel.unregister(view)   // belt for non-PMWebView paths
        WebViewPool.shared.release(view)
    }

    // MARK: - Document assembly

    /// In a per-message block the block owns the gutter + scrolling, so trim the page
    /// padding, drop the readable-width cap, and hide overflow (the frame is sized to
    /// content, so scroll-wheel events chain up to the conversation's ScrollView).
    private var compactCSS: String {
        compact ? "html,body{overflow-x:hidden;} body{padding:2px 2px 8px !important; max-width:none !important; margin:0 !important;}" : ""
    }

    /// Original mode = no reader CSS and no theme vars: the sender's markup.
    var isOriginalMode: Bool { readerCSS == nil && themeVars.isEmpty }

    /// Original mode paints its white canvas with the VIEW, not with CSS.
    /// Pooled views are transparent (Reader themes them); a CSS
    /// `html { background }` would stop a sender's body background from
    /// propagating to the canvas — the full-bleed newsletter bug. An opaque
    /// view canvas sits BEHIND the document, so the sender's colour still
    /// paints over it, and mail that sets no background reads on white.
    var drawsOpaqueCanvas: Bool { isOriginalMode }

    /// Original mode's one layout aid: an unsized image may not overflow a
    /// narrow pane. `:where()` makes it zero-specificity (any sender rule
    /// wins) and it skips every image whose author fixed a height —
    /// shrinking only the width of those would squash them, and the old
    /// `height: auto` collapsed spacer GIFs and blocked (unloaded) images
    /// in table layouts. Internal for OriginalModeDocumentTests.
    static let originalImageFitCSS =
        #":where(img:not([height]):not([style*="height"])) { max-width: 100%; }"#

    /// Internal (not private) so ReaderFindWebKitTests can load the REAL
    /// wrapped document — CSS, vars, and all — into a real WKWebView.
    func wrap(_ body: String) -> String {
        // Original mode means the sender's HTML, untouched (owner ruling
        // 2026-10-02 — a school newsletter's teal full-bleed background
        // stopped at our 860px cap with white beside it, and its centred
        // table was squeezed by our padding). The wrapper injects only what
        // the APP needs: a light color-scheme (Original is pinned light),
        // the scrollbar styling, the ⌘F highlight rules + their LIGHT colour
        // variables, and the zero-specificity image fit. No width cap,
        // padding, font, or background — the reading treatment is Reader
        // mode's job. Compact blocks still apply compactCSS (their
        // measurement needs a zero body margin).
        guard !isOriginalMode else {
            let findVars = Theme.findCSSVariables(dark: false)
                .map { "\($0.key): \($0.value);" }.sorted().joined(separator: " ")
            return """
            <!DOCTYPE html><html><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="color-scheme" content="light">
            <style>:root { color-scheme: light; \(findVars) } \(Self.originalImageFitCSS)\(compactCSS)\(Self.scrollbarCSS)\(Self.findHighlightCSS)</style>
            </head><body>\(body)</body></html>
            """
        }
        let vars = themeVars.map { "\($0.key): \($0.value);" }.sorted().joined(separator: " ")
        let root = vars.isEmpty ? "" : ":root { \(vars) }"
        // Reader mode is fully restyled, so the page can honor a dark color-scheme
        // (form controls, default scrollbars) when prefersDark is set.
        let colorScheme = prefersDark ? "dark" : "light"
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="\(colorScheme)">
        <style>\(root)\n\(readerCSS ?? "")\n\(compactCSS)\n\(Self.scrollbarCSS)\n\(Self.findHighlightCSS)</style></head><body>\(body)</body></html>
        """
    }

    /// Style the WebKit scrollbar so it reads as a thin, light overlay thumb rather
    /// than the heavy dark slab the default legacy scroller paints on a transparent
    /// (drawsBackground = false) web view.
    private static let scrollbarCSS = """
    ::-webkit-scrollbar { width: 11px; height: 11px; }
    ::-webkit-scrollbar-track { background: transparent; }
    ::-webkit-scrollbar-thumb {
        background: rgba(140,140,148,0.45);
        border-radius: 6px;
        border: 3px solid transparent;
        background-clip: content-box;
    }
    ::-webkit-scrollbar-thumb:hover { background: rgba(140,140,148,0.7); }
    ::-webkit-scrollbar-corner { background: transparent; }
    """

    /// ⌘F highlight styling (CSS Custom Highlight API, WebKit 17.2+). The
    /// highlight NAMES must match what `ReaderFindModel`'s scripts register
    /// (pinned together in ReaderFindTests). Colors ride the `--find-*`
    /// variables (`Theme.findCSSVariables`, injected in both wrap branches)
    /// with literal light-value fallbacks so a match stays visible even if
    /// the vars ever fail to inject. Internal (not private) for the test pin.
    static let findHighlightCSS = """
    ::highlight(\(ReaderFindModel.highlightName)) { background-color: var(--find-wash, rgba(217, 145, 47, 0.28)); }
    ::highlight(\(ReaderFindModel.activeHighlightName)) { background-color: var(--find-active, #d9912f); color: var(--find-active-ink, #1c1c1e); }
    """

    /// Toggle the web view's own canvas (the pool's KVC switch — WKWebView
    /// has no public API for it on macOS). The coordinator remembers what it
    /// last set so the per-render update pass doesn't re-poke WebKit.
    static func setDrawsBackground(_ draws: Bool, on view: WKWebView, coordinator: Coordinator) {
        guard coordinator.lastDrawsBackground != draws else { return }
        coordinator.lastDrawsBackground = draws
        view.setValue(draws, forKey: "drawsBackground")
    }

    // MARK: - Remote-content blocking

    /// Compile-once rule list that blocks every network load. The `cid:`
    /// exception lets the view's own scheme handler serve a message's embedded
    /// images — those are local MIME parts, not network fetches, so blocking
    /// them protects nothing and broke every inline image.
    static let blockAllRules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^cid:"},"action":{"type":"ignore-previous-rules"}}]
    """

    /// Compiled block-all rule list, compiled once and reused. Compiling a
    /// `WKContentRuleList` is expensive; doing it per message (or per render) was
    /// a needless cost.
    private static var cachedRuleList: WKContentRuleList?

    private func applyRemotePolicy(to view: WKWebView, then load: @escaping () -> Void) {
        let controller = view.configuration.userContentController
        if allowRemote {
            controller.removeAllContentRuleLists()
            load()
            return
        }
        if let cached = Self.cachedRuleList {
            controller.removeAllContentRuleLists()
            controller.add(cached)
            load()
            return
        }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "block-remote-v2",   // v2: cid: exception; new id so a store-cached v1 can't serve
            encodedContentRuleList: Self.blockAllRules
        ) { list, _ in
            if let list { Self.cachedRuleList = list }
            controller.removeAllContentRuleLists()
            if let list { controller.add(list) }
            load()
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastDocument: String?
        var lastAllowRemote: Bool?
        var lastImageFingerprint = 0
        var lastDrawsBackground: Bool?
        var onPick: ((String) -> Void)?
        var onExternalLink: ((URL) -> Bool)?
        var onOpenEmbedded: ((Int) -> Void)?
        var onOpenForwardCard: ((Int) -> Void)?
        var onHeight: ((CGFloat) -> Void)?
        var frameObserver: NSObjectProtocol?
        private var lastHeight: CGFloat = 0
        private var measureWork: DispatchWorkItem?

        /// Report the rendered content height (host-initiated JS — allowed even with
        /// content JS disabled). Fired after load and whenever the view's width changes.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // On load WebKit focuses/reveals content (an autofocus field, the first link,
            // a :target anchor), scrolling the page — which for a tall email or a thread
            // block yanks the reader (and, bubbling past a full-height block, the window)
            // upward. Pin the content to the top after paint. Host-initiated JS is allowed
            // even with content JS disabled (same channel as `measure`).
            webView.evaluateJavaScript("window.scrollTo(0,0)", completionHandler: nil)
            measure(webView)
            // Images (cid subresources, late layout) can grow the document
            // AFTER the load event — a single measurement then clipped the
            // trailing image off the block with no way to scroll to it
            // (2026-08-03 image audit, case #8). Two delayed re-measures
            // catch the late layout; `measure` no-ops when nothing changed.
            for delay in [0.3, 1.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
                    if let webView { self?.measure(webView) }
                }
            }
            // Reveal now that the content has painted (see makeNSView) — a quick fade so
            // the first message doesn't pop in.
            if webView.alphaValue < 1 {
                NSAnimationContext.runAnimationGroup { $0.duration = 0.1; webView.animator().alphaValue = 1 }
            }
            // A document rendered UNDER a stationary pointer gets no mouseMoved
            // to ride — probe the resting position once so a link already
            // under the cursor shows its destination without a wiggle.
            (webView as? PMWebView)?.probeLinkAtCurrentMouseLocation()
        }

        /// macOS kills the web-content process on sleep/memory pressure; the
        /// view then renders BLANK and WebKit waits for someone to reload.
        /// The document didn't change, so the updateNSView guard never fired —
        /// a slept Mac woke to an empty email until the user clicked away and
        /// back (field find 2026-08-03, the cat picture). Reload the last
        /// document directly: the cid handler's image map and the content
        /// rule list live on the configuration and survive the new process.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DebugLog.log("reader: web content process terminated — reloading last document")
            guard let doc = lastDocument else { return }
            webView.loadHTMLString(doc, baseURL: nil)
        }

        func scheduleMeasure(_ webView: WKWebView) {
            guard onHeight != nil else { return }
            measureWork?.cancel()
            let work = DispatchWorkItem { [weak self, weak webView] in
                if let webView { self?.measure(webView) }
            }
            measureWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        }

        /// `documentElement.scrollHeight` is clamped to the layout viewport —
        /// the view's CURRENT frame, which is the last reported height — so a
        /// block could only ever grow: collapsing a quote chip re-measured
        /// exactly the old height and the block kept the acres of blank space
        /// (0.0.70 field find). The BODY is content-sized (margin 0, no height
        /// rule in wrap()), so its box shrinks with the content; the max with
        /// `body.scrollHeight` keeps overflowing/late-layout content counted
        /// (2026-08-03 image audit, case #8).
        static let measureJS =
            "Math.ceil(Math.max(document.body.scrollHeight, document.body.getBoundingClientRect().height))"

        private func measure(_ webView: WKWebView) {
            guard let onHeight else { return }
            webView.evaluateJavaScript(Self.measureJS) { [weak self] result, _ in
                guard let self, let n = result as? NSNumber else { return }
                let h = CGFloat(n.doubleValue)
                guard h > 0, abs(h - self.lastHeight) > 0.5 else { return }
                self.lastHeight = h
                onHeight(h)
            }
        }

        /// What a user-activated link click does. Pure so the scheme allowlist
        /// is unit-testable (ReaderLinkPolicyTests) — the coordinator below
        /// only executes the decision.
        enum LinkClickAction: Equatable {
            case focus(String)         // pmfocus: → select that thread message
            case openEmbedded(Int)     // pmembed: → open that rfc822 part's window
            case openForwardCard(Int)  // pmfwd: → open that inline forward card's window
            case openExternal          // http/https/mailto → hand to macOS
            case block                 // everything else (file:, javascript:, data:, …)
        }

        /// Allowlist policy for a clicked link: `pmfocus:` selects, http(s) and
        /// mailto exit to the OS, and ANY other scheme is blocked — never
        /// allowed to navigate the mail web view (file: could read local files
        /// into a WebKit context rendering attacker HTML).
        static func clickAction(for url: URL) -> LinkClickAction {
            switch url.scheme?.lowercased() {
            case "pmfocus":
                let raw = String(url.absoluteString.dropFirst("pmfocus:".count))
                guard let id = raw.removingPercentEncoding, !id.isEmpty else { return .block }
                return .focus(id)
            case "pmembed":
                // Strictly an integer part id — anything else is blocked like
                // any unknown scheme.
                let raw = String(url.absoluteString.dropFirst("pmembed:".count))
                guard let part = Int(raw), part >= 0 else { return .block }
                return .openEmbedded(part)
            case "pmfwd":
                // Same strict-integer rule. A sender CAN author a pmfwd link
                // (the protocol survives the clean allowlist so our own card
                // links do) — worst case it opens a window on one of their
                // own message's sanitized cards, or the honest empty state.
                let raw = String(url.absoluteString.dropFirst("pmfwd:".count))
                guard let index = Int(raw), index >= 0 else { return .block }
                return .openForwardCard(index)
            case "http", "https", "mailto":
                return .openExternal
            default:
                return .block
            }
        }

        /// Intercept `pmfocus:` links (a thread-message header click → select it); let our
        /// own `loadHTMLString` through (navigationType .other); send http(s)/mailto clicks
        /// to the default browser — unless the consuming handler owns the click (the
        /// unsubscribe engine's preflighted hand-off); cancel every other clicked
        /// scheme outright.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard navigationAction.navigationType == .linkActivated else {
                decisionHandler(.allow)
                return
            }
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            switch Self.clickAction(for: url) {
            case .focus(let id):
                onPick?(id)
            case .openEmbedded(let partID):
                onOpenEmbedded?(partID)
            case .openForwardCard(let index):
                onOpenForwardCard?(index)
            case .openExternal:
                // http(s) clicks offer the handler first; true = it consumed
                // the click and owns the open (see onExternalLink).
                let consumed = url.scheme?.lowercased() != "mailto" && (onExternalLink?(url) ?? false)
                if !consumed { NSWorkspace.shared.open(url) }
            case .block:
                break
            }
            decisionHandler(.cancel)
        }
    }
}
