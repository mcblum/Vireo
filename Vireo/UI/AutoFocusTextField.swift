import SwiftUI
import AppKit

/// A plain single-line text field that RELIABLY takes keyboard focus the moment
/// it appears.
///
/// SwiftUI's `.focused($state)` set in `onAppear` races AppKit first-responder
/// moves (e.g. the compose editor's NSTextView holding focus when ⌘K opens the
/// link entry) and can silently lose — leaving ⌘V pasting into whatever held
/// focus before. AppKit's own responder move in `viewDidMoveToWindow` is
/// deterministic, so overlays that exist to be typed into use this instead.
struct AutoFocusTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var onSubmit: () -> Void = {}
    var onCancel: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusOnAppearField {
        let field = FocusOnAppearField()
        field.placeholderString = placeholder
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: FocusOnAppearField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    /// Grabs first responder when inserted into a window — the one moment this
    /// is guaranteed to stick (SwiftUI focus APIs fire before it and lose).
    final class FocusOnAppearField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AutoFocusTextField
        init(_ parent: AutoFocusTextField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):   parent.onSubmit(); return true
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel(); return true
            default: return false
            }
        }
    }
}
