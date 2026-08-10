import Foundation

/// A SpamCop email submission: the original spam, attached whole, to the user's
/// personal `submit.<code>@spam.spamcop.net` address.
///
/// SpamCop parses the message's own `Received` chain to find the true source and
/// notifies that network's abuse desk — so it reaches operators an ESP complaint
/// does not, and its reports also feed the SCBL blocklist. The submit address is
/// per-account and requires a spamcop.net registration, so this is opt-in: an
/// empty setting hides the option entirely.
///
/// Same shape as `ARFReportBuilder` — pure, deterministic, output handed straight
/// to `SMTPClient.submit`.
enum SpamCopSubmission {

    /// SpamCop rejects a submission over 50 KB. Reports over this are still
    /// allowed to go (SpamCop reads headers first, and a partial parse is worth
    /// more than nothing) but the sheet warns first.
    static let sizeBudget = 50 * 1024

    struct Input {
        var to: String
        var from: EmailAddress
        var originalRaw: Data
        var date: Date
        var boundarySeed: String
        var messageID: String
    }

    /// Whether `raw` will overshoot SpamCop's per-submission cap. Measured on the
    /// encoded size, since base64 inflates by ~4/3 and that is what actually
    /// crosses the wire.
    static func exceedsBudget(_ raw: Data) -> Bool { encodedSize(raw) > sizeBudget }

    static func encodedSize(_ raw: Data) -> Int {
        ARFReportBuilder.encoding(for: raw) == .base64 ? ((raw.count + 2) / 3) * 4 : raw.count
    }

    static func build(_ input: Input) -> String {
        let boundary = ARFReportBuilder.safeBoundary(seed: input.boundarySeed,
                                                     avoiding: input.originalRaw)
        var out = ""
        out += "From: \(ARFReportBuilder.formatted(input.from))\r\n"
        out += "To: \(input.to)\r\n"
        // SpamCop keys off the attachment, not the subject; a fixed subject keeps
        // the spammer's own text out of a header we control.
        out += "Subject: Spam submission\r\n"
        out += "Date: \(ARFReportBuilder.rfc822Date(input.date))\r\n"
        out += "Message-ID: <\(input.messageID)>\r\n"
        out += "MIME-Version: 1.0\r\n"
        out += "Content-Type: multipart/mixed; boundary=\"\(boundary)\"\r\n"
        out += "\r\n"
        out += "This is a multi-part message in MIME format.\r\n"

        out += "\r\n--\(boundary)\r\n"
        out += "Content-Type: text/plain; charset=utf-8\r\n"
        out += "Content-Transfer-Encoding: 8bit\r\n\r\n"
        out += "Spam received. The original message is attached with full headers.\r\n"

        out += "\r\n--\(boundary)\r\n"
        out += "Content-Type: message/rfc822\r\n"
        switch ARFReportBuilder.encoding(for: input.originalRaw) {
        case .inline:
            out += "Content-Transfer-Encoding: 8bit\r\n"
            out += "Content-Disposition: attachment; filename=\"spam.eml\"\r\n\r\n"
            out += String(decoding: input.originalRaw, as: UTF8.self)
        case .base64:
            out += "Content-Transfer-Encoding: base64\r\n"
            out += "Content-Disposition: attachment; filename=\"spam.eml\"\r\n\r\n"
            out += ARFReportBuilder.wrapped(input.originalRaw.base64EncodedString())
        }
        out += "\r\n\r\n--\(boundary)--\r\n"
        return out
    }

    /// The user's personal submit address (Settings ▸ Subscriptions). Empty when
    /// unset, which hides the SpamCop option everywhere — the address only exists
    /// if the user registered at spamcop.net, so there is nothing to default to.
    /// Same UserDefaults shape as `UnsubscribeWebhook.url`.
    enum Setting {
        static let storageKey = "pmSpamCopSubmitAddress"

        static var address: String {
            UserDefaults.standard.string(forKey: storageKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    /// A plausible SpamCop submit address. Used only to keep an obviously wrong
    /// Settings entry from silently failing later — deliberately loose, since the
    /// exact host has changed over the years and a false rejection is worse than
    /// a bounced submission.
    static func looksLikeSubmitAddress(_ value: String) -> Bool {
        let v = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard v.contains("@"), !v.hasPrefix("@"), !v.hasSuffix("@") else { return false }
        return v.hasSuffix("spamcop.net")
    }
}
