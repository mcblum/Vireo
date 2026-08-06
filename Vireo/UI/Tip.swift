import SwiftUI
import AppKit

/// A small informational callout: an icon, a short explanation of one specific
/// thing, and an optional trailing link — for privacy implications, data-flow
/// clarifications, "what exactly happens when I turn this on."
///
/// By DEFAULT the tip is COLLAPSED to a single ⓘ button that reveals the full
/// explanation in a popover on click — so a dense settings pane reads as its
/// controls, not a wall of captions. Pass `alwaysExpanded: true` for contexts
/// (onboarding, a first-run privacy disclosure) where the text must stay visible.
///
///     Tip("Sender, subject, and the first part of the body are sent to the
///          server above — and nowhere else.",
///         icon: "network",
///         link: ("Privacy policy", URL(string: "https://dearvireo.com/privacy.html")!))
///
/// When `alwaysExpanded`, keep the tip in the SAME row as its control —
/// `VStack(alignment: .leading, spacing: 6) { control; Tip(...) }` — never a
/// sibling row (macOS grouped forms ignore `.listRowSeparator(.hidden)`, so a
/// sibling-row tip draws a hairline between itself and its control).
struct Tip: View {
    let paragraphs: [String]
    var icon: String = "info.circle"
    var link: (title: String, url: URL)? = nil
    /// Force the old always-visible box (first-run privacy disclosures). Default
    /// collapses to an ⓘ so settings panes stay scannable.
    var alwaysExpanded = false

    init(_ paragraphs: String..., icon: String = "info.circle",
         link: (title: String, url: URL)? = nil, alwaysExpanded: Bool = false) {
        self.paragraphs = paragraphs
        self.icon = icon
        self.link = link
        self.alwaysExpanded = alwaysExpanded
    }

    @State private var showing = false
    @State private var hoveringInfo = false
    @State private var pushedInfoCursor = false
    @State private var hoveringLink = false
    @State private var pushedLinkCursor = false

    var body: some View {
        if alwaysExpanded {
            boxed
        } else {
            info
        }
    }

    /// The collapsed affordance: a subtle ⓘ that pops the explanation on click.
    private var info: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(hoveringInfo ? Theme.accent : Color.secondary)
                .padding(2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("More info")
        // House rule: every clickable gets a hand cursor.
        .onHover { inside in
            hoveringInfo = inside
            if inside, !pushedInfoCursor { NSCursor.pointingHand.push(); pushedInfoCursor = true }
            else if !inside, pushedInfoCursor { NSCursor.pop(); pushedInfoCursor = false }
        }
        .onDisappear { if pushedInfoCursor { NSCursor.pop(); pushedInfoCursor = false } }
        .popover(isPresented: $showing) {
            content
                .padding(12)
                .frame(width: 300)
        }
    }

    /// The inline, always-visible box — onboarding / forced-expanded.
    private var boxed: some View {
        content
            .padding(.vertical, 7).padding(.horizontal, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Color.secondary.opacity(0.08))
            )
    }

    /// Icon + paragraph(s) + optional link — shared by the popover and the box.
    private var content: some View {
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
                        .onHover { inside in
                            hoveringLink = inside
                            if inside, !pushedLinkCursor { NSCursor.pointingHand.push(); pushedLinkCursor = true }
                            else if !inside, pushedLinkCursor { NSCursor.pop(); pushedLinkCursor = false }
                        }
                        .onDisappear { if pushedLinkCursor { NSCursor.pop(); pushedLinkCursor = false } }
                        .help(link.url.absoluteString)
                }
            }
        }
    }
}

/// A control's label with the ⓘ sitting right AFTER the text (never floating in a
/// box below it). The ⓘ is its own tap target — put this next to the control, not
/// inside it, so the control (toggle, field) doesn't swallow the click:
///
///     HStack { TipLabel("Message text per scan", "how much…"); Spacer(); field }
///     VStack(alignment: .leading) { TipLabel("Judging guidance", "…"); editor }
struct TipLabel: View {
    let text: String
    let tip: Tip
    init(_ text: String, _ explanation: String, icon: String = "info.circle",
         link: (title: String, url: URL)? = nil) {
        self.text = text
        self.tip = Tip(explanation, icon: icon, link: link)
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(text)
            tip
        }
    }
}
