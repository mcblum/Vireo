import SwiftUI
import AppKit

/// Identifies which message a "View Raw Source" window shows — passed through
/// `openWindow(id:value:)` (see VireoApp's `raw-source` WindowGroup) so the window
/// opens straight to the message and titles itself from the subject the caller
/// already has, with no extra notmuch round trip.
struct RawSourceRequest: Codable, Hashable {
    let messageID: String
    let subject: String
}

/// "View Raw Source" — a message's maildir file verbatim: headers, body, and MIME
/// structure exactly as stored. Not a first-class reader mode, just an auxiliary
/// window opened from the message-list and reader context menus (parity with
/// "Open in New Window" / "Save As…").
struct RawSourceView: View {
    let messageID: String
    let subject: String
    @EnvironmentObject var state: AppState

    private enum LoadState { case loading, failed, loaded(RawMessageSource.Content) }
    @State private var loadState: LoadState = .loading
    @State private var copiedNote: String?

    var body: some View {
        VStack(spacing: 0) {
            content
            Divider()
            footer
        }
        .navigationTitle(subject.isEmpty ? "Raw Source" : subject)
        .task(id: messageID) { await load() }
    }

    @ViewBuilder private var content: some View {
        switch loadState {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            ContentUnavailableView {
                Label("Couldn't load raw source", systemImage: "doc.text.magnifyingglass")
            } description: {
                Text("Its maildir file wasn't found. It may not have synced yet.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let source):
            RawSourceTextView(text: source.text)
        }
    }

    @ViewBuilder private var footer: some View {
        if case .loaded(let source) = loadState {
            HStack(spacing: 10) {
                Text(footerCaption(for: source))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if let copiedNote {
                    Text(copiedNote).font(.caption2).foregroundStyle(.secondary)
                }
                HoverIconButton(size: CGSize(width: 28, height: 24), action: { copyAll(source.text) }) {
                    Image(systemName: "doc.on.doc").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .help("Copy All")
            }
            .padding(.horizontal, Theme.gutter).padding(.vertical, 10)
        }
    }

    private func footerCaption(for source: RawMessageSource.Content) -> String {
        let total = ByteCountFormatter.string(fromByteCount: Int64(source.byteCount), countStyle: .file)
        guard source.isTruncated else { return total }
        let shown = ByteCountFormatter.string(fromByteCount: Int64(RawMessageSource.defaultCap), countStyle: .file)
        return "Showing first \(shown) of \(total) — truncated"
    }

    private func load() async {
        loadState = .loading
        guard let source = await state.rawSource(forMessageID: messageID) else {
            loadState = .failed
            return
        }
        loadState = .loaded(source)
    }

    private func copyAll(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedNote = "Copied"
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copiedNote = nil
        }
    }
}

/// NSTextView-backed monospaced, read-only, selectable display of the raw source.
/// A plain SwiftUI `Text` re-measures its whole document on layout — fine for a
/// short message, but a raw file can run to several MB (see
/// `RawMessageSource.defaultCap`); TextKit lays out lazily so this stays responsive
/// regardless of size.
private struct RawSourceTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView, context.coordinator.text != text else { return }
        context.coordinator.text = text
        textView.string = text
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { weak var textView: NSTextView?; var text = "" }
}
