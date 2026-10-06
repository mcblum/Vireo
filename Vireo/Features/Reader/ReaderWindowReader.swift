import SwiftUI
import AppKit

/// Reports the hosting NSWindow via a zero-size background view — used to scope
/// the reader's Delete-key monitor to ITS window (the main window and each
/// standalone reader window install their own monitor; only the one whose
/// window received the event handles it).
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
    }
}
