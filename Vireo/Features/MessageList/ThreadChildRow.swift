import SwiftUI

/// One message inside an expanded thread, rendered like a top-level row (sender,
/// date, unread dot, preview) but indented behind a thread arrow — so it reads as a
/// full email, not a sparse one-liner. Tapping jumps the reader's conversation to
/// that message. The subject shows ONLY when it differs materially from the
/// thread's (2026-10-02 — the parent row already states it; `ThreadSubject`).
/// Selection is drawn by the row view (`ListSelectionLevel`), not here.
struct ThreadChildRow: View {
    let message: ParsedMessage
    var focused: Bool = false
    /// The message's subject says something the thread's doesn't.
    var showsSubject: Bool = false
    /// This sub-message's own assistant verdict/summary (keyed by its id in the
    /// shared badge map — top-level rows key by thread top).
    var badge: AssistantBadge? = nil
    let onOpen: () -> Void

    @State private var hovering = false
    /// Text Size setting — same scaling as the parent ThreadRow.
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    private var textSize: TextSize { TextSize.from(textSizeRaw) }
    /// Bottom reading-pane layout — single-line child rows, mirroring ThreadRow.
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    private var compact: Bool { ReadingPaneLayout.from(readingPaneRaw) == .bottom }
    @AppStorage(CompactListColumns.senderKey) private var compactSenderStored = 0.0
    @AppStorage(CompactListColumns.dateKey) private var compactDateStored = 0.0
    /// Mirrors the parent row's sender emphasis in dark mode (see senderColor)
    /// AND its read/unread step-back (`ListRowUnreadStyle`, 0.0.76).
    @Environment(\.colorScheme) private var colorScheme
    /// Read/unread policy for THIS message (not the thread): an expanded
    /// thread bolds only its unread messages. `message` already carries the
    /// optimistic read overlay (`ThreadListModel.syncPreviewReadState`).
    private var unreadStyle: ListRowUnreadStyle { .policy(isUnread: message.isUnread) }
    private var senderColor: Color {
        let base: Color = colorScheme == .dark ? .white : .primary
        return base.opacity(unreadStyle.textOpacity)
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                // Indent + thread arrow marks this as a sub-message; the dot mirrors a
                // top-level row's unread indicator.
                Image(systemName: "arrow.turn.down.right")
                    .font(.callout)
                    .foregroundStyle(focused ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                    .frame(width: 14)
                    .padding(.leading, 14)
                Circle()
                    .fill(unreadStyle.showsDot ? Theme.accent : .clear)
                    .frame(width: Theme.listRowDotWidth, height: Theme.listRowDotWidth)

                if compact {
                    // Bottom layout: one columns-style line, mirroring the
                    // parent row (the NSTableView height is uniform, so child
                    // rows must fit the same 30pt).
                    HStack(spacing: 6) {
                        Text(message.from.display)
                            .font(Theme.listSender(textSize, unread: message.isUnread))
                            .foregroundStyle(senderColor)
                            .lineLimit(1)
                            // −45: the arrow+dot indent, so child subjects align
                            // under the parent column (floor keeps it usable at
                            // the narrowest dragged width).
                            .frame(width: max(60, CompactListColumns.sender(compactSenderStored,
                                                                            textSize: textSize) - 45),
                                   alignment: .leading)
                        if message.isFlagged {
                            Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.flag)
                        }
                        (
                            Text(showsSubject ? message.subject : "")
                                .font(Theme.listDetail(textSize))
                                .fontWeight(unreadStyle.subjectWeight)
                            + Text(compactPreviewTail)
                                .font(Theme.listSummary(textSize))
                        )
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        Spacer(minLength: 6)
                        if !message.attachments.isEmpty {
                            Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(message.date, format: .dateTime.month().day().hour().minute())
                            .font(Theme.listCaption(textSize)).foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: CompactListColumns.date(compactDateStored, textSize: textSize),
                                   alignment: .trailing)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        // Sender · (star, paperclip) · date. The markers moved up
                        // from the subject line, which now usually doesn't render.
                        HStack(spacing: 6) {
                            Text(message.from.display)
                                .font(Theme.listSender(textSize, unread: message.isUnread))
                                .foregroundStyle(senderColor)
                                .lineLimit(1)
                            if message.isFlagged {
                                Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.flag)
                            }
                            if !message.attachments.isEmpty {
                                Image(systemName: "paperclip").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            Text(message.date, format: .dateTime.month().day().hour().minute())
                                .font(Theme.listCaption(textSize)).foregroundStyle(.secondary)
                        }
                        if showsSubject {
                            Text(message.subject)
                                .font(Theme.listDetail(textSize))
                                .fontWeight(unreadStyle.subjectWeight)
                                .foregroundStyle(.secondary).lineLimit(1)
                        }
                        // The sub-message's own preview line — reserves two lines
                        // like the parent row so expanded threads keep the same even
                        // rhythm regardless of how long each message's summary is.
                        Text(badge?.summary ?? "")
                            .font(Theme.listSummary(textSize))
                            .foregroundStyle(.secondary)
                            .lineLimit(2, reservesSpace: true)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            // Trailing inset MATCHES the parent row's, so an expanded thread's
            // dates and summaries line up on the right edge instead of the child
            // rows running further out. Vertical matches too (compact: same 2pt
            // token as the parent — the 30pt row can't afford card padding).
            .padding(.vertical, compact ? 2 : Theme.listRowVerticalPadding)
            .padding(.trailing, Theme.listRowTrailingInset)
            // Fill the CELL height (rows are taller when summaries are on) so the
            // hover background and hit target span the full row, per the list-row
            // standard — content-hugging chrome read as a floating chip.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // Hover only — the focused (active) and same-conversation states are
            // the row view's (BrandSelectionRowView / ListSelectionLevel), so the
            // two selection levels share one drawing path with the parent row.
            .background(
                RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(hovering ? Color.secondary.opacity(0.10) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    /// Bottom-layout tail after the (optional) subject: the preview, joined by
    /// an em dash only when a subject precedes it.
    private var compactPreviewTail: String {
        let preview = badge?.summary ?? ""
        guard !preview.isEmpty else { return "" }
        return showsSubject ? "  \u{2014}  " + preview : preview
    }
}

/// The compact expanded-thread window's closing row: "Show all N messages"
/// (2026-10-02, `ExpandedThreadWindow`). A `HoverRow` — full-row hit target,
/// hover fill, pointing hand — with link-tinted text, indented to the child
/// rows' content column. The click itself is routed by the table
/// (`PMTableView.selectFromClick` → `onShowAll`), like a child row's; `onTap`
/// is the same action so the component's cursor contract engages.
struct ThreadShowAllRow: View {
    let total: Int
    let onTap: () -> Void

    var body: some View {
        HoverRow(onTap: onTap) {
            Text(ExpandedThreadWindow.showAllLabel(total: total))
                .font(.callout)
                .foregroundStyle(Theme.accent)
                // Fill the fixed-height cell so the hover fill spans the row,
                // not a chip floating in it (the list-row standard).
                .frame(maxHeight: .infinity)
                // Arrow column (14 + 14) + dot + the child rows' 10pt spacing,
                // less HoverRow's own 10pt inset — lands under the senders.
                .padding(.leading, 14 + 14 + Theme.listRowDotWidth + 10 + 10 - 10)
        }
        .padding(.trailing, Theme.listRowTrailingInset)
        .help("List every message in this conversation")
    }
}

/// A redacted placeholder shaped like a ThreadRow, shown while results load.
struct SkeletonRow: View {
    @State private var pulse = false
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color.secondary.opacity(0.12)).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.14)).frame(width: 150, height: 11)
                RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.10)).frame(maxWidth: 240, minHeight: 10, maxHeight: 10)
            }
            Spacer()
        }
        .padding(.vertical, 9).padding(.horizontal, 6)
        .opacity(pulse ? 0.55 : 1)
        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
        .onAppear { pulse = true }
    }
}
