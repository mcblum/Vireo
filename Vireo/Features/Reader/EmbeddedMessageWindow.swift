import SwiftUI

/// Payload for a forward-in-its-own-window (a forward card's "Open in New
/// Window" link): the carrier message plus which forward to show. Hashable
/// so the WindowGroup keys windows by it — re-opening the same card fronts
/// the existing window. The subject rides along only for the title, so the
/// window is named before the content loads.
struct EmbeddedMessageWindowRequest: Codable, Hashable {
    /// Which forward this window shows.
    enum Source: Codable, Hashable {
        /// A real `message/rfc822` (.eml) attachment — re-fetch the part
        /// bytes and re-parse them (the inline card's own resolution path).
        case rfc822Part(Int)
        /// An inline forward (Gmail/Outlook markup pasted into the body) —
        /// re-build the carrier's reader HTML and extract the card at this
        /// document-order index (see `HTMLSanitizer.forwardCardContent`).
        case inlineCard(Int)
    }
    let parentMessageID: String
    let source: Source
    var subject: String = ""
}

/// A forwarded message alone in a window at full width — the inline card's
/// escape hatch for cramped content. Read-only by design: a forward inside
/// another message has no store identity of its own, so there is nothing to
/// reply to, tag, or archive. Content is re-derived from the carrier message
/// rather than carried through the Codable request.
struct EmbeddedMessageWindowView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue

    let request: EmbeddedMessageWindowRequest

    @State private var html: String?     // built page body, once the content resolves
    @State private var inlineImages: [String: CIDSchemeHandler.Resource] = [:]
    @State private var failed = false    // fetch, parse, or extraction failed — factual fallback

    var body: some View {
        Group {
            if let html {
                // Reader-styled, remote images blocked: a forwarded (foreign)
                // message never inherits the carrier's Load Images.
                MailWebView(html: html, readerCSS: ReaderView.readerCSS,
                            themeVars: Theme.cssVariables(for: colorScheme,
                                                          textSize: TextSize.from(textSizeRaw)),
                            prefersDark: colorScheme == .dark,
                            allowRemote: false,
                            inlineImages: inlineImages)
            } else if failed {
                Text("This forwarded message can't be shown — the original may have been deleted.")
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.readerSurfaceColor(for: colorScheme))
        .navigationTitle(request.subject.isEmpty ? "Forwarded Message" : request.subject)
        .task { await load() }
    }

    private func load() async {
        switch request.source {
        case .rfc822Part(let partID):
            await loadRFC822Part(partID)
        case .inlineCard(let index):
            await loadInlineCard(index)
        }
    }

    /// .eml attachment: part bytes → EmbeddedMessageParser → the card's
    /// inner render as the whole page (the title bar plays the card label).
    private func loadRFC822Part(_ partID: Int) async {
        guard let bytes = try? await state.notmuch.attachmentData(messageID: request.parentMessageID,
                                                                  partID: partID),
              !bytes.isEmpty else {
            failed = true
            return
        }
        // Parse + sanitize off the main actor — the same nonisolated render
        // the inline card uses; a marketing-mail .eml can sanitize slowly.
        let built = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let parsed = EmbeddedMessageParser.parse(bytes, partID: partID) else { return nil }
            return ReaderHTML.forwardCardInnerHTML(for: parsed)
        }.value
        if let built { html = built } else { failed = true }
    }

    /// Inline forward: re-run the reader build on the carrier message (same
    /// cache, same pipeline — indexes and rendering match the card the user
    /// clicked) and extract that card's content. The carrier's cid images
    /// resolve first so a forwarded photo shows here too.
    private func loadInlineCard(_ index: Int) async {
        guard let thread = try? await state.notmuch.showThread(messageID: request.parentMessageID),
              let raw = thread.first(where: { $0.id == request.parentMessageID }) else {
            failed = true
            return
        }
        let m = await ReaderHTML.resolvingInlineImages([raw], notmuch: state.notmuch).first ?? raw
        let extracted = await Task.detached(priority: .userInitiated) { () -> String? in
            let built = ReaderHTML.built(m, reader: true, stripQuotes: true, loadRemote: false)
            return HTMLSanitizer.forwardCardContent(inBuiltHTML: built, at: index)
        }.value
        if let extracted {
            inlineImages = m.inlineImageResources
            html = extracted
        } else {
            failed = true
        }
    }
}
