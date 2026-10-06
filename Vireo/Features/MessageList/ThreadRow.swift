import SwiftUI

struct ThreadRow: View, Equatable {
    let thread: ThreadSummary
    var isExpanded: Bool = false
    var badge: AssistantBadge? = nil       // assistant verdict, when enabled
    var hasReminder: Bool = false          // pending "Remind Me" → bell in the row
    /// Optimistic flag overlay for the row's star (message-id keyed upstream,
    /// resolved to this row's topMessageID): the star shows the instant the
    /// user acts, before the tag write commits — a write queued behind heavy
    /// background churn delayed the star ~50s (field find 2026-08-04).
    var flagOverride: Bool? = nil
    /// Gesture-pop ledger (flag micro-bounce): the star/bell consume their id
    /// when INSERTED by the gesture's reload. Reference type, deliberately
    /// outside the Equatable gate — it never drives a rebuild on its own.
    var pops: PopLedger? = nil
    /// Label leaf names to show before the subject (0.0.74), already resolved
    /// by the parent from `FolderMembershipIndex` + `FolderMembershipOverlay`. A plain value, NOT an
    /// observed index: the Equatable gate below is what keeps selecting and
    /// arrowing through the list from rebuilding every cell, and an observed
    /// object would rebuild them all whenever ANY thread's labels changed.
    var labels: [String] = []
    // Selection emphasis is OBSERVED (not a stored bool) so selecting a row re-tints just
    // the text in place — the cell never rebuilds its SwiftUI tree or context menu, which
    // is what made selecting/arrowing through the list feel laggy.
    @ObservedObject var emphasis: RowEmphasis
    var onToggleExpand: () -> Void = {}

    @State private var hovering = false
    /// Text Size setting: row typography scales with it (row HEIGHT scales in
    /// step via Theme.listRowHeight, so Large never clips). An @AppStorage
    /// change invalidates the hosted row directly — it bypasses the Equatable
    /// gate below, which only filters parent-pushed updates.
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    private var textSize: TextSize { TextSize.from(textSizeRaw) }
    /// Bottom reading-pane layout renders the row as ONE columns-style line
    /// (sender column | subject — snippet | marks | date) at compact height —
    /// the two-line card row reads as bloat at full window width. Same
    /// @AppStorage bypass of the Equatable gate as Text Size; the row HEIGHT
    /// switches in step via ThreadTableView's rowHeight input.
    @AppStorage(ReadingPaneLayout.storageKey) private var readingPaneRaw = ReadingPaneLayout.right.rawValue
    private var compact: Bool { ReadingPaneLayout.from(readingPaneRaw) == .bottom }
    /// Compact column widths (dragged in the list's column header) — rows
    /// resolve through the same CompactListColumns functions so cells align
    /// under the header labels.
    @AppStorage(CompactListColumns.senderKey) private var compactSenderStored = 0.0
    @AppStorage(CompactListColumns.dateKey) private var compactDateStored = 0.0
    /// Dark mode gives the sender a brighter-than-label white for row separation
    /// (see `senderColor`); light mode leaves it at the standard label color.
    @Environment(\.colorScheme) private var colorScheme

    // Equatable short-circuits re-render on unchanged data. Emphasis is observed separately,
    // so it never participates in identity here.
    static func == (a: ThreadRow, b: ThreadRow) -> Bool {
        a.thread == b.thread && a.isExpanded == b.isExpanded && a.badge == b.badge
            && a.hasReminder == b.hasReminder && a.flagOverride == b.flagOverride
            && a.labels == b.labels
    }

    // Text no longer switches to white on selection (0.0.76): the selected-row
    // fill is a muted accent wash now (BrandSelectionRowView), not an accent-FILLED
    // surface, so STYLEGUIDE's "white only on an accent fill" rule no longer
    // applies here. `selected` still gates the row's own hover fill below.
    // `secondary` is a deliberate primary-tint (darker than system `.secondary`)
    // so the date line stays comfortably readable rather than washed out;
    // `previewColor` is MORE muted still — the design pass found the preview line
    // competing with the subject for attention (STYLEGUIDE ▸ Rows, 0.0.76).
    private var selected: Bool { emphasis.on }
    private var primary: Color { .primary }
    private var secondary: Color { .primary.opacity(0.72) }
    private var previewColor: Color { .secondary }
    /// Read/unread visual policy (dot, sender/subject weight, text opacity) —
    /// pure logic in `ListRowUnreadStyle`, unit-tested there. `thread` is
    /// already the optimistic-read overlay's copy (`ThreadTableView` passes
    /// `markedRead()` for ids in `state.optimisticallyRead`).
    private var unreadStyle: ListRowUnreadStyle { .policy(isUnread: thread.isUnread) }
    /// The sender headline. Brighter than `.primary` (the ~85% label white) in
    /// dark mode, so the person's name is the most contrasty thing on the row and
    /// messages separate by eye. Light mode keeps the standard label color — pure
    /// black would be heavier than the design wants. Read threads step back a
    /// notch via `unreadStyle.textOpacity` so unread mail visually leads the list.
    private var senderColor: Color {
        let base: Color = colorScheme == .dark ? .white : .primary
        return base.opacity(unreadStyle.textOpacity)
    }
    /// The subject: full-strength unread, stepped back read — same policy as
    /// the sender, so the two move together (STYLEGUIDE ▸ Rows, 0.0.76).
    private var subjectColor: Color { primary.opacity(unreadStyle.textOpacity) }

    var body: some View {
        HStack(spacing: Theme.listRowDotGap) {
            // Leading unread dot in its own gutter (fixed-width, so text stays
            // aligned whether or not the dot is present). Sits close to the cell
            // edge with the real breathing room on its trailing side (the gap to
            // the text), so it reads as a row marker, not crammed against the text.
            Circle()
                .fill(unreadStyle.showsDot ? Theme.accent : .clear)
                .frame(width: Theme.listRowDotWidth, height: Theme.listRowDotWidth)

            if compact { compactLine } else { cardLines }
        }
        // Fill the FIXED row height. Card mode pins content to the top (the
        // preview line reserves two lines, so every row lands identically);
        // the compact single line centers instead. The fill still matters so
        // the hover/selection box spans the whole cell rather than hugging
        // the content (field report).
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .leading : .top)
        // Compact top/bottom (Theme.listRowVerticalPadding — the space between
        // conversations), 12pt trailing; the leading side is wider to give the
        // unread dot a real gutter (edge padding here + the dot + the HStack
        // gap = listRowLeadingInset). The hover/selection fill is applied
        // outside this padding, so it still spans the whole cell. Compact rows
        // are 30pt tall — the card padding would crush the line, so they keep
        // a token 2pt and let the centered frame do the spacing.
        .padding(.vertical, compact ? 2 : Theme.listRowVerticalPadding)
        .padding(.leading, Theme.listRowEdgePadding)
        .padding(.trailing, Theme.listRowTrailingInset)
        .contentShape(Rectangle())
        // Background-only hover. The selected row's fill is drawn by the native
        // NSTableView selection beneath this, so suppress hover while selected.
        .background(
            RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(!selected && hovering ? Color.secondary.opacity(0.10) : .clear)
        )
        .onHover { hovering = $0 }
    }

    /// The classic two-line card (RIGHT reading-pane layout): sender/date line,
    /// subject + marks line, and the always-reserved two-line preview.
    @ViewBuilder private var cardLines: some View {
        // spacing 3 (not 4): the sender is a point larger now, so tightening
        // the intra-row lines keeps the two-line summary inside the row while
        // the vertical padding stays compact.
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(thread.authors)
                    .font(Theme.listSender(textSize, unread: thread.isUnread))
                    .foregroundStyle(senderColor)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(thread.dateRelativeDisplay)
                    .font(Theme.listCaption(textSize)).foregroundStyle(secondary)
            }
            HStack(spacing: 6) {
                flagBellGlyphs
                folderPills
                Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                    .font(Theme.listBody(textSize))
                    .fontWeight(unreadStyle.subjectWeight)
                    .foregroundStyle(subjectColor)
                    .lineLimit(1)
                statusGlyphs
                threadCountCapsule
                if badge?.hasMark == true || thread.isSuspectedSpam {
                    Spacer(minLength: 6)
                }
                verdictMarks
            }
            // The preview line (AI summary or body snippet). ALWAYS rendered
            // and ALWAYS reserving two lines, even when it's one line or
            // empty: the row height is fixed for the two-line case, so a
            // one-line preview otherwise left a ragged gap under it that made
            // adjacent rows' spacing look uneven. Reserving the space pins
            // every row to the same shape (empty string still reserves it).
            // The Flock glyph leads the line when present — inlined into the text
            // run (one `Text`) so wrapping + `reservesSpace` pin the row height
            // exactly as before.
            (flockGlyphText + Text(badge?.summary ?? ""))
                .font(Theme.listSummary(textSize))
                .foregroundStyle(previewColor)
                .lineLimit(2, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The single columns-style line (BOTTOM reading-pane layout): a fixed
    /// sender column so subjects align down the full-width list, then
    /// subject — snippet in one truncating run, marks, and the date.
    @ViewBuilder private var compactLine: some View {
        HStack(spacing: 6) {
            Text(thread.authors)
                .font(Theme.listSender(textSize, unread: thread.isUnread))
                .foregroundStyle(senderColor)
                .lineLimit(1)
                .frame(width: CompactListColumns.sender(compactSenderStored, textSize: textSize),
                       alignment: .leading)
            flagBellGlyphs
            (
                Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                    .font(Theme.listBody(textSize))
                    .fontWeight(unreadStyle.subjectWeight)
                + Text((badge?.summary ?? "").isEmpty ? "" : "  \u{2014}  ")
                    .font(Theme.listSummary(textSize)).foregroundStyle(previewColor)
                + flockGlyphText
                + Text(badge?.summary ?? "")
                    .font(Theme.listSummary(textSize)).foregroundStyle(previewColor)
            )
            .foregroundStyle(subjectColor)
            .lineLimit(1)
            .truncationMode(.tail)
            folderPills
            Spacer(minLength: 6)
            statusGlyphs
            threadCountCapsule
            verdictMarks
            Text(thread.dateRelativeDisplay)
                .font(Theme.listCaption(textSize)).foregroundStyle(secondary)
                .lineLimit(1)
                .frame(width: CompactListColumns.date(compactDateStored, textSize: textSize),
                       alignment: .trailing)
        }
    }

    /// The flag star + reminder bell (lead the subject in both layouts).
    @ViewBuilder private var flagBellGlyphs: some View {
        if flagOverride ?? thread.isFlagged {
            Image(systemName: "star.fill").font(.caption2).foregroundStyle(Theme.flag)
                .iconPop(consume: { [id = thread.id, pops] in pops?.consumeFlag(id) ?? false })
        }
        if hasReminder {
            Image(systemName: "bell.fill").font(.caption2)
                .foregroundStyle(Theme.accent)
                .help("Reminder set")
                .iconPop(consume: { [id = thread.topMessageID, pops] in pops?.consumeReminder(id) ?? false })
        }
    }

    /// Gmail-style label pills, LEADING the subject (0.0.74).
    ///
    /// COLOURED, from `NestStyle.palette` — the same appearance-aware palette
    /// Nests already use. Two grey treatments were tried first
    /// (`secondary.opacity`, then `.quaternary`) and both read as invisible
    /// against the dark row (owner, 2026-09-11): a 9pt capsule has too little
    /// area for a tint that subtle to register.
    ///
    /// This is not a new exception to DESIGN's one-accent rule — Nests, the
    /// other user-created organisational object, already carry per-object
    /// palette colours, and a label is the same kind of thing. The colour is
    /// derived from the label's PATH and is stable across launches, so nothing
    /// needs configuring and "Receipts" looks the same on every row.
    ///
    /// Leaf name only ("Clients", not "Work/Clients"); the full path is on
    /// hover.
    ///
    /// Capped at two with a "+N" overflow, single line, no wrap: the row height
    /// is FIXED (the whole reason the preview line reserves two lines), so a
    /// wrapping pill strip would break every row's shape.
    @ViewBuilder private var folderPills: some View {
        ForEach(labels.prefix(2), id: \.self) { name in
            let tint = NestStyle.stableColor(for: name)
            Text(name)
                .font(.system(size: 9, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 5).padding(.vertical, 1)
                // The selected fill is a muted wash now (0.0.76), not a solid
                // accent surface, so the pill's own tint stays legible as-is —
                // no more white-on-selected special case.
                .background(Capsule().fill(tint.opacity(0.22)))
                .foregroundStyle(tint)
        }
        if labels.count > 2 {
            Text("+\(labels.count - 2)")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Color.secondary)
                .help(labels.dropFirst(2).joined(separator: ", "))
        }
    }

    /// Calendar-part + attachment indicators (tag-driven, trail the subject).
    @ViewBuilder private var statusGlyphs: some View {
        if thread.hasEvent {
            // Calendar-part indicator (the `event` tag, written by the
            // post-index retag pass) — same treatment as the paperclip.
            Image(systemName: "calendar").font(.caption2).foregroundStyle(secondary)
                .help("Calendar event")
        }
        if thread.hasAttachment {
            Image(systemName: "paperclip").font(.caption2).foregroundStyle(secondary)
        }
    }

    /// Tappable message count: expands the thread to preview its messages.
    @ViewBuilder private var threadCountCapsule: some View {
        if thread.total > 1 {
            Button(action: onToggleExpand) {
                HStack(spacing: 2) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 7, weight: .bold))
                    Text("\(thread.total)").font(.caption2).monospacedDigit()
                }
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(isExpanded ? AnyShapeStyle(Theme.accent.opacity(0.25)) : AnyShapeStyle(.quaternary), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse thread" : "Show \(thread.total) messages")
        }
    }

    /// The assistant's verdict pill + the heuristic "Spam?" chip. The chip is
    /// tag-driven — it shows with the assistant OFF, which is exactly when the
    /// deterministic layers are the only opinion. Same capsule language as
    /// AssistantPill's verdict pill; decorative — the answer verbs live in the
    /// context menu and the reader banner.
    @ViewBuilder private var verdictMarks: some View {
        if let badge, badge.hasMark {
            AssistantPill(badge: badge)
        }
        if thread.isSuspectedSpam {
            Text(SuspectedSpamWording.chip(serverFlagged: thread.isServerFlaggedSpam))
                .font(.system(size: 9, weight: .semibold))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Color.orange.opacity(0.18)))
                .foregroundStyle(.orange)
                .help(SuspectedSpamWording.chipHelp(serverFlagged: thread.isServerFlaggedSpam))
        }
    }

    /// The Flock glyph as a `Text` run, so both layouts can inline it into
    /// their preview text (one run keeps truncation/wrapping correct).
    /// Primary-tinted so the glyph reads against the secondary summary text
    /// (neutral, no per-kind color — DESIGN).
    private var flockGlyphText: Text {
        badge?.flockKind.map {
            Text(Image(systemName: $0.icon)).foregroundStyle(.primary) + Text("  ")
        } ?? Text("")
    }
}

// AssistantBadge + AssistantPill live in AssistantBadge.swift (this file was
// already far past the size rule; the badge is self-contained).
