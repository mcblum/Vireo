import SwiftUI
import AppKit

/// A REAL AppKit horizontal scroller for the reader pane. SwiftUI's ScrollView
/// on this macOS is rendered natively — there is NO NSScrollView underneath to
/// configure (verified live), its indicators only appear DURING a scroll, and
/// the WKWebView swallows horizontal trackpad pans. Net effect: a squeezed
/// reader (small window, or the assistant panel open) looked clipped with no
/// scroll affordance at all. This hosts the reader in an NSScrollView with a
/// LEGACY (always-rendered, draggable) horizontal scroller that auto-hides
/// while the content fits. The document tracks the viewport width until it
/// would drop below `minContentWidth`, then holds the floor and the bar appears.
/// NSHostingView does not inherit the SwiftUI environment — the call site
/// re-injects every environment object the reader tree reads.
struct HorizontalReaderScroller<Content: View>: NSViewRepresentable {
    let minContentWidth: CGFloat
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> MinWidthScrollView {
        let scroll = MinWidthScrollView()
        scroll.minContentWidth = minContentWidth
        // NO system scroller: macOS 26 renders the overlay scroller along the
        // TOP edge of this pane (field report) and refuses .legacy anyway —
        // ReaderScrollerBar is the one visible affordance. Wheel/trackpad pans
        // still scroll the clip view; the bar mirrors and scrubs.
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        let host = NSHostingView(rootView: content())
        host.sizingOptions = []   // we own the frame — no self-sizing constraints
        scroll.documentView = host
        return scroll
    }

    func updateNSView(_ scroll: MinWidthScrollView, context: Context) {
        scroll.minContentWidth = minContentWidth
        (scroll.documentView as? NSHostingView<Content>)?.rootView = content()
        scroll.needsLayout = true
    }

    final class MinWidthScrollView: NSScrollView {
        var minContentWidth: CGFloat = 380
        private let bar = ReaderScrollerBar()
        private var clipObserver: NSObjectProtocol?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            configure()
        }
        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configure()
        }
        deinit { if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) } }

        /// The bar is OURS, not AppKit's: macOS 26 refuses `.legacy` scroller
        /// style outright (a direct `setScrollerStyle:` reads back overlay), and
        /// overlay scrollers are invisible until a scroll the WKWebView swallows.
        private func configure() {
            addSubview(bar)
            bar.onScrub = { [weak self] fraction in
                guard let self, let doc = self.documentView else { return }
                let maxOffset = max(doc.frame.width - self.contentView.bounds.width, 0)
                self.contentView.scroll(to: NSPoint(x: maxOffset * fraction, y: self.contentView.bounds.origin.y))
                self.reflectScrolledClipView(self.contentView)
            }
            contentView.postsBoundsChangedNotifications = true
            clipObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: contentView, queue: .main
            ) { [weak self] _ in self?.syncBar() }
        }

        override func layout() {
            super.layout()
            guard let doc = documentView else { return }
            let squeezed = bounds.width < minContentWidth - 0.5
            let barSpace: CGFloat = squeezed ? ReaderScrollerBar.height : 0
            // The reader content sits ABOVE the bar's strip, never underneath it.
            let w = max(contentSize.width, minContentWidth)
            let h = contentSize.height - barSpace
            if abs(doc.frame.width - w) > 0.5 || abs(doc.frame.height - h) > 0.5 {
                doc.frame = NSRect(x: 0, y: 0, width: w, height: h)
            }
            // Never leave the pane mid-scroll when the squeeze ends (or shrinks):
            // clamp the offset into the new valid range, so growing the pane back
            // always lands the content flush at its left edge.
            let maxOffset = max(doc.frame.width - contentView.bounds.width, 0)
            if contentView.bounds.origin.x > maxOffset {
                contentView.scroll(to: NSPoint(x: maxOffset, y: contentView.bounds.origin.y))
                reflectScrolledClipView(contentView)
            }
            bar.isHidden = !squeezed
            if squeezed {
                // NSScrollView is FLIPPED (y=0 is the TOP) — placing the bar at
                // y:0 drew it across the toolbar at the top of the pane (field
                // screenshot). The bar's strip is the BOTTOM edge.
                bar.frame = NSRect(x: 0, y: bounds.height - ReaderScrollerBar.height,
                                   width: bounds.width, height: ReaderScrollerBar.height)
            }
            syncBar()
        }

        private func syncBar() {
            guard !bar.isHidden, let doc = documentView else { return }
            bar.update(viewport: contentView.bounds.width,
                       content: doc.frame.width,
                       offset: contentView.bounds.origin.x)
        }
    }
}

/// The reader pane's always-visible horizontal scrub bar — shown only while the
/// pane is squeezed below the reader's minimum width. A slim track along the
/// bottom with a draggable thumb; click anywhere on the track to jump. Drawn
/// with dynamic system colors, so it adapts to light/dark like every divider.
final class ReaderScrollerBar: NSView {
    static let height: CGFloat = 14
    var onScrub: ((CGFloat) -> Void)?
    private var fraction: CGFloat = 0
    private var thumbRatio: CGFloat = 1

    func update(viewport: CGFloat, content: CGFloat, offset: CGFloat) {
        thumbRatio = min(max(viewport / max(content, 1), 0.08), 1)
        let maxOffset = max(content - viewport, 1)
        fraction = min(max(offset / maxOffset, 0), 1)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = bounds.insetBy(dx: 6, dy: 4)
        guard track.width > 10 else { return }
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: thumbRect(in: track),
                     xRadius: track.height / 2, yRadius: track.height / 2).fill()
    }

    private func thumbRect(in track: NSRect) -> NSRect {
        let width = max(track.width * thumbRatio, 28)
        let x = track.minX + (track.width - width) * fraction
        return NSRect(x: x, y: track.minY, width: width, height: track.height)
    }

    override func mouseDown(with event: NSEvent) { scrub(to: event) }
    override func mouseDragged(with event: NSEvent) { scrub(to: event) }
    private func scrub(to event: NSEvent) {
        let track = bounds.insetBy(dx: 6, dy: 4)
        let width = max(track.width * thumbRatio, 28)
        let usable = max(track.width - width, 1)
        let x = convert(event.locationInWindow, from: nil).x - track.minX - width / 2
        onScrub?(min(max(x / usable, 0), 1))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }
}
