import WebKit
import AppKit
import ImageIO

/// Reply/triage actions for the message a `MailWebView` is showing. Injected into the
/// web view's right-click menu so the reader pane offers the same actions as a list row.
struct MailContextActions {
    let reply: () -> Void
    let replyAll: () -> Void
    let forward: () -> Void
    let toggleFlag: () -> Void
    let toggleUnread: () -> Void
    let archive: () -> Void
    let trash: () -> Void
    /// Un-delete — shown in place of `trash` when `liveState().isTrashed`.
    let restore: () -> Void
    /// Fallen's restore verb — shown INSTEAD of the whole standard cluster
    /// when `liveState().isFallen` (owner ruling 2026-07-23: vault-only
    /// mail offers only Restore/Delete Forever, nowhere else in the menu).
    let restoreFromFallen: () -> Void
    /// §2.4's second restore verb — back into the folder the message was
    /// vaulted from (see `MessageActions.restoreOriginalLabel`).
    let restoreFromFallenToOriginal: () -> Void
    /// Delete Forever only reports the intent — the owning view confirms
    /// (one alert per node), same as every other destructive action here.
    let deleteForever: () -> Void
    let spam: () -> Void
    /// Open the message's raw RFC822 source (inspection — shown on drafts too).
    let viewRawSource: () -> Void
    /// Set (both) when the message is an UNSENT DRAFT: the body menu then
    /// collapses to the draft verbs + inspection, mirroring the block menu —
    /// reply/triage verbs are meaningless on unsent mail. `discardDraft` only
    /// signals intent; the owning view presents the confirmation.
    var editDraft: (() -> Void)? = nil
    var discardDraft: (() -> Void)? = nil
    /// Resolved when the menu OPENS — frozen booleans here were how the body
    /// menu offered "Mark as Read" on the very message being read (opening it
    /// marks it read; the captured snapshot never learned).
    let liveState: () -> MessageActions
}

/// An NSMenuItem backed by a closure (AppKit menu items otherwise need a target + selector).
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, symbol: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

/// A WKWebView that can hand scroll-wheel events up to its enclosing scroll view. A
/// self-sized message block in a conversation is laid out at its full content height, so
/// it has nothing to scroll itself — without this, hovering over a message body would
/// trap the wheel and the whole-thread ScrollView wouldn't move.
/// Serves `cid:` image loads from the rendered message's own MIME parts — the
/// reader "speaks cid natively" (owner's phrase, 2026-07-29) instead of
/// rewriting to data: URIs, which pushed multi-MB base64 strings through the
/// sanitizer's parses and made big images take seconds to open. One handler
/// per pooled web view, registered at configuration time (WebKit requires
/// registration before the view exists); `images` is swapped per render.
final class CIDSchemeHandler: NSObject, WKURLSchemeHandler {
    struct Resource {
        let mimeType: String
        let data: Data
    }

    /// Bare Content-ID → bytes for the document currently rendered.
    var images: [String: Resource] = [:]

    /// The comparison key: brackets and whitespace stripped, case-folded —
    /// senders reference with `<>`s, uppercase CID:, or folded headers.
    static func normalized(_ cid: String) -> String {
        // Whitespace FIRST: " <id> " must not shield the brackets from the trim.
        cid.filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            .lowercased()
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        // A cid URL is opaque: everything after the scheme, percent-decoded.
        let raw = String(url.absoluteString.dropFirst("cid:".count))
        let decoded = raw.removingPercentEncoding ?? raw
        // Exact hit first; then the normalized scan (case/bracket-tolerant).
        let cid = decoded
        let resource = images[cid]
            ?? images.first { Self.normalized($0.key) == Self.normalized(cid) }?.value
        guard let resource else {
            // A miss was silent for two years — this line is what turns "the
            // image doesn't render" into a five-minute diagnosis.
            DebugLog.log("reader: cid miss \(cid) — have [\(images.keys.sorted().joined(separator: ", "))]")
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        // Trust the bytes over the declared type (senders lie; parts default
        // to octet-stream), and hand WebKit only what it can decode: HEIC —
        // every iPhone photo — is transcoded via ImageIO.
        let served = ImageBytes.servable(resource)
        task.didReceive(URLResponse(url: url, mimeType: served.mimeType,
                                    expectedContentLength: served.data.count,
                                    textEncodingName: nil))
        task.didReceive(served.data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// Byte-level image identification + WebKit compatibility (pure; pinned by
/// tests). The declared MIME is a claim; the magic bytes are the truth.
enum ImageBytes {
    /// Sniff the container from magic bytes. nil = not a recognizable image.
    static func sniffedMIME(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "image/jpeg" }
        if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "image/png" }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38 { return "image/gif" }
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return "image/webp" }
        if (b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A) ||
           (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00) { return "image/tiff" }
        // ISO-BMFF: "ftyp" at offset 4; heic/heix/hevc/mif1 brands = HEIF family.
        if b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 {
            let brand = String(decoding: data.subdata(in: 8..<12), as: UTF8.self)
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand) { return "image/heic" }
            if brand == "avif" || brand == "avis" { return "image/avif" }
        }
        return nil
    }

    /// What WebKit's <img> reliably decodes across the supported macOS range.
    static func webKitRenderable(_ mime: String) -> Bool {
        !["image/heic", "image/heif", "image/tiff"].contains(mime.lowercased())
    }

    /// The resource as WebKit should receive it: sniffed MIME when the bytes
    /// disagree with the claim, and a JPEG transcode (ImageIO) for formats
    /// <img> can't decode — a HEIC iPhone photo renders instead of vanishing.
    /// Transcode failure falls back to the original bytes: a maybe-render
    /// beats a guaranteed blank.
    static func servable(_ resource: CIDSchemeHandler.Resource) -> CIDSchemeHandler.Resource {
        let mime = sniffedMIME(resource.data) ?? resource.mimeType
        guard !webKitRenderable(mime) else {
            return CIDSchemeHandler.Resource(mimeType: mime, data: resource.data)
        }
        guard let jpeg = transcodedToJPEG(resource.data) else {
            DebugLog.log("reader: \(mime) transcode FAILED (\(resource.data.count) bytes) — serving original")
            return CIDSchemeHandler.Resource(mimeType: mime, data: resource.data)
        }
        DebugLog.log("reader: transcoded \(mime) → jpeg (\(resource.data.count) → \(jpeg.count) bytes)")
        return CIDSchemeHandler.Resource(mimeType: "image/jpeg", data: jpeg)
    }

    static func transcodedToJPEG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

final class PMWebView: WKWebView {
    var passesScrollToParent = false
    /// The cid: resolver registered on this view's configuration. Set per
    /// render by `MailWebView`, cleared when the view returns to the pool.
    weak var cidHandler: CIDSchemeHandler?
    /// Reply/triage actions for the open message — set per-render by `MailWebView`,
    /// cleared when the view returns to the pool.
    var contextActions: MailContextActions?

    /// ⌘F registration slot (nil = not a find target). MailWebView SETS the
    /// slot; the actual registration follows WINDOW MEMBERSHIP — the view
    /// registers when it is on screen and unregisters the moment it leaves
    /// (or the slot clears). Owner repro 2026-07-20 16:24 proved the registry
    /// can otherwise diverge from the screen: scans landed in a hidden twin
    /// instance while the DISPLAYED view kept its stale paints. Tying
    /// registration to `viewDidMoveToWindow` makes "registered" mean
    /// "on screen" by construction. See `ReaderFindModel.register`.
    var findRegistrationIndex: Int? {
        didSet { if findRegistrationIndex != oldValue { syncFindRegistration() } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncFindRegistration()
    }

    private func syncFindRegistration() {
        if let index = findRegistrationIndex, window != nil {
            ReaderFindModel.register(self, at: index)
        } else {
            ReaderFindModel.unregister(self)
        }
    }

    // MARK: - Compose-cover snapshot (the Tahoe cursor-IPC off-switch)

    /// While the compose panel covers the reader, macOS 26's WebKit keeps pushing
    /// cursor updates FROM THE WEB PROCESS (IPC: WebPageProxy → PageClientImpl::
    /// setCursor) with no z-order or hit-test respect — the pointer over the
    /// compose editor flapped to whatever the covered page showed (verified live:
    /// 143 arrow sets in seconds of hover, stacks straight from the IPC receive;
    /// window hitTest at those points correctly resolved to the compose editor,
    /// so the mouseMoved/mouseEntered oracle gates below never see these). The
    /// new _NSTrackingAreaAKManager feeds WebKit internally, bypassing our
    /// responder overrides. The only reliable off-switch is to stop being a live
    /// tracking target at all: swap in a static snapshot and hide the web view —
    /// hidden views receive no tracking events, so the web process goes quiet,
    /// and the snapshot keeps the reader visually intact in the strip the panel
    /// doesn't cover. Driven by `\.readerCoveredByCompose` via MailWebView.
    private var coverSnapshotView: NSImageView?
    private(set) var isCoveredByOverlay = false

    func setCoveredByOverlay(_ covered: Bool) {
        guard covered != isCoveredByOverlay else { return }
        isCoveredByOverlay = covered
        if covered {
            reportLinkHover(nil)
            takeSnapshot(with: nil) { [weak self] image, _ in
                guard let self, self.isCoveredByOverlay, self.coverSnapshotView == nil else { return }
                // A nil image (snapshot raced the load) still hides the view —
                // killing the cursor fight outranks the strip's pixels.
                if let superview = self.superview {
                    let iv = NSImageView(frame: self.frame)
                    iv.image = image
                    // A picture of the page, never scaled: the view tracks the
                    // reader's size, but a resize under the draft stretched the
                    // capture to fit (1037x721 drawn at 1464x2395, owner
                    // 2026-09-25). Natural size from the top-left, clipped —
                    // the strip beside the composer keeps the page as it was.
                    iv.imageScaling = .scaleNone
                    iv.imageAlignment = .alignTopLeft
                    iv.autoresizingMask = [.width, .height]
                    superview.addSubview(iv, positioned: .above, relativeTo: self)
                    self.coverSnapshotView = iv
                }
                self.isHidden = true
            }
        } else {
            coverSnapshotView?.removeFromSuperview()
            coverSnapshotView = nil
            isHidden = false
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if passesScrollToParent { nextResponder?.scrollWheel(with: event) }
        else {
            super.scrollWheel(with: event)
            probeLink(at: event.locationInWindow)   // content moved under the pointer
        }
    }

    /// Fired after any click inside the view. A `<details>` quote chip
    /// (0.0.70) toggles content height with NO frame change and NO content JS
    /// to observe it — a self-sized conversation block would clip the revealed
    /// quote. The block's coordinator re-measures on click (a no-op when the
    /// height didn't change). Set per render by `MailWebView`; cleared on
    /// pool release.
    var onContentClick: (() -> Void)?

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        onContentClick?()
    }

    /// When a page finishes loading WebKit makes this view first responder, and AppKit
    /// then calls `scrollToVisible` to "reveal" it — which scrolls our SwiftUI ancestors
    /// and shoves the WHOLE window up the moment the reader loads. The view already fills
    /// its pane, so it never needs an ancestor scrolled to be visible: swallow it. (Page-
    /// internal scrolling is WebKit's own machinery, not this NSView method, so it's
    /// unaffected — as is wheel scroll and text selection.)
    override func scrollToVisible(_ rect: NSRect) -> Bool { false }

    /// WebKit re-asserts the web content's cursor (arrow over text, hand over
    /// links) from its own mouse-moved tracking area, which keeps firing when the
    /// compose panel covers the reader — so gate hover on the click oracle
    /// (`NSView.isPointerTarget(at:)`, see CursorOcclusion.swift).
    override func mouseMoved(with event: NSEvent) {
        guard isPointerTarget(at: event.locationInWindow) else { return }
        super.mouseMoved(with: event)
        probeLink(at: event.locationInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        guard isPointerTarget(at: event.locationInWindow) else { return }
        super.mouseEntered(with: event)
        probeLinkAtCurrentMouseLocation()   // entry is not throttled
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        trailingProbe?.cancel()             // a parked probe must not fire on stale coords
        reportLinkHover(nil)
    }

    // MARK: - Link-hover destination (0.0.64, see LinkHover.swift)

    /// Reports the link under the pointer (nil = none). Set per render by
    /// `MailWebView` from the reader's environment; cleared on pool release.
    /// Content JS is disabled, so detection is native: WebKit's own tracking
    /// feeds `mouseMoved` above, and a throttled HOST-INITIATED
    /// `elementFromPoint` hit-test (the measure channel's precedent) resolves
    /// the anchor.
    var onLinkHover: ((LinkHoverInfo?) -> Void)?
    private var lastLinkProbe: TimeInterval = 0
    private var lastReportedHref: String?
    private var linkHoverTracking: NSTrackingArea?

    /// Our OWN tracking area, because nobody else delivers hover here: plain
    /// responder `mouseMoved` only reaches the FIRST responder, and WebKit's
    /// internal tracking rides `_NSTrackingAreaAKManager` on macOS 26 —
    /// bypassing these overrides entirely (the compose-cover saga above
    /// proved it: "the mouseMoved/mouseEntered oracle gates below never see
    /// these"). With an owner-`self` area the overrides fire regardless of
    /// responder state; WebKit tolerates the extra `super.mouseMoved` fine
    /// (cursor updates are idempotent).
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let linkHoverTracking { removeTrackingArea(linkHoverTracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited,
                                            .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        linkHoverTracking = area
    }

    /// Probe wherever the pointer is RIGHT NOW, bypassing the throttle —
    /// entry events and a document loading under a stationary pointer get no
    /// mouseMoved to ride.
    func probeLinkAtCurrentMouseLocation() {
        guard let window, onLinkHover != nil else { return }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        guard bounds.contains(convert(windowPoint, from: nil)) else { return }
        lastLinkProbe = 0
        probeLink(at: windowPoint)
    }

    func reportLinkHover(_ info: LinkHoverInfo?) {
        guard info?.href != lastReportedHref else { return }
        lastReportedHref = info?.href
        onLinkHover?(info)
    }

    /// One-shot launch tripwires: "probing live" proves the tracking area +
    /// sink wiring; a hit-test failure proves the JS channel. Neither line
    /// appearing while hovering = the events aren't arriving at all.
    private static var probeAnnounced = false
    private static var probeErrorAnnounced = false

    private var trailingProbe: DispatchWorkItem?

    private func probeLink(at locationInWindow: NSPoint) {
        guard onLinkHover != nil, !isCoveredByOverlay else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLinkProbe > 0.08 else {
            // Trailing edge: gliding ONTO a link and stopping had its final
            // position throttled away — the capsule only appeared after a
            // wiggle (owner field find 2026-08-09). Re-probe the last seen
            // point once the throttle window passes.
            trailingProbe?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.probeLink(at: locationInWindow) }
            trailingProbe = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
            return
        }
        trailingProbe?.cancel()
        lastLinkProbe = now
        if !Self.probeAnnounced {
            Self.probeAnnounced = true
            DebugLog.log("reader: link-hover probing live")
        }
        let p = convert(locationInWindow, from: nil)
        let y = isFlipped ? p.y : bounds.height - p.y
        // `innerText` needs layout; `textContent` is the cheap fallback for
        // display:none wrappers. Both sliced — mismatch detection only ever
        // needs the first domain-looking token.
        let js = """
        (() => { const el = document.elementFromPoint(\(p.x), \(y));
                 const a = el && el.closest ? el.closest('a[href]') : null;
                 return a ? JSON.stringify({h: a.href, t: (a.innerText || a.textContent || '').slice(0, 200)}) : null; })()
        """
        evaluateJavaScript(js) { [weak self] result, error in
            guard let self else { return }
            if let error, !Self.probeErrorAnnounced {
                Self.probeErrorAnnounced = true
                DebugLog.log("reader: link-hover hit-test failed: \(error.localizedDescription)")
            }
            if let json = result as? String,
               let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String],
               let href = obj["h"] {
                self.reportLinkHover(LinkHoverInfo(href: href, text: obj["t"] ?? ""))
            } else {
                self.reportLinkHover(nil)
            }
        }
    }

    /// Prepend the message's reply/triage actions to WebKit's context menu, so a
    /// right-click on the message body offers the same actions as a right-click in the
    /// list (WebKit's own Copy / Look Up items follow, after a separator).
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let a = contextActions else { return }
        var items: [NSMenuItem]
        if let edit = a.editDraft, let discard = a.discardDraft {
            // Unsent draft — the body menu collapses to the draft verbs +
            // inspection, exactly like the block/list menus (reply/triage
            // verbs are meaningless on unsent mail).
            items = [
                ClosureMenuItem("Edit Draft", symbol: "square.and.pencil", handler: edit),
                .separator(),
                ClosureMenuItem("Discard Draft…", symbol: "trash", handler: discard),
                .separator(),
                ClosureMenuItem("View Raw Source", symbol: "doc.plaintext", handler: a.viewRawSource),
            ]
        } else {
            let s = a.liveState()   // labels from the oracle, at open time
            if s.isFallen {
                // Fallen collapses this menu to Restore/Delete Forever
                // ONLY (owner ruling 2026-07-23) — no reply, no triage, no
                // View Raw Source; every other verb assumes a live server
                // copy. Reading itself (the body rendered under this menu)
                // is unaffected.
                items = [
                    ClosureMenuItem(s.restoreFallenLabel, symbol: "arrow.uturn.backward",
                                     handler: a.restoreFromFallen),
                    ClosureMenuItem(s.restoreOriginalLabel, symbol: "folder",
                                     handler: a.restoreFromFallenToOriginal),
                    ClosureMenuItem(s.deleteForeverLabel, symbol: "trash.slash", handler: a.deleteForever),
                ]
            } else {
                items = [
                    ClosureMenuItem("Reply", symbol: "arrowshape.turn.up.left", handler: a.reply),
                    ClosureMenuItem("Reply All", symbol: "arrowshape.turn.up.left.2", handler: a.replyAll),
                    ClosureMenuItem("Forward", symbol: "arrowshape.turn.up.right", handler: a.forward),
                    .separator(),
                    ClosureMenuItem(s.flagToggle.label, symbol: s.flagToggle.systemImage, handler: a.toggleFlag),
                    ClosureMenuItem(s.readToggle.label, symbol: s.readToggle.systemImage, handler: a.toggleUnread),
                    .separator(),
                    ClosureMenuItem(s.archiveLabel, symbol: "archivebox", handler: a.archive),
                    ClosureMenuItem(s.spamAction.label, symbol: s.spamAction.systemImage, handler: a.spam),
                    s.isTrashed
                        ? ClosureMenuItem(s.restoreLabel, symbol: "arrow.uturn.backward", handler: a.restore)
                        : ClosureMenuItem(s.trashLabel, symbol: "trash", handler: a.trash),
                    .separator(),
                    ClosureMenuItem("View Raw Source", symbol: "doc.plaintext", handler: a.viewRawSource),
                ]
            }
        }
        if menu.numberOfItems > 0 { items.append(.separator()) }   // divide ours from WebKit's Copy / Look Up
        for (i, item) in items.enumerated() { menu.insertItem(item, at: i) }
    }
}

/// Pre-warmed pool of WKWebViews. Cold-starting a web view per message is the
/// single biggest source of perceived jank in slow mail clients — so we keep a
/// few warm and recycle them for the "Original" render path.
@MainActor
final class WebViewPool {
    static let shared = WebViewPool()

    private var available: [WKWebView] = []
    private let warmCount = 3

    private init() {
        for _ in 0..<warmCount { available.append(makeView()) }
    }

    func acquire() -> WKWebView { available.popLast() ?? makeView() }

    func release(_ view: WKWebView) {
        view.loadHTMLString("", baseURL: nil)                       // clear content
        view.configuration.userContentController.removeAllContentRuleLists()  // drop blocking rules
        (view as? PMWebView)?.passesScrollToParent = false          // back to normal internal scroll
        (view as? PMWebView)?.contextActions = nil                  // drop the prior message's menu actions
        (view as? PMWebView)?.setCoveredByOverlay(false)            // never pool a hidden/snapshotted view
        (view as? PMWebView)?.findRegistrationIndex = nil           // a pooled view is never a ⌘F target
        (view as? PMWebView)?.cidHandler?.images = [:]              // drop the prior message's image bytes
        (view as? PMWebView)?.reportLinkHover(nil)                  // the capsule must not outlive the render
        (view as? PMWebView)?.onLinkHover = nil                     // drop the prior reader's hover sink
        (view as? PMWebView)?.onContentClick = nil                  // drop the prior block's re-measure hook
        view.setValue(false, forKey: "drawsBackground")             // Original's opaque canvas → back to transparent
        if available.count < warmCount { available.append(view) }
    }

    private func makeView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        // cid: images resolve from the message's own MIME parts. Registration
        // must precede view creation; the CONFIG retains the handler, the view
        // keeps a weak convenience reference for per-render image swaps.
        let cidHandler = CIDSchemeHandler()
        config.setURLSchemeHandler(cidHandler, forURLScheme: "cid")
        let view = PMWebView(frame: .zero, configuration: config)
        view.cidHandler = cidHandler
        view.setValue(false, forKey: "drawsBackground")  // transparent → themed
        return view
    }
}
