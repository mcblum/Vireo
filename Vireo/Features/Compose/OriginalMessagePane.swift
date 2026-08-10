import SwiftUI

/// The composer's reference pane: a read-only, scrollable rendering of the
/// carried original (reply quote or forward) BESIDE the editor, so the user
/// can read what they're answering while they write ("when the composer
/// opens I can't see the email" — owner, 2026-08-07).
///
/// Why here and not the reader: the slide-in panel covers the reader column
/// by design — Tahoe WebKit's web-process cursor IPC forces every covered
/// web view to snapshot (PMWebView.setCoveredByOverlay), so "leave the
/// reader visible" isn't an option without main-layout surgery. This pane
/// lives INSIDE the panel, beside (never under) the compose editor: its web
/// view is non-overlapped, so the cursor machinery is untouched.
///
/// Rendering is the READER's own treatment — sanitize (remote images
/// blocked, same placeholders + Load Images escape hatch), linkify,
/// reader.css + theme vars — through the same MailWebView every reader
/// surface uses (JS off, network hard-blocked by the content rule list,
/// cid: images served from the ForwardedOriginal's own staged bytes).
/// Plain-text originals never carry a ForwardedOriginal (their quote IS
/// editable text in the body), so the pane only exists when the original
/// can't be read in the editor.
struct OriginalMessagePane: View {
    let fwd: ForwardedOriginal

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    private var textSize: TextSize { TextSize.from(textSizeRaw) }

    @State private var loadRemote = false
    @State private var doc: String?
    @State private var blockedImages = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let doc {
                MailWebView(html: doc,
                            readerCSS: ReaderView.readerCSS,
                            themeVars: Theme.cssVariables(for: colorScheme, textSize: textSize),
                            prefersDark: colorScheme == .dark,
                            allowRemote: loadRemote,
                            inlineImages: inlineResources)
            } else {
                // One frame while the off-main sanitize runs — hold size, no flash.
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        // Rebuild off-main when the source or the images choice changes. The
        // late-arriving cid bytes don't need a rebuild — MailWebView's image
        // fingerprint re-requests them (2026-08-03 audit, case #9).
        .task(id: "\(loadRemote)|\(fwd.html.hashValue)") { await buildDoc() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: fwd.kind == .replyQuote ? "arrowshape.turn.up.left" : "arrowshape.turn.up.right")
                .font(.body).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(fwd.subject.isEmpty ? "(no subject)" : fwd.subject)
                    .font(.callout).lineLimit(1)
                Text("\(fwd.fromDisplay), \(fwd.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if blockedImages > 0 && !loadRemote {
                Button("Load Images") { loadRemote = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .onContinuousHover { phase in
                        if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
                    }
                    .help("Show this message's remote images. Off by default — remote images can track that you opened the mail.")
            }
        }
        .padding(.horizontal, 16)
        // Pinned to the app-wide bar height so this header and the compose
        // column's top bar read as ONE continuous bar across the divider
        // (owner request 2026-08-07). Show/hide lives in that top bar.
        .frame(height: Theme.toolbarHeight)
        .background(Color.secondary.opacity(0.05))
    }

    private var inlineResources: [String: CIDSchemeHandler.Resource] {
        var out: [String: CIDSchemeHandler.Resource] = [:]
        for img in fwd.inlineImages {
            out[img.cid] = CIDSchemeHandler.Resource(mimeType: img.mimeType, data: img.data)
        }
        return out
    }

    /// The reader-mode document for the carried original — sanitize + linkify,
    /// off-main (SwiftSoup on a big newsletter is real work; the reader's own
    /// html build runs off-main for the same reason).
    private func buildDoc() async {
        let html = fwd.html
        let remote = loadRemote
        let built = await Task.detached(priority: .userInitiated) { () -> (String, Int) in
            let sanitized = HTMLSanitizer.sanitize(html, allowRemoteImages: remote)
            return (Linkify.linkify(inSanitizedHTML: sanitized.html), sanitized.blockedRemoteImageCount)
        }.value
        doc = built.0
        blockedImages = built.1
    }
}

/// The pane/panel width arithmetic, pure so tests pin it.
///
/// The DRAWER model (owner rulings 2026-08-07, two rounds — sticky-wide and
/// snap-narrow both rejected): the compose COLUMN is the stable element.
/// Toggling the pane must never resize the editor in either direction; the
/// pane is a drawer beside it — showing it widens the panel by exactly
/// pane+divider, hiding it collapses exactly that much back. The column's
/// width is decided once per window size (reduced below the classic 62%
/// formula only as far as the pane needs, never under the editor floor).
enum ComposeOriginalPaneLayout {
    static let paneMin: CGFloat = 340
    static let paneMax: CGFloat = 560
    /// The compose editor's floor — the panel's classic minimum width.
    static let editorMin: CGFloat = 560
    /// The scrim sliver that must stay tappable (minimize-on-tap).
    static let scrimMin: CGFloat = 120

    /// The classic slide-in panel formula — a compose with no original in
    /// play (new message, plain-text reply) keeps exactly this.
    static func classicPanelWidth(window: CGFloat) -> CGFloat {
        min(max(window * 0.62, 560), 880)
    }

    /// The drawer's width for a `window`-wide main window; nil = the window
    /// can't host a pane beside a floor-width column with the scrim intact.
    static func paneWidth(window: CGFloat) -> CGFloat? {
        let cap = window - scrimMin - 1 - editorMin   // column at its floor
        guard cap >= paneMin else { return nil }
        return min(max(window * 0.28, paneMin), paneMax, cap)
    }

    /// The compose column's width while an original is in play — IDENTICAL
    /// whether the drawer is open or closed (the ruling). The classic width,
    /// reduced only as far as the pane needs, never below the editor floor.
    static func columnWidth(window: CGFloat) -> CGFloat {
        guard let pane = paneWidth(window: window) else { return classicPanelWidth(window: window) }
        return max(editorMin, min(classicPanelWidth(window: window),
                                  window - scrimMin - 1 - pane))
    }

    /// Slide-in panel width. `paneInPlay` = the draft carries an original
    /// (the drawer exists at all); `paneShown` = the drawer is open.
    static func panelWidth(window: CGFloat, paneInPlay: Bool, paneShown: Bool) -> CGFloat {
        guard paneInPlay, let pane = paneWidth(window: window) else {
            return classicPanelWidth(window: window)
        }
        let column = columnWidth(window: window)
        return paneShown ? column + 1 + pane : column
    }

    /// Pane width inside a FIXED compose surface `available` points wide (a
    /// pop-out window: no drawer to grow — the pane and editor share what the
    /// user gave them). nil = no room; the editor keeps the whole surface.
    static func paneWidth(available: CGFloat) -> CGFloat? {
        let cap = available - editorMin - 1   // 1pt divider
        guard cap >= paneMin else { return nil }
        return min(max(available * 0.38, paneMin), paneMax, cap)
    }
}
