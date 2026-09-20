import SwiftUI
import AppKit

/// Reports the NSWindow a SwiftUI subtree is living in.
///
/// Exists for the composer's menu routing. Message ▸ Insert Template and
/// friends broadcast an intent to EVERY live ComposeView and let the one in the
/// key window consume it, which the composer used to decide by asking its rich
/// text view for its window. That answer is nil whenever the rich editor isn't
/// mounted — which is exactly the case in HTML mode (0.0.81), so a menu command
/// aimed at a designed draft silently went nowhere. Reading the window from the
/// view tree itself works in both modes.
///
/// Mounted in a `.background` at zero size; it draws nothing.
struct HostWindowReader: NSViewRepresentable {
    var onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        // The window isn't attached during makeNSView — read it once AppKit has
        // put the view in a hierarchy.
        DispatchQueue.main.async { onChange(v.window) }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onChange(nsView.window) }
    }
}
