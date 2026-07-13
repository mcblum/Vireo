import Foundation

/// Coordinates the spam classifiers — the place the detection "loop" lives, so
/// adding an external hook later (rspamd in a VM, an LLM service) is a matter of
/// appending another `SpamClassifier`. v1 ships only the built-in bogofilter.
///
/// Pure classification/training over maildir file paths — it never touches the
/// notmuch index or moves mail; AppState orchestrates that around it.
actor SpamFilter {
    private let classifiers: [SpamClassifier]

    init(classifiers: [SpamClassifier] = [BogofilterClassifier()]) {
        self.classifiers = classifiers
    }

    /// Combined verdict for one message. Any classifier that is confident it's
    /// spam wins immediately (so a cheap bogofilter "spam" short-circuits before
    /// the LLM even runs). Otherwise later classifiers get a chance to UPGRADE a
    /// "ham" to spam — that's how the LLM catches phishing the Bayesian filter
    /// misses. Falls back to the first definite (ham) verdict.
    func classify(file: String) async -> SpamVerdict? {
        var fallback: SpamVerdict?
        for classifier in classifiers {
            guard let verdict = await classifier.classify(file: file) else { continue }
            if verdict.definitive { return verdict }   // trusted sender → final; stop here
            if verdict.isSpam { return verdict }
            if fallback == nil { fallback = verdict }
        }
        return fallback
    }

    /// Teach every classifier that `files` are spam (or ham).
    func train(files: [String], asSpam: Bool) async {
        for classifier in classifiers { await classifier.train(files: files, asSpam: asSpam) }
    }
}

/// Layer −1 — the trusted-sender allowlist. Runs FIRST and, for any address the
/// user has vouched for, returns a DEFINITIVE ham that short-circuits the entire
/// pipeline: bogofilter can't re-flag a known-good sender, and (because AppState
/// also skips trusted mail before the LLM pass) the model is never even asked.
/// This is the deterministic "never spam my spouse" guarantee the learned layers
/// can't provide on their own.
struct AllowlistClassifier: SpamClassifier {
    let name = "allowlist"
    /// Lowercased trusted addresses (explicit + derived from contacts/sent).
    let trusted: Set<String>

    func classify(file: String) async -> SpamVerdict? {
        guard !trusted.isEmpty,
              let addr = MailSender.address(file: file), trusted.contains(addr) else { return nil }
        return SpamVerdict(label: .ham, score: 1.0, source: "allowlist",
                           reason: "from a trusted sender", definitive: true)
    }

    func train(files: [String], asSpam: Bool) async {}   // an allowlist doesn't learn
}

/// Layer −1's other half — the spam-ruled senders (0.0.39 spam learning). Runs
/// right after the allowlist and, for any address the user has ruled spam,
/// returns a DEFINITIVE spam: the user's prior decision replays without
/// bogofilter or the model being consulted. The allowlist wins ordering
/// conflicts by running first (a ham ruling replaces a spam ruling in the
/// store, so both matching is impossible anyway).
struct BlocklistClassifier: SpamClassifier {
    let name = "blocklist"
    /// Lowercased spam-ruled addresses.
    let spamRuled: Set<String>

    func classify(file: String) async -> SpamVerdict? {
        guard !spamRuled.isEmpty,
              let addr = MailSender.address(file: file), spamRuled.contains(addr) else { return nil }
        return SpamVerdict(label: .spam, score: 1.0, source: "blocklist",
                           reason: "you marked this sender spam", definitive: true)
    }

    func train(files: [String], asSpam: Bool) async {}   // a blocklist doesn't learn
}

/// Layer 0 — deterministic, high-precision rules that catch the blatant spam the
/// Bayesian filter hasn't been trained on yet: fake-transaction bait ("purchase
/// recorded" from a personal Gmail) and obvious obfuscation ("in_voice"). It is
/// conservative by design — it only votes SPAM on patterns that virtually never
/// occur in legitimate mail, and stays silent (nil) otherwise so bogofilter and
/// the LLM decide the rest. Runs first (cheapest, no I/O beyond the header read),
/// so a hit short-circuits before the slower layers. This is the layer that
/// "just works" with no training.
struct RulesClassifier: SpamClassifier {
    let name = "rules"
    /// The user's own addresses (lowercased) — never flag their own sends.
    let ownAddresses: Set<String>

    // Free webmail providers. A *transaction notice* from one of these is almost
    // always a scam — real receipts come from the company's own domain.
    private static let freeProviders: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com",
        "msn.com", "yahoo.com", "ymail.com", "icloud.com", "me.com", "mac.com",
        "proton.me", "protonmail.com", "aol.com", "gmx.com", "mail.com", "zoho.com",
    ]
    // Money words deliberately mangled to dodge filters — legit mail spells these
    // correctly, so this is near-zero false-positive.
    private static let obfuscation = re(#"in[\s_\.\-]+voice|inv0ice|p@yment|pay[\s_\.\-]+ment|wire[\s_\.\-]+transf|c0nfirm|verif1|acc0unt"#)
    // Subject that opens like an automated transaction notice.
    private static let txnStart = re(#"^\s*(re:\s*)?(invoice|receipt|payment|order|purchase|transaction|refund)\b"#)
    // …or pairs a transaction word with notice phrasing within a few words.
    private static let txnNotice = re(#"\b(invoice|receipt|purchase|order|payment|transaction|refund|billing|subscription)\b.{0,40}\b(confirm|confirmed|recorded|processed|received|success|notice|notification|details|summary|attached|receipt|number|#\d)"#)

    func classify(file: String) async -> SpamVerdict? {
        guard let (from, subject) = Self.fromAndSubject(file) else { return nil }
        let addr = Self.address(in: from)
        guard !addr.isEmpty, !ownAddresses.contains(addr) else { return nil }

        if Self.matches(Self.obfuscation, subject) {
            return verdict("subject looks deliberately obfuscated to dodge filters")
        }
        let domain = addr.split(separator: "@").last.map(String.init) ?? ""
        let isTxnNotice = Self.matches(Self.txnStart, subject) || Self.matches(Self.txnNotice, subject)
        if isTxnNotice, Self.freeProviders.contains(domain) {
            return verdict("transaction notice sent from a personal \(domain) address")
        }
        // Schools/universities never send you payment or order confirmations — a
        // transaction notice from a .edu / .ac / .sch / .k12 domain (e.g. the
        // compromised "x@school.edu.ph" account that sends "Payment Confirmation
        // Notice") is a near-certain scam.
        if isTxnNotice, Self.isAcademic(domain) {
            return verdict("payment notice from a school address (\(domain)) — a compromised-account scam pattern")
        }
        return nil
    }

    /// Academic domains: mit.edu, wlcormoc.edu.ph, ox.ac.uk, *.sch.*, *.k12.* — an
    /// "edu"/"ac"/"sch"/"k12" label in the public-suffix tail (last two labels).
    private static func isAcademic(_ domain: String) -> Bool {
        let labels = domain.split(separator: ".").map(String.init)
        return labels.suffix(2).contains { ["edu", "ac", "sch", "k12"].contains($0) }
    }

    func train(files: [String], asSpam: Bool) async {}   // rules don't learn

    private func verdict(_ why: String) -> SpamVerdict {
        SpamVerdict(label: .spam, score: 0.97, source: "rules", reason: why)
    }

    // MARK: helpers
    private static func re(_ p: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: .caseInsensitive)
    }
    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        !s.isEmpty && re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    private static func address(in from: String) -> String {
        if let lt = from.firstIndex(of: "<"), let gt = from[from.index(after: lt)...].firstIndex(of: ">") {
            return String(from[from.index(after: lt)..<gt]).lowercased().trimmingCharacters(in: .whitespaces)
        }
        // bare "user@host" with no angle brackets
        return from.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .first(where: { $0.contains("@") }).map { String($0).lowercased() } ?? ""
    }
    /// Read just the From and Subject headers (header block only, unfolded, RFC2047-decoded).
    private static func fromAndSubject(_ file: String) -> (from: String, subject: String)? {
        guard let data = FileManager.default.contents(atPath: file),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { return nil }
        var headers: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            if line.isEmpty { break }   // blank line ends the header block
            if let c = line.first, (c == " " || c == "\t"), !headers.isEmpty {
                headers[headers.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)   // folded continuation
            } else {
                headers.append(line)
            }
        }
        func value(_ name: String) -> String {
            let prefix = name + ":"
            for h in headers where h.count >= prefix.count && h.prefix(prefix.count).lowercased() == prefix {
                return MIMEHeader.decode(String(h.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces))
            }
            return ""
        }
        return (value("from"), value("subject"))
    }
}
