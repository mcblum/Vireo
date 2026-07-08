import AppKit
import WebKit

/// File ▸ Print… (⌘P) — prints the message the reader is currently displaying.
///
/// The reader's web views are pooled and owned by SwiftUI, so the menu can't
/// reach them directly: `MailWebView` registers the view rendering the ACTIVE
/// message (the single full-page view, or the active block of a conversation)
/// via its `printTarget` flag, and the File-menu command prints whatever is
/// registered. Weak, so a released pooled view can't be kept alive (or printed
/// stale). In DEV_NO_WEBKIT builds no web view ever renders, so no target
/// registers and ⌘P is a no-op — same guard as the other WebKit-only paths.
@MainActor
enum MessagePrinter {
    /// The web view ⌘P prints, registered/cleared by `MailWebView`.
    static weak var target: WKWebView?

    static func printCurrentMessage() {
        guard let webView = target, let window = webView.window else { return }
        // Fit the message to the page width; no headers/footers (the message
        // carries its own subject/metadata — a URL-style header reads as cruft).
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = false
        info.topMargin = 36; info.bottomMargin = 36
        info.leftMargin = 28; info.rightMargin = 28

        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        // WKWebView's print view starts out zero-sized — without a real frame
        // the print preview renders blank.
        operation.view?.frame = NSRect(origin: .zero, size: info.paperSize)
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
}
