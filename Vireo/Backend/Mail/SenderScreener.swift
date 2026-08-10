import Foundation

/// Header-heuristic screening: is this message from an actual person, or from
/// machinery (newsletter, notification, receipt, bounce…)? Deterministic and
/// local — standard bulk-mail headers (RFC 2369/2919/3834/8058), bulk-platform
/// fingerprints, and no-reply-style sender addresses. Deliberately NO model
/// call: `is:human` must be instant, explainable, and work offline.
///
/// Verdicts are per-MESSAGE, not per-sender: a person posting through a mailing
/// list is list mail (it carries `List-Id`), while a direct note from the same
/// address is human. The verdict lands as notmuch tags via `AppState.screenSenders()`:
/// `screened` (watermark) + `automated` (machinery) + `known` (the sender is a
/// real correspondent — someone you've emailed, your Contacts, or trusted).
///
/// The `known` layer exists because headers alone CANNOT tell a person from a
/// scammer typing like one — hand-crafted phishing carries no bulk machinery
/// either. So: `is:human` = screened ∧ ¬automated ∧ known; the not-known rest
/// is `is:stranger` (cold humans + uncaught junk).
enum SenderScreener {

    /// Bump whenever the heuristics below change: `AppState.screenSenders()`
    /// compares it to the stamped version and re-screens the whole index, so a
    /// rule improvement reaches mail screened under the old rules.
    /// v4 (2026-08-03): the deliberate HEAL for the contact-scan poisoning —
    /// an unguarded launch scan marked ~20k strangers as correspondents, and
    /// the stranger re-screen never revisits wrongly-`known` mail, so only a
    /// full re-screen against the healed derived set removes the bad tags.
    /// (Trash/junk-LOCATED mail also stops being screened at all in v4 —
    /// see `screenCandidateSelector`.)
    static let rulesVersion = 4

    /// Headers whose mere presence marks a message automated: the mailing-list
    /// verbs (RFC 2919 `List-Id`, RFC 2369, RFC 8058 one-click unsubscribe),
    /// Gmail's bulk-sender `Feedback-ID`, and the auto-responder suppressors
    /// only machinery sets.
    private static let bulkHeaders = [
        "list-id", "list-unsubscribe", "list-post", "list-help",
        "feedback-id", "x-feedback-id", "x-msfbl",
        "x-auto-response-suppress", "x-autoreply", "x-autorespond",
    ]

    /// Header-name prefixes stamped by bulk-sending platforms (Mailchimp/Mandrill,
    /// SendGrid, Mailgun, SES, Postmark, SparkPost, Brevo, Customer.io, HubSpot,
    /// Campaign Monitor, Constant Contact, Klaviyo). A human's MUA never adds these.
    private static let espHeaderPrefixes = [
        "x-mailchimp", "x-mc-", "x-mandrill", "x-sg-", "x-sendgrid", "x-mailgun",
        "x-ses-", "x-postmark", "x-pm-", "x-msys-", "x-sib-", "x-cio-", "x-hs-",
        "x-campaign", "x-cm-", "x-ctct-", "x-klaviyo",
    ]

    /// Sender localparts that are automated whatever the rest of the message says.
    /// Conservative on purpose: `info@` / `support@` / `billing@` are often a real
    /// person at a small company, so they stay human unless a header says otherwise.
    private static let automatedLocalparts: Set<String> = [
        "noreply", "no-reply", "no_reply", "donotreply", "do-not-reply", "do_not_reply",
        "mailer-daemon", "postmaster", "bounce", "bounces", "notification",
        "notifications", "notify", "alert", "alerts", "newsletter", "newsletters",
        "news", "digest", "marketing", "promo", "promotions", "specials", "offers",
        "deals", "updates", "automated", "autoreply", "auto-reply", "auto-confirm",
        "robot", "receipts", "orders",
    ]

    /// Bulk-sending SUBDOMAIN labels: `quickbooks@notification.intuit.com`,
    /// `news@emails.tilebar.com`, `sketchup@email.trimble.com`. Only ever matched
    /// as the first label of a ≥3-label domain — a bare `someone@mail.com` /
    /// `@news.example` two-label domain is somebody's actual mail host.
    private static let bulkSubdomains: Set<String> = [
        "email", "emails", "newsletter", "newsletters", "news", "notification",
        "notifications", "marketing", "updates", "alerts", "bounce", "bounces",
        "mailer", "campaigns", "mg", "noreply", "no-reply", "reply",
        "order", "orders", "receipts", "transaction", "transactions",
    ]

    /// Localpart prefixes for the tokened bulk styles ("bounce-a1b2c3@",
    /// "noreply+tag@", "notification-xyz@").
    private static let automatedLocalpartPrefixes = [
        "noreply", "no-reply", "donotreply", "do-not-reply", "no_reply", "do_not_reply",
        "bounce-", "bounces-", "mailer-daemon", "notification-", "notifications-",
        "newsletter-", "reply-", "auto-confirm",
    ]

    /// One header-block read serving both verdicts: the automated reason
    /// (nil = human-shaped) and the sender address (for the correspondent
    /// check). No body read; an unreadable file defaults to human-shaped —
    /// never hide someone's mail because a file was mid-move during sync.
    static func screen(file path: String) -> (automatedReason: String?, sender: String?) {
        guard let data = MaildirMessage.headData(atPath: path, limit: 32 * 1024) else { return (nil, nil) }
        let headers = NotmuchClient.headerBlock(data)
        let sender = headers["from"].flatMap(MailSender.extractAddress)
        return (automatedReason(headers: headers), sender)
    }

    /// The reason `headers` mark the message automated, or nil = human.
    /// Keys must be lowercased/unfolded (`NotmuchClient.headerBlock` provides that).
    static func automatedReason(headers: [String: String]) -> String? {
        for h in bulkHeaders where headers[h] != nil { return h }
        if let p = headers["precedence"]?.lowercased(),
           p.contains("bulk") || p.contains("list") || p.contains("junk") || p.contains("auto") {
            return "precedence:\(p)"
        }
        // RFC 3834: anything but "no" ("auto-generated", "auto-replied", …).
        if let auto = headers["auto-submitted"]?.lowercased(),
           !auto.hasPrefix("no") {
            return "auto-submitted:\(auto)"
        }
        for key in headers.keys {
            if let hit = espHeaderPrefixes.first(where: { key.hasPrefix($0) }) { return hit }
            // Campaign trackers under any vendor prefix (X-RPCampaign, X-CampaignID…).
            // No human MUA emits a header with "campaign" in its name.
            if key.contains("campaign") { return key }
        }
        if let from = headers["from"], let addr = MailSender.extractAddress(from) {
            if let hit = automatedLocalpartHit(addr) { return "from:\(hit)" }
            if let hit = bulkSubdomainHit(addr) { return "domain:\(hit)" }
        }
        return nil
    }

    /// The bulk-subdomain label for `address`'s domain, or nil. Matches only the
    /// first label and only when a real subdomain exists (≥3 labels).
    static func bulkSubdomainHit(_ address: String) -> String? {
        guard let at = address.firstIndex(of: "@") else { return nil }
        let labels = address[address.index(after: at)...].lowercased().split(separator: ".")
        guard labels.count >= 3, let first = labels.first else { return nil }
        return bulkSubdomains.contains(String(first)) ? String(first) : nil
    }

    /// The matching automated pattern for `address`'s localpart, or nil.
    /// `+tag` suffixes are stripped first (`noreply+billing@` still matches).
    static func automatedLocalpartHit(_ address: String) -> String? {
        guard let at = address.firstIndex(of: "@") else { return nil }
        var local = String(address[..<at]).lowercased()
        if let plus = local.firstIndex(of: "+") { local = String(local[..<plus]) }
        if automatedLocalparts.contains(local) { return local }
        // The no-reply family reads automated ANYWHERE in the localpart —
        // `drive-shares-dm-noreply@google.com`. No human address contains it.
        for marker in ["noreply", "no-reply", "no_reply", "donotreply", "do-not-reply", "do_not_reply"]
        where local.contains(marker) { return marker }
        return automatedLocalpartPrefixes.first(where: { local.hasPrefix($0) })
    }
}
