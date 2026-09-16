import Foundation

/// Evidence-first wording for the assistant's spam verdicts — ONE place the
/// reader banner, the Assistant activity feed, the per-message detail view, and
/// the message-list pill all pull from, so a mismatch reads the same way
/// everywhere (design pass 0.0.76).
///
/// The problem this fixes: "Assistant flagged this as spam" reads as a
/// conclusion, but the text under it was really describing a *mismatch* —
/// evidence the model weighed, not a verified fact. A screenshot alone never
/// establishes spam; only a human decision (Mark as Spam) or the mail server
/// itself does. So every headline here is hedged ("possible", "thinks", "may"),
/// and the supporting line states what was actually observed instead of
/// asserting a verdict.
enum VerdictWording {
    /// The headline for a verdict. `from` is the raw From header ("Name <a@b>"
    /// or a bare address); `reason` is the model's free-text explanation.
    static func title(for kind: VerdictKind, from: String, reason: String?) -> String {
        switch kind {
        case .trusted: return "Trusted sender"
        case .ok:      return "Looks fine"
        case .summary: return "Summarized, not reviewed"
        case .abstain: return "Assistant skipped this"
        case .error:   return "Assistant couldn't review this"
        case .wouldFlag, .spam:
            if SenderMismatchEvidence.detect(from: from, reason: reason) != nil {
                return "Possible sender mismatch"
            }
            let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "Unknown sender" : "Assistant thinks this may be spam"
        }
    }

    /// The supporting evidence line under the headline: the observed domains
    /// when a mismatch was detected (concrete, not the model's prose), else the
    /// model's own reason (already evidence — just not headlined as fact). nil
    /// when there is nothing to show.
    static func evidence(for kind: VerdictKind, from: String, reason: String?) -> String? {
        if kind == .wouldFlag || kind == .spam,
           let mismatch = SenderMismatchEvidence.detect(from: from, reason: reason) {
            return mismatch.description
        }
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// What produced this verdict — the plain-language "why" for surfaces that
    /// have room to explain themselves (a `.help` tooltip, or the per-message
    /// detail view), distinct from the one-word pill shown in a dense list.
    static func explanation(for kind: VerdictKind) -> String {
        switch kind {
        case .trusted:
            return "This sender is on your allowlist, so their mail is never scanned."
        case .ok:
            return "The assistant reviewed this message and didn't find anything concerning."
        case .wouldFlag:
            return "The assistant would move this to Spam, but is waiting for you to confirm (Preview/Confirm mode)."
        case .spam:
            return "The assistant moved this to Spam automatically."
        case .summary:
            return "The assistant summarized this message but didn't classify it."
        case .abstain:
            return "The model declined to review this message's content (a guardrail or unsupported language) — not a verdict."
        case .error:
            return "The assistant couldn't reach the model, or couldn't parse what it returned."
        }
    }

    /// Longer on-demand label for surfaces with room to spell a verdict out
    /// (the Assistant panel's per-message detail) — the same kind other
    /// surfaces show as a short pill ("Trusted"/"OK"). Falls back to the short
    /// badge label for kinds that are already precise at any length.
    static func detailLabel(for kind: VerdictKind) -> String {
        switch kind {
        case .trusted:   return "Trusted sender (on your allowlist)"
        case .ok:        return "Assistant: looks fine"
        // The list pill's short form is "Review" (0.0.76 — "Flag?" didn't say
        // what it was asking for); this surface has room to say the rest.
        case .wouldFlag: return "Needs review — assistant thinks this may be spam"
        default:         return kind.badge.label
        }
    }
}

/// Bridges the message-list badge's kind vocabulary to `VerdictKind` — the
/// wording vocabulary above — so the list pill's tooltip can agree with the
/// reader and assistant panel. nil for the states that aren't a verdict at all
/// (a body-preview snippet, or a live queue state).
extension AssistantBadge.Kind {
    var verdictKind: VerdictKind? {
        switch self {
        case .ok:         return .ok
        case .trusted:    return .trusted
        case .wouldFlag:  return .wouldFlag
        case .spam:       return .spam
        case .error:      return .error
        case .summarized: return .summary
        case .summaryOnly, .queued, .working: return nil
        }
    }
}

/// Detects a claimed-brand-vs-actual-sender-domain mismatch from a message's
/// From header and the model's free-text reason — the evidence a "sender
/// mismatch" warning is actually pointing at. Pure and deterministic: the
/// model's reason is prose, so this only trusts it for a SECOND domain to
/// contrast against the header's real one, never for the verdict itself.
struct SenderMismatchEvidence: Equatable {
    let claimedDomain: String
    let actualDomain: String

    var description: String { "Display name says \(claimedDomain); message is from \(actualDomain)." }

    /// Returns nil unless there's a real sending domain (from the address) AND
    /// a distinct second domain mentioned somewhere (the display name, or the
    /// model's reason) — a lone domain proves nothing.
    static func detect(from: String, reason: String?) -> SenderMismatchEvidence? {
        guard let address = MailSender.extractAddress(from),
              let actualDomain = MailSender.domain(of: address) else { return nil }
        let candidates = domains(in: from) + domains(in: reason ?? "")
        guard let claimed = candidates.first(where: { !domainsMatch($0, actualDomain) }) else { return nil }
        return SenderMismatchEvidence(claimedDomain: claimed, actualDomain: actualDomain)
    }

    /// Domain-like tokens ("paypal.com", "mail.example.co.uk") in free text,
    /// lowercased, in first-seen order, deduplicated.
    private static func domains(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: "\\b([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,}\\b",
            options: [.caseInsensitive]) else { return [] }
        let ns = text as NSString
        var seen = Set<String>()
        var out: [String] = []
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let token = ns.substring(with: m.range).lowercased()
            if seen.insert(token).inserted { out.append(token) }
        }
        return out
    }

    /// Same domain, or one is a subdomain of the other — a mismatch must be a
    /// genuinely different registrable domain, not `mail.example.com` vs
    /// `example.com`.
    private static func domainsMatch(_ a: String, _ b: String) -> Bool {
        a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }
}
