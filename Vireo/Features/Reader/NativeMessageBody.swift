import SwiftUI

/// WebKit-free body renderer used only by the no-Xcode dev harness
/// (`-D DEV_NO_WEBKIT`). WKWebView can't spawn its web-content process in an
/// ad-hoc-signed hand-built bundle, so this shows readable text instead. The
/// real Reader (MailWebView) is used in the proper Xcode build.
struct NativeMessageBody: View {
    let message: ParsedMessage

    var body: some View {
        ScrollView {
            Text(message.isHTML ? HTMLText.plain(from: message.body) : message.body)
                .font(Theme.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.gutter)
        }
    }
}

/// Crude HTML → readable text (dev harness only). Not the real sanitizer —
/// just enough to read a message without WebKit.
enum HTMLText {
    static func plain(from html: String) -> String {
        var s = html
        let rx: (String, String) -> Void = { pattern, repl in
            s = s.replacingOccurrences(of: pattern, with: repl, options: .regularExpression)
        }
        rx("(?s)<(script|style)[^>]*>.*?</\\1>", "")          // drop script/style
        rx("(?i)<(br|/p|/div|/tr|/li|/h[1-6])[^>]*>", "\n")    // block tags → newlines
        rx("<[^>]+>", "")                                       // strip remaining tags
        for (k, v) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">",
                       "&quot;": "\"", "&#39;": "'", "&apos;": "'"] {
            s = s.replacingOccurrences(of: k, with: v)
        }
        rx("[ \\t]+", " ")
        rx("\\n{3,}", "\n\n")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
