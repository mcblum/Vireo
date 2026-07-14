import SwiftUI
import AppKit

/// A small informational callout: an icon, a short explanation of one specific
/// thing, and an optional trailing link. For the moments where a plain caption
/// isn't enough — privacy implications, data-flow clarifications, "what exactly
/// happens when I turn this on" — the tip gives the fact a visual anchor
/// without escalating to an alert.
///
///     Tip("Sender, subject, and the first part of the body are sent to the
///          server above — and nowhere else.",
///         icon: "network",
///         link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!))
struct Tip: View {
    let text: String
    var icon: String = "info.circle"
    var link: (title: String, url: URL)? = nil

    init(_ text: String, icon: String = "info.circle", link: (title: String, url: URL)? = nil) {
        self.text = text
        self.icon = icon
        self.link = link
    }

    @State private var hoveringLink = false
    @State private var pushedCursor = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                // LocalizedStringKey so **bold** and friends render — several
                // settings explainers use inline markdown.
                Text(.init(text))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let link {
                    Text(link.title)
                        .font(.caption)
                        .underline(hoveringLink)
                        .foregroundStyle(Theme.accent)
                        .contentShape(Rectangle())
                        .onTapGesture { NSWorkspace.shared.open(link.url) }
                        // House rules: every clickable gets a hand cursor.
                        .onHover { inside in
                            hoveringLink = inside
                            if inside, !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
                            else if !inside, pushedCursor { NSCursor.pop(); pushedCursor = false }
                        }
                        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
                        .help(link.url.absoluteString)
                }
            }
        }
        .padding(.vertical, 7).padding(.horizontal, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(Color.secondary.opacity(0.08))
        )
    }
}
