import Foundation

/// The canonical, closed taxonomy of mail *kinds* the assistant assigns — the
/// "Flocks" shown in the sidebar. ONE axis only: what KIND of message this is,
/// never what area of life it concerns (there are deliberately no Work / Medical /
/// Finance cases — those are *topics* that cut across every kind, and mixing a
/// topic axis into a kind axis is what produced the old 259-string free-text mess).
///
/// The model is constrained to these values (JSON-schema `enum`); legacy free-text
/// labels are folded in by `normalize` for the one-time backlog migration. The
/// durable signal is a single `kind/<slug>` notmuch tag per message.
///
/// `.other` is the honest escape hatch (ambiguous / unclear) — with no confidence
/// score to lean on, a clean `.other` beats a confident wrong label. It is
/// deliberately NOT a Flock: `nestable` is false, so no sidebar nest is created
/// for it and no `kind/other` tag is ever written.
enum MailKind: String, CaseIterable, Codable, Hashable {
    case personal
    case calendar
    case security
    case receipt
    case travel
    case newsletter
    case promotion
    case notification
    case other

    /// The notmuch tag for this kind (`kind/<slug>`). The slug is the raw value.
    var tag: String { "kind/\(rawValue)" }

    /// Sidebar label.
    var title: String {
        switch self {
        case .personal:     return "Personal"
        case .calendar:     return "Calendar"
        case .security:     return "Security"
        case .receipt:      return "Receipt"
        case .travel:       return "Travel"
        case .newsletter:   return "Newsletter"
        case .promotion:    return "Promotion"
        case .notification: return "Notification"
        case .other:        return "Other"
        }
    }

    /// SF Symbol for the nest row. Every name here is in the verified `NestStyle`
    /// vocabulary (and re-checked by `MailKindTests`), so none renders as a blank
    /// cell. Kept neutral (no per-kind color) on purpose — DESIGN's "one accent +
    /// one warm pop; everything else neutral" rule means the glyph carries the
    /// identity, not a rainbow of eight tints.
    var icon: String {
        switch self {
        case .personal:     return "person"
        case .calendar:     return "calendar"
        case .security:     return "lock"
        case .receipt:      return "creditcard"
        case .travel:       return "airplane"
        case .newsletter:   return "newspaper"
        case .promotion:    return "tag"
        case .notification: return "bell"
        case .other:        return "tray"
        }
    }

    /// One-line definition handed to the model — kept terse because it rides in the
    /// prompt. The enum constraint does the heavy lifting; this just disambiguates.
    var gloss: String {
        switch self {
        case .personal:     return "a real person writing to you directly (including one-to-one business)"
        case .calendar:     return "meeting invites, scheduling proposals, event RSVPs"
        case .security:     return "login codes, password resets, account-security alerts"
        case .receipt:      return "a record of a purchase, order, or payment you made — an order confirmation, receipt, invoice, payment or renewal notice (an amount is common but not required); NOT a mere status update about an existing order"
        case .travel:       return "flights, hotels, car rentals, trip bookings and reservations, itineraries, boarding passes, check-in — even when phrased as \"confirmed\" or \"booked\""
        case .newsletter:   return "editorial content the reader subscribed to read"
        case .promotion:    return "marketing, sales, discounts, offers"
        case .notification: return "an automated status update or alert with no purchase record — including shipping and delivery status (shipped, out for delivery, delivered, tracking), plus app, service, and account notices"
        case .other:        return "none of the above, or unclear"
        }
    }

    /// Whether this kind gets a sidebar Flock. `.other` never does.
    var nestable: Bool { self != .other }

    /// The kinds that appear as Flocks, in sidebar order — needs-you, then
    /// keep/reference, then noise (Personal · Calendar / Security · Receipt ·
    /// Travel / Newsletter · Promotion · Notification).
    static let flocks: [MailKind] = [
        .personal, .calendar, .security, .receipt, .travel, .newsletter, .promotion, .notification,
    ]

    /// Appearance prefs (Settings ▸ Appearance), both default ON. `showFlocksKey`
    /// is the master — hides the sidebar Flocks section entirely and is a
    /// prerequisite for the glyph; `showFlockInSummaryKey` is the sub-toggle for the
    /// glyph that leads a message's summary line. Keyed for @AppStorage across views.
    static let showFlocksKey = "pmShowFlocks"
    static let showFlockInSummaryKey = "pmShowFlockInSummary"

    /// The values the model may return — the JSON-schema `enum` for the `kind` field.
    static var schemaValues: [String] { allCases.map(\.rawValue) }

    // MARK: - Mapping model output & legacy labels

    /// Map a model's returned `kind` string to a case. Structured output should hand
    /// back an exact slug; anything off-list degrades to `.other` (never a junk tag),
    /// after one lenient pass through `normalize`. Validating at this boundary keeps a
    /// misbehaving small model from ever minting a bogus `kind/*` tag.
    static func fromModel(_ s: String?) -> MailKind {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty
        else { return .other }
        if let exact = MailKind(rawValue: s) { return exact }
        return normalize(s) ?? .other
    }

    /// Deterministic, guardrail-proof detection of auth / account-security mail —
    /// verification codes, sign-in alerts, password resets. Returns `.security` on a
    /// confident phrase match, else nil (defer to the model). This exists because Apple
    /// Intelligence's safety guardrail REFUSES to classify credential-shaped content, so
    /// the model alone leaves the Security flock empty (measured 0/5 in the eval). Kept to
    /// high-precision phrases — "confirmation code" (travel PNRs) and bare promo codes are
    /// deliberately excluded so a booking or a sale doesn't false-positive as security.
    static func securityKind(subject: String, body: String) -> MailKind? {
        let text = (subject + " \n " + body).lowercased()
        let signals = [
            // one-time codes
            "verification code", "one-time passcode", "one-time password", "one time passcode",
            "security code", "passcode is", "your otp", "otp is", "2fa", "two-factor", "two factor",
            // password
            "reset your password", "password reset", "reset password", "change your password",
            "your password was changed", "password has been changed",
            // sign-in / account security
            "new sign-in", "new sign in", "sign-in attempt", "sign in attempt", "new login",
            "log-in attempt", "sign-in from", "was this you", "verify it was you",
            "verify your identity", "verify your device", "security alert", "suspicious activity",
            "unusual activity", "unusual sign-in", "unrecognized device", "we noticed a sign-in",
        ]
        return signals.contains(where: text.contains) ? .security : nil
    }

    /// Fold a LEGACY free-text category (the pre-taxonomy vocabulary — ~259 distinct
    /// strings) into a canonical kind for the one-time backlog migration. Returns
    /// `nil` for spam-reason labels and anything with no confident mapping, so those
    /// messages are left un-flocked rather than mis-sorted.
    static func normalize(_ raw: String) -> MailKind? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s != "short label" else { return nil }

        // Spam-reason / verdict labels are NEVER a kind. The old spam scan wrote its
        // *reason* into the same field mail-kind used; those must not become Flocks.
        let spamMarkers = ["unsolicited", "phish", "scam", "advance-fee", "advance fee",
                           "malware", "fraud", "spam", "solicit", "sextortion",
                           "sender rule", "blackmail", "credential"]
        if spamMarkers.contains(where: s.contains) { return nil }
        if ["legitimate", "legit", "not spam", "ham", "safe", "clean", "suspicious"].contains(s) { return nil }

        // Exact canonical labels first, then substring families (casing / extra words).
        if let k = exactMap[s] { return k }
        for (needle, kind) in containsMap where s.contains(needle) { return kind }
        return nil
    }

    /// Exact-match table for the common, canonical legacy labels (post-lowercasing).
    private static let exactMap: [String: MailKind] = [
        // Newsletter — editorial content you subscribed to read.
        "newsletter": .newsletter, "newsletters": .newsletter, "legitimate newsletter": .newsletter,
        "digest": .newsletter, "recipe": .newsletter, "educational": .newsletter, "blog": .newsletter,
        // Receipt — the money / order paper trail.
        "transactional": .receipt, "transaction": .receipt, "invoice": .receipt, "receipt": .receipt,
        "order confirmation": .receipt, "order": .receipt, "confirmation": .receipt, "purchase": .receipt,
        "payment": .receipt, "billing": .receipt, "bill": .receipt, "renewal": .receipt,
        "subscription": .receipt, "shipping": .receipt, "delivery": .receipt, "finance": .receipt,
        // Promotion — marketing you tolerate.
        "marketing": .promotion, "promotional": .promotion, "promotional email": .promotion,
        "promo": .promotion, "promotion": .promotion, "sale": .promotion, "offer": .promotion,
        "deal": .promotion, "discount": .promotion, "product": .promotion, "survey": .promotion,
        // Security — auth & account-safety.
        "security": .security, "security alert": .security, "account security": .security,
        "verification": .security, "password": .security, "2fa": .security, "authentication": .security,
        // Personal — a human writing to you.
        "personal": .personal, "business": .personal, "correspondence": .personal, "reply": .personal,
        // Calendar — invites & scheduling.
        "scheduling": .calendar, "event": .calendar, "event invitation": .calendar, "invitation": .calendar,
        "invite": .calendar, "meeting": .calendar, "calendar": .calendar, "registration": .calendar,
        "rsvp": .calendar,
        // Travel — itineraries & reservations.
        "travel": .travel, "itinerary": .travel, "flight": .travel, "hotel": .travel,
        "reservation": .travel, "booking": .travel, "trip": .travel,
        // Notification — automated, none-of-the-above.
        "notification": .notification, "alert": .notification, "system alert": .notification,
        "update": .notification, "report": .notification, "error report": .notification,
        "performance": .notification, "technical": .notification, "technical issue": .notification,
        "info": .notification, "informational": .notification, "system": .notification,
        "status": .notification, "service": .notification, "account": .notification,
    ]

    /// Substring fallback for variants the exact table misses.
    private static let containsMap: [(String, MailKind)] = [
        ("newsletter", .newsletter), ("invoice", .receipt), ("receipt", .receipt), ("order", .receipt),
        ("payment", .receipt), ("purchase", .receipt), ("billing", .receipt), ("shipping", .receipt),
        ("promo", .promotion), ("marketing", .promotion), ("sale", .promotion),
        ("security", .security), ("password", .security), ("schedul", .calendar), ("event", .calendar),
        ("invit", .calendar), ("travel", .travel), ("flight", .travel), ("notif", .notification),
        ("alert", .notification),
    ]
}
