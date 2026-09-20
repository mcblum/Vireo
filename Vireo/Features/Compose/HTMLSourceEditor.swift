import SwiftUI
import AppKit

/// HTML MODE's editor: the markup on the left, what it actually looks like on
/// the right (owner request, 2026-09-18 — "a side by side view so you had the
/// code in one column and the rendered result in the other").
///
/// The preview is the READER'S ORIGINAL-MODE path, deliberately: raw markup
/// straight into `MailWebView` with no reader CSS and no sanitize pass, because
/// the whole point is to see the design the way a recipient will. That is the
/// same treatment Vireo already gives a received message in Original mode
/// (`ReaderHTML.build(reader: false)`), and it carries the same protections —
/// JavaScript is off in the web view's configuration, and remote loads are
/// blocked by a content rule list until the user asks for them.
///
/// There is no way-back control in this header. In the composer the toolbar's
/// Text/HTML segments own the mode switch (two controls for one job is one too
/// many), and in the Templates pane there is nothing to go back TO — an HTML
/// template is markup all the way down.
///
/// Remote images stay blocked by default even though this is the user's own
/// markup: a designed template's images usually live on someone else's CDN, so
/// previewing one is a request to that host. The Load Images button is the
/// opt-in, matching the reader's (SECURITY.md egress row 10a).
struct HTMLSourceEditor: View {
    @ObservedObject var draft: ComposeDraft

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var preview = HTMLPreviewDebouncer()
    @State private var loadRemote = false

    private var source: Binding<String> {
        Binding(get: { draft.htmlBody ?? "" }, set: { draft.htmlBody = $0 })
    }

    /// Cheap enough to run per render, and only drives whether the opt-in shows.
    private var referencesRemoteImages: Bool {
        guard let html = draft.htmlBody else { return false }
        return html.range(of: "src=[\"']?https?:", options: [.regularExpression, .caseInsensitive]) != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                HTMLSourceTextView(text: source)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                MailWebView(html: preview.html,
                            prefersDark: false,   // designed mail assumes a white page, like Original mode
                            allowRemote: loadRemote)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
            }
        }
        .task(id: draft.htmlBody ?? "") { preview.update(draft.htmlBody ?? "") }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.body).foregroundStyle(.secondary)
            Text("HTML")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if referencesRemoteImages, !loadRemote {
                ChipActionButton(title: "Load Images", systemImage: "photo") { loadRemote = true }
                    .help("Fetch this template's images from the servers it points at — the preview is otherwise offline")
            }
        }
        .padding(.horizontal, Theme.gutter)
        .frame(height: Theme.toolbarHeight)
    }
}

/// Re-rendering a WKWebView on every keystroke is visible work for no benefit —
/// the preview lands a beat after you stop typing instead. The draft itself is
/// written through immediately (autosave and Send read `htmlBody`, never this).
@MainActor
final class HTMLPreviewDebouncer: ObservableObject {
    @Published private(set) var html = ""
    private var pending: DispatchWorkItem?

    /// First value paints immediately — waiting 400ms to show an opened
    /// template reads as a broken pane.
    func update(_ source: String, delay: TimeInterval = 0.4) {
        pending?.cancel()
        guard !html.isEmpty else { html = source; return }
        let work = DispatchWorkItem { [weak self] in self?.html = source }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    deinit { pending?.cancel() }
}

/// Editable monospaced source. TextKit lays out lazily, which a plain SwiftUI
/// `TextEditor` does not — a designed template runs to hundreds of lines and
/// several thousand characters (same reasoning as RawSourceView's viewer).
private struct HTMLSourceTextView: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false            // pasting styled text must not smuggle attributes in
        textView.allowsUndo = true
        // Source is not prose: the substitutions that help an email actively
        // corrupt markup (a smart quote in an attribute breaks the tag).
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = text

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        // Only when the change came from OUTSIDE (a template insert), never on
        // our own echo — reassigning `string` while typing drops the selection
        // to the start of the document on every keystroke.
        if textView.string != text, !context.coordinator.isEditing {
            textView.string = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        private let parent: HTMLSourceTextView
        weak var textView: NSTextView?
        var isEditing = false

        init(_ parent: HTMLSourceTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            isEditing = true
            parent.text = tv.string
            isEditing = false
        }
    }
}
