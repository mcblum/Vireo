import SwiftUI

/// What a message-list row shows about the assistant: a verdict pill, a live
/// "working on it" mark, or nothing at all — plus the preview line beneath.
///
/// Moved out of MessageListView (already far past the file-size rule) when the
/// live queue states landed, so the whole precedence lives in one readable
/// place beside the tests that pin it.
struct AssistantBadge: Equatable {
    // `.summarized` = the assistant summarized this message but didn't classify it
    // (a summary-only verdict) — shows a subtle sparkles pill so the row doesn't look
    // untouched. `.summaryOnly` = a body-preview snippet (Appearance ▸ body mode), which
    // is just the message's opening text and carries NO pill.
    // `.queued`/`.working` are LIVE states — this pass has the message in hand right
    // now. They are the only states that appear without a logged verdict, and they
    // always give way to one.
    enum Kind { case ok, trusted, wouldFlag, spam, error, summarized, summaryOnly, queued, working }
    let kind: Kind
    let reason: String
    /// One-line preview under the subject: the AI summary when there is one, else
    /// the first characters of the message text (see `ListPreviewResolver`).
    var summary: String
    /// The message's Flock, when Flocks are on and it's a real (nestable) kind —
    /// its icon leads the summary line as a small glyph (the iOS type-icon idiom
    /// the whole feature grew from). nil = no glyph.
    var flockKind: MailKind? = nil
    /// The raw From header ("Name <a@b>" or a bare address) — carried through
    /// so the list pill's tooltip can share `VerdictWording`'s evidence-first
    /// phrasing with the reader and Assistant panel (0.0.76). Empty for the
    /// snippet/live-state initializers, which have no message header to hand.
    var from: String = ""

    /// `isTrusted`: the sender is on the live allowlist — it supersedes any stale
    /// logged verdict, mirroring the activity pane's `effectivelyTrusted` (a sender
    /// you vouched for is never shown as OK/spam/error).
    /// Snippet-only badge (body-preview mode, no verdict entry): renders the
    /// preview line with no pill.
    init(snippet: String) {
        kind = .summaryOnly
        reason = ""
        summary = snippet
    }

    /// The assistant has this message in hand right now: `working` = a model call
    /// in flight, otherwise it's waiting its turn in the current pass.
    init(working: Bool, summary: String) {
        kind = working ? .working : .queued
        reason = working ? "The assistant is reading this message" : "Waiting for the assistant"
        self.summary = summary
    }

    init?(_ a: LLMActivity, isTrusted: Bool = false) {
        if isTrusted || a.verdict == "trusted" {
            kind = .trusted   // allowlisted sender — deliberately not scanned
        } else {
            switch a.verdict {
            case "ham":     kind = .ok
            case "spam":    kind = (a.applied == true) ? .spam : .wouldFlag
            case "error":   kind = .error   // the model couldn't be reached / parsed for this one
            case "summary": kind = .summarized   // summarized but not classified — subtle pill
            default:        return nil
            }
        }
        reason = a.reason ?? ""
        summary = a.summary ?? ""
        from = a.from
    }

    var display: (text: String, color: Color) {
        switch kind {
        case .ok:        return ("OK", .green)
        case .trusted:   return ("Trusted", .blue)
        // 0.0.76 — design review: "Flag?" read as ambiguous (a question about
        // what, exactly?). ".wouldFlag" means the assistant's verdict was
        // spam but NOT applied — the message stayed in the inbox awaiting a
        // human call — so "Review" names the ask directly. The tooltip (see
        // `AssistantPill.tooltip` / `VerdictWording`) carries the evidence.
        case .wouldFlag:   return ("Review", .yellow)
        case .spam:        return ("Spam", .red)
        case .error:       return ("Error", .gray)
        case .summarized:  return ("Summary", .secondary)   // shown as a sparkles glyph (see `symbol`)
        case .summaryOnly: return ("", .secondary)   // never rendered — no pill for a body-preview snippet
        case .queued:      return ("", .secondary)   // drawn as a hollow dot, not a pill
        case .working:     return ("", .secondary)   // drawn as a pulsing glyph, not a pill
        }
    }

    /// SF Symbol shown instead of text, for pills that read better as a glyph.
    /// `.summarized` uses a subtle sparkles mark rather than the word "Summary";
    /// `.working` uses the SAME mark so finishing is a fade, not a shape change.
    var symbol: String? { (kind == .summarized || kind == .working) ? "sparkles" : nil }

    /// Whether this badge draws any mark at all beside the subject. Routine
    /// outcomes (`.ok`/`.trusted`) are gated out by `BadgePolicy` — quiet by
    /// default in the list; the full verdict stays visible on demand in the
    /// reader's assistant strip and the Assistant panel. See `BadgePolicy`.
    var hasMark: Bool { BadgePolicy.shouldShowInList(kind) }

    // MARK: - Row precedence

    /// The badge for one row, from everything known about its message. Pure and
    /// static so the precedence is testable — it is the part with real states in
    /// it, and the part that decides how noisy the list looks.
    ///
    /// The rule, in order:
    /// 1. **Badges off** (Appearance) — the preview line only, never a mark.
    /// 2. **Live states** outrank a settled verdict for as long as they last:
    ///    saying "we're on it" is more useful than restating a pill that will be
    ///    back a second later.
    /// 3. **A logged verdict** — the existing pills.
    /// 4. **Neither** — the preview line alone, or nothing if there isn't one.
    ///
    /// Note what is deliberately absent: *done* and *skipped* render no mark.
    /// Success is signalled by the summary line appearing, and mail past the
    /// backlog cap is skipped forever — a permanent grey dot on most of a large
    /// mailbox would be noise the user cannot act on.
    static func forRow(entry: LLMActivity?, isTrusted: Bool, line: String,
                       isQueued: Bool, isWorking: Bool, badgesHidden: Bool,
                       flocksEnabled: Bool = false) -> AssistantBadge? {
        func lineOnly() -> AssistantBadge? { line.isEmpty ? nil : AssistantBadge(snippet: line) }
        guard !badgesHidden else { return lineOnly() }
        if isWorking { return AssistantBadge(working: true, summary: line) }
        if isQueued  { return AssistantBadge(working: false, summary: line) }
        guard let entry, var badge = AssistantBadge(entry, isTrusted: isTrusted) else { return lineOnly() }
        badge.summary = line
        // The Flock glyph leads the summary line (Settings ▸ Appearance type-icon
        // idiom) — only when Flocks are on and it's a real, nestable kind.
        if flocksEnabled, let slug = entry.kind, let k = MailKind(rawValue: slug), k.nestable {
            badge.flockKind = k
        }
        return badge
    }
}

/// The mark beside a row's subject: a verdict pill, or one of the two live
/// assistant states. Feature-local to the message list (see STYLEGUIDE).
struct AssistantPill: View {
    let badge: AssistantBadge
    /// Drives the in-flight glyph's pulse. Started in `onAppear` so a recycled
    /// table cell restarts it.
    @State private var pulsing = false

    var body: some View {
        switch badge.kind {
        case .queued:  queuedDot
        case .working: workingGlyph
        default:       verdictPill
        }
    }

    /// Waiting its turn: a hollow dot, no text, no capsule. Deliberately the
    /// quietest mark in the list — it is transient, it asks nothing of the user,
    /// and a catch-up pass puts up to 25 of them on screen at once, which must
    /// not read as 25 alerts.
    private var queuedDot: some View {
        Circle()
            .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1)
            .frame(width: 7, height: 7)
            .help(badge.reason)
    }

    /// In flight: the same sparkles mark a summarized row settles into, pulsing.
    /// Sharing the glyph makes finishing a fade rather than a shape change. No
    /// capsule, so it reads as lighter than the settled `.summarized` pill.
    private var workingGlyph: some View {
        Image(systemName: "sparkles")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.secondary)
            .opacity(pulsing ? 1 : 0.4)
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulsing)
            .onAppear { pulsing = true }
            .help(badge.reason)
    }

    /// The settled verdict: hover reveals the model's reason.
    private var verdictPill: some View {
        let d = badge.display
        return Group {
            if let symbol = badge.symbol {
                Image(systemName: symbol).font(.system(size: 8, weight: .semibold))
            } else {
                Text(d.text).font(.system(size: 9, weight: .semibold))
            }
        }
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(Capsule().fill(d.color.opacity(0.18)))
        .foregroundStyle(d.color)
        .help(tooltip)
    }

    /// Evidence-first tooltip, shared with the reader banner and Assistant
    /// panel via `VerdictWording` — a "Spam" pill's hover text says the same
    /// thing wherever it's shown. Falls back to the bare reason (or a generic
    /// label) for the badge kinds that don't map onto `VerdictKind`.
    private var tooltip: String {
        guard let verdictKind = badge.kind.verdictKind else {
            return badge.reason.isEmpty ? "Assistant: \(badge.display.text)" : badge.reason
        }
        let reason = badge.reason.isEmpty ? nil : badge.reason
        return VerdictWording.evidence(for: verdictKind, from: badge.from, reason: reason)
            ?? VerdictWording.explanation(for: verdictKind)
    }
}
