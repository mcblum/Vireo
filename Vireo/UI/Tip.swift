import SwiftUI
import AppKit

/// The settings info affordance: a small ⓘ (or contextual icon) that reveals
/// its explanation in a popover on click — the description itself stays out
/// of the form. For privacy implications, data-flow clarifications, "what
/// exactly happens when I turn this on".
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
///
/// HISTORY: tips used to render their full text inline; twenty of them turned
/// the AI Assistant pane into a wall of summaries (owner ruling 2026-08-10:
/// collapse to the info icon everywhere). The signature is unchanged, so every
/// existing call site collapsed in one move.
struct Tip: View {
    let paragraphs: [String]
    var icon: String = "info.circle"
    var link: (title: String, url: URL)? = nil

    /// Several facts about ONE thing share a popover — pass them as separate
    /// paragraphs rather than stacking adjacent Tips.
    init(_ paragraphs: String..., icon: String = "info.circle", link: (title: String, url: URL)? = nil) {
        self.paragraphs = paragraphs
        self.icon = icon
        self.link = link
    }

    @State private var showing = false
    @State private var hovering = false
    @State private var pushedCursor = false
    @State private var hoveringLink = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(hovering ? Color.secondary : Color.secondary.opacity(0.65))
                .frame(width: 18, height: 18)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(hovering ? Color.secondary.opacity(0.15) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(paragraphs.first ?? "More info")
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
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
                        .onHover { inside in hoveringLink = inside }
                        .help(link.url.absoluteString)
                }
            }
            .padding(12)
            .frame(width: 320, alignment: .leading)
        }
    }
}
