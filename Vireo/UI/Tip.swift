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
///
/// In a grouped Form, put the tip in the SAME row as the control it explains —
/// `VStack(alignment: .leading, spacing: 6) { control; Tip(...) }` — never as a
/// sibling row: macOS grouped forms ignore `.listRowSeparator(.hidden)`, so a
/// sibling-row tip always draws a hairline between itself and its control.
struct Tip: View {
    let paragraphs: [String]
    var icon: String = "info.circle"
    var link: (title: String, url: URL)? = nil

    /// Several facts about ONE thing share a box — pass them as separate
    /// paragraphs rather than stacking adjacent Tips (a run of boxes reads
    /// as noise; one box with air between paragraphs reads as one thought).
    init(_ paragraphs: String..., icon: String = "info.circle", link: (title: String, url: URL)? = nil) {
        self.paragraphs = paragraphs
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
                ForEach(paragraphs.indices, id: \.self) { i in
                    Text(.init(paragraphs[i]))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
