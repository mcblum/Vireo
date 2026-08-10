import Foundation

/// Header forensics for an abuse report (0.0.57): who actually put this message
/// on the wire, and which abuse desk can act on it.
///
/// Entirely **local and pure** — every contact is derived from headers already
/// on disk. Vireo deliberately makes no RDAP / whois / Abusix lookup: that would
/// buy a network round trip (and an egress row, and the spam sender's IP leaving
/// the machine) to learn the netblock owner, who is in practice the same party an
/// ESP complaint already reaches.
///
/// ## The trust problem — this is the sharp edge of the whole feature
///
/// Vireo does no DKIM cryptography. A `DKIM-Signature: d=` header is written by
/// whoever sent the message, so a spammer may name any domain they like. A report
/// aimed at a forged `d=` lands on an innocent third party's abuse desk — the app
/// would become the abuse vector. The rules, all load-bearing:
///
/// 1. The only trustworthy authentication statements are the
///    `Authentication-Results` headers the user's OWN inbound server wrote —
///    the CONTIGUOUS run of headers sharing the FIRST header's authserv-id
///    (`trustedAuthResults`). Headers are prepended in transit, so our MX's
///    block necessarily sits on top; a header bearing our authserv-id but
///    appearing AFTER a foreign one can only be forged. (A forged same-id
///    header adjacent below our genuine block is the residual risk; RFC 8601
///    §5 has receivers strip inbound headers bearing their own authserv-id
///    for exactly this reason, and the review sheet remains the last check.)
/// 2. A contact is offered ONLY when it rests on verified evidence (a
///    `dkim=pass` signer or an `spf=pass` envelope domain from those trusted
///    headers) or on the curated `ProviderDirectory` — a parent provider
///    whose staffed abuse desk can act on its tenant regardless of what the
///    tenant spoofed. Sender-written claims that verify nothing and map to
///    no provider are the "everything here is spoofed" case: no contact at
///    all, and the Report Spam… verb greys out.
/// 3. Only verified contacts are pre-selected in the sheet.
///
/// `From:` is never used as a contact on its own. It is the most trivially forged
/// field in mail, and complaining to the domain a spammer *impersonated* is worse
/// than not complaining.
enum SpamForensics {

    /// How much of the file to read for headers. Generous — `Received` chains on
    /// heavily-relayed mail are long — but bounded, so a 25 MB attachment never
    /// lands in memory for a header peek.
    private static let headerReadLimit = 128 * 1024

    // MARK: - Types

    /// How much the user's own mail server backs a contact's evidence.
    /// (Vireo does no DKIM cryptography of its own; see the type doc for why
    /// local verification would be worse than useless here.)
    enum Trust: Equatable, Hashable {
        case verified          // our MX: dkim=pass signer or spf=pass envelope
        case unverified        // a sender-written claim, offered only via the provider directory

        /// Only evidence our own MX vouched for is pre-selected.
        var isPreselected: Bool { self == .verified }
    }

    /// A resolved abuse desk, carrying WHY it was chosen — the sheet shows the
    /// reason beside every recipient, because the user is the last check on a
    /// forged header before a complaint goes out.
    struct Contact: Equatable, Identifiable, Hashable {
        var address: String
        var domain: String
        /// Human-readable provenance, e.g. "DKIM-signed by sendgrid.net,
        /// verified by your mail server".
        var reason: String
        var trust: Trust
        var id: String { address }

        var isVerified: Bool { trust == .verified }
    }

    /// One method's result from an `Authentication-Results` header —
    /// `dkim=pass header.d=example.com` becomes
    /// `(method: "dkim", result: "pass", domain: "example.com")`.
    struct AuthResult: Equatable {
        var method: String
        var result: String
        var domain: String?
    }

    /// What the headers say. Every field is optional — spam is malformed by
    /// nature, and a missing field must degrade the report, never block it.
    struct Evidence: Equatable {
        var fromAddress: String?
        var fromDomain: String?
        var returnPathDomain: String?
        /// Domains our own MX said `dkim=pass` for.
        var verifiedDKIMDomains: [String] = []
        /// Domains our own MX said `dkim=FAIL` for — a claim it actively
        /// refuted. Not the same as unverified.
        var failedDKIMDomains: [String] = []
        /// Raw `DKIM-Signature: d=` values — the sender's unverified claim.
        var claimedDKIMDomains: [String] = []
        /// Our MX's DMARC verdict, when it reported one. `fail` is the
        /// strongest impersonation signal available without crypto: the From
        /// domain doesn't align with anything that authenticated.
        var dmarcResult: String?
        /// Our MX's SPF verdict, when reported.
        var spfResult: String?
        /// The envelope domain the SPF check examined (`smtp.mailfrom`). With
        /// `spfResult == "pass"` this is REAL evidence: the domain's owner
        /// authorized the connecting IP, so the mail genuinely came through
        /// that domain's infrastructure — the field find on a throwaway
        /// Microsoft tenant whose DKIM key was already deleted (dkim=fail)
        /// but whose SPF still passed, naming the tenant to report.
        var spfDomain: String?

        /// The From domain is probably forged: DMARC checked alignment and it
        /// failed. `none` is NOT this — it means the domain publishes no
        /// policy, which is silence, not a failure.
        var dmarcFailed: Bool { dmarcResult == "fail" }

        /// Every domain the user's own MX vouched for, strongest first.
        var verifiedDomains: [String] {
            var out = verifiedDKIMDomains
            if spfResult == "pass", let d = spfDomain, !out.contains(d) { out.append(d) }
            return out
        }
        /// Display name of a recognized bulk platform, e.g. "SendGrid".
        var espName: String?
        var arrivalDate: String?
        var originalMailFrom: String?
        var messageID: String?
        var subject: String?

        /// The domain the ARF `Reported-Domain` field names: the best-supported
        /// statement about who sent this, verified first.
        var reportedDomain: String? {
            verifiedDomains.first ?? returnPathDomain ?? fromDomain
        }
    }

    // MARK: - Reading

    /// Evidence from a maildir file. Nil only when the file can't be read.
    static func evidence(headersAt path: String) -> Evidence? {
        guard let data = MaildirMessage.headData(atPath: path, limit: headerReadLimit) else { return nil }
        return evidence(headerLines: headerLines(data))
    }

    /// Ordered, unfolded `(lowercased name, value)` pairs — **every** occurrence,
    /// in file order.
    ///
    /// `NotmuchClient.headerBlock` is the usual reader but returns a dictionary
    /// that keeps only the first occurrence of each name. That is wrong here twice
    /// over: a message routinely carries several `DKIM-Signature` headers (author
    /// domain *and* ESP), and the position of an `Authentication-Results` header
    /// is exactly what decides whether it can be trusted.
    static func headerLines(_ data: Data) -> [(name: String, value: String)] {
        let text = String(decoding: data, as: UTF8.self)
        let head: Substring
        if let r = text.range(of: "\r\n\r\n") { head = text[..<r.lowerBound] }
        else if let r = text.range(of: "\n\n") { head = text[..<r.lowerBound] }
        else { head = Substring(text) }

        var unfolded: [String] = []
        for rawLine in head.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : String(rawLine)
            if let f = line.first, f == " " || f == "\t", !unfolded.isEmpty {
                unfolded[unfolded.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                unfolded.append(line)
            }
        }
        return unfolded.compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else { return nil }
            return (name, String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }
    }

    /// The pure core — tests drive this directly with hand-written header lines.
    static func evidence(headerLines lines: [(name: String, value: String)]) -> Evidence {
        var e = Evidence()
        func first(_ name: String) -> String? { lines.first(where: { $0.name == name })?.value }

        e.subject = first("subject")
        e.messageID = first("message-id")
        e.fromAddress = first("from").flatMap(MailSender.extractAddress)
        e.fromDomain = e.fromAddress.flatMap(domain(ofAddress:)).map(organizationDomain)

        // Return-Path is the envelope sender — the bounce address, written by the
        // receiving MTA, and the closest thing in the file to "who actually
        // submitted this". `<>` (a null bounce path) carries no domain.
        if let rp = first("return-path")?.trimmingCharacters(in: CharacterSet(charactersIn: "<>")),
           !rp.isEmpty, let d = domain(ofAddress: rp) {
            e.returnPathDomain = organizationDomain(d)
            e.originalMailFrom = rp
        }

        // Only the trusted run of Authentication-Results headers is read —
        // see `trustedAuthResults` for the rule and its rationale. Every
        // method's verdict inside that run counts: the common Postfix/
        // OpenDKIM/OpenDMARC arrangement (Mail-in-a-Box) writes one header
        // PER METHOD, so reading a single header sees `dmarc=none` and
        // misses the `dkim=fail` two headers down (field find 2026-08-02).
        let arHeaders = lines.filter { $0.name == "authentication-results" }.map(\.value)
        let results = trustedAuthResults(arHeaders).flatMap(parseAuthenticationResults)
        e.verifiedDKIMDomains = results
            .filter { $0.method == "dkim" && $0.result == "pass" }
            .compactMap(\.domain).map(organizationDomain)
        e.failedDKIMDomains = results
            .filter { $0.method == "dkim" && $0.result == "fail" }
            .compactMap(\.domain).map(organizationDomain)
        e.dmarcResult = results.first { $0.method == "dmarc" }?.result
        if let spf = results.first(where: { $0.method == "spf" }) {
            e.spfResult = spf.result
            e.spfDomain = spf.domain.map(organizationDomain)
        }
        // Every DKIM-Signature's d=, in file order. The sender's own claim.
        e.claimedDKIMDomains = lines.filter { $0.name == "dkim-signature" }
            .compactMap { tagValue("d", in: $0.value) }
            .map(organizationDomain)

        // Arrival: the first (newest) Received header's timestamp, else Date.
        if let received = first("received"), let semi = received.lastIndex(of: ";") {
            e.arrivalDate = String(received[received.index(after: semi)...])
                .trimmingCharacters(in: .whitespaces)
        }
        if e.arrivalDate == nil { e.arrivalDate = first("date") }

        e.espName = espName(lines: lines,
                            dkimDomains: e.verifiedDKIMDomains + e.claimedDKIMDomains)
        return dedup(e)
    }

    /// Collapse repeats while preserving order, and drop claimed domains that
    /// already have a verdict — a domain must not appear twice at two trust
    /// levels. Precedence: verified beats failed beats merely claimed.
    private static func dedup(_ e: Evidence) -> Evidence {
        var out = e
        out.verifiedDKIMDomains = orderedUnique(e.verifiedDKIMDomains)
        // A domain that passed on one signature and failed on another is
        // authentic — the sender legitimately signs with several keys and one
        // was mangled in transit. Pass wins. (DKIM-vs-DKIM only: an SPF pass on
        // the same domain must NOT erase a true dkim=fail from the evidence —
        // the report text quotes both facts; contact-level precedence is the
        // contacts function's address dedup.)
        let verified = Set(out.verifiedDKIMDomains)
        out.failedDKIMDomains = orderedUnique(e.failedDKIMDomains).filter { !verified.contains($0) }
        let judged = verified.union(out.failedDKIMDomains)
        out.claimedDKIMDomains = orderedUnique(e.claimedDKIMDomains).filter { !judged.contains($0) }
        return out
    }

    private static func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    // MARK: - Contacts

    /// The abuse desks worth offering — and ONLY those worth offering
    /// (owner's simplification, 2026-08-03: a seamless verb, not a forensics
    /// puzzle). A contact must rest on one of two things:
    ///
    ///   1. Evidence the user's own MX VERIFIED — a `dkim=pass` signer or an
    ///      `spf=pass` envelope domain. RFC 2142 `abuse@<domain>` then reaches
    ///      the party that really sent it.
    ///   2. The curated `ProviderDirectory` — the message moved through a
    ///      known provider's infrastructure (a Microsoft 365 tenant, an ESP),
    ///      whose PARENT runs a staffed abuse desk that can act on its
    ///      customer regardless of what the customer spoofed. Directory
    ///      contacts from unverified evidence are offered UNCHECKED.
    ///
    /// A sender-written claim that verifies nothing and maps to no provider is
    /// the "everything here is spoofed" case: no contact at all — and an empty
    /// result is the signal `AbuseReportEngine.reportability` uses to GREY the
    /// Report Spam… verb, because offering a report with nowhere real to go
    /// teaches the user the button does nothing.
    ///
    /// `ownDomains` (the user's own account domains) are excluded — a report
    /// must never be aimed at the user's own abuse desk, which is where a
    /// `Return-Path` rewritten by their own forwarder would otherwise send it.
    static func abuseContacts(_ e: Evidence, ownDomains: Set<String>) -> [Contact] {
        var out: [Contact] = []
        var seenAddresses = Set<String>()
        let own = Set(ownDomains.map { organizationDomain($0.lowercased()) })

        func add(_ domain: String, trust: Trust, evidence note: String) {
            guard !domain.isEmpty, !own.contains(domain) else { return }
            if let provider = ProviderDirectory.provider(for: domain) {
                // Dedup by RESOLVED address: two throwaway tenants collapse to
                // one row for the parent. First (strongest) evidence wins.
                guard seenAddresses.insert(provider.abuseAddress).inserted else { return }
                out.append(Contact(address: provider.abuseAddress, domain: domain,
                                   reason: "\(provider.name) hosts the sender (\(domain)) — \(note)",
                                   trust: trust))
            } else if trust == .verified {
                guard seenAddresses.insert("abuse@\(domain)").inserted else { return }
                out.append(Contact(address: "abuse@\(domain)", domain: domain,
                                   reason: note, trust: trust))
            }
            // Unverified AND unmapped: spoofable noise, never a recipient.
        }

        for d in e.verifiedDKIMDomains {
            add(d, trust: .verified, evidence: "DKIM-signed by \(d), verified by your mail server")
        }
        if e.spfResult == "pass", let d = e.spfDomain {
            add(d, trust: .verified, evidence: "envelope sender \(d), verified by your mail server (SPF)")
        }
        for d in e.failedDKIMDomains {
            add(d, trust: .unverified, evidence: "claims a DKIM signature from \(d) (didn't verify)")
        }
        for d in e.claimedDKIMDomains {
            add(d, trust: .unverified, evidence: "claims a DKIM signature from \(d) (unchecked)")
        }
        if let d = e.returnPathDomain {
            add(d, trust: .unverified, evidence: "envelope sender domain (unverified)")
        }
        return out
    }

    // MARK: - Parsing helpers

    /// Every method verdict in an `Authentication-Results` header.
    ///
    /// The header is a semicolon-separated list of method results, each with its
    /// own properties: `dkim=pass header.d=example.com header.s=s1`. Each clause
    /// is read INDEPENDENTLY and a domain is taken only from its own clause —
    /// scanning the whole header for `header.d=` would happily attribute a
    /// failing signature's domain to a passing result.
    ///
    /// The first field (the authserv-id, e.g. `mx.example.com;`) carries no
    /// `method=result` and is skipped naturally.
    static func parseAuthenticationResults(_ header: String) -> [AuthResult] {
        var out: [AuthResult] = []
        for clause in authResultClauses(header) {
            // .whitespacesAndNewlines, not .whitespaces: a caller handing this a
            // still-folded header value would otherwise leave a newline glued to
            // the method name and silently drop the whole clause.
            let text = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let equals = text.firstIndex(of: "=") else { continue }
            let method = text[..<equals].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard interestingMethods.contains(method) else { continue }
            let result = text[text.index(after: equals)...]
                .prefix(while: { !$0.isWhitespace && $0 != "(" })
                .lowercased()
            guard !result.isEmpty else { continue }
            // Which domain the verdict is ABOUT differs per method. DKIM names
            // its signer (`header.d`). SPF names the envelope sender it checked
            // (`smtp.mailfrom`) — with `pass`, real evidence the mail came
            // through that domain's infrastructure. DMARC's `header.from` is
            // the (freely forgeable) From domain and never contributes one.
            let domain: String?
            switch method {
            case "dkim":
                domain = tagValue("header.d", in: text)
            case "spf":
                let mailfrom = tagValue("smtp.mailfrom", in: text) ?? tagValue("smtp.helo", in: text)
                domain = mailfrom.flatMap { v in
                    v.contains("@") ? v.split(separator: "@").last.map(String.init) : v
                }
            default:
                domain = nil
            }
            out.append(AuthResult(method: method, result: result, domain: domain))
        }
        return out
    }

    /// Verdicts worth reading. Deliberately narrow — an unknown method's
    /// vocabulary is unknown, and guessing at it is how a `pass` gets invented.
    private static let interestingMethods: Set<String> = ["dkim", "spf", "dmarc"]

    /// Split an `Authentication-Results` header into its method clauses.
    ///
    /// A naive `split(separator: ";")` is WRONG and silently loses verdicts —
    /// field find 2026-08-03. RFC 8601 permits CFWS comments and quoted strings
    /// inside a clause, and OpenDKIM writes exactly that:
    ///
    ///     dkim=fail reason="key not found in DNS" (0-bit key; unprotected) header.d=x.example
    ///
    /// The `;` inside `(0-bit key; unprotected)` tore that clause in two, so
    /// `dkim=fail` lost its `header.d` and the verdict was dropped entirely —
    /// on Matt's own mail server's output, i.e. on essentially all of his mail.
    /// Only a top-level `;` — outside parentheses and outside quotes — separates.
    static func authResultClauses(_ header: String) -> [String] {
        var clauses: [String] = []
        var current = ""
        var depth = 0
        var inQuotes = false
        var escaped = false
        for c in header {
            if escaped { current.append(c); escaped = false; continue }
            switch c {
            case "\\" where inQuotes: current.append(c); escaped = true
            case "\"": inQuotes.toggle(); current.append(c)
            case "(" where !inQuotes: depth += 1; current.append(c)
            case ")" where !inQuotes: depth = max(0, depth - 1); current.append(c)
            case ";" where !inQuotes && depth == 0:
                clauses.append(current); current = ""
            default: current.append(c)
            }
        }
        clauses.append(current)
        return clauses.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The `Authentication-Results` headers that may be trusted, given every
    /// A-R header in FILE ORDER: the CONTIGUOUS prefix run sharing the first
    /// header's authserv-id.
    ///
    /// Why contiguous, not "any header with a matching id": a spammer can
    /// pre-write `Authentication-Results: <our-id>; dkim=pass header.d=X`
    /// before sending. Our MX prepends its own headers ABOVE everything it
    /// received, so its genuine block is necessarily the topmost run — and a
    /// header bearing our id but sitting after a FOREIGN id can only be
    /// forged. Matching on id alone would have trusted it (the hole in the
    /// first cut of this rule). The residual case — a forged same-id header
    /// immediately below our genuine block — is what RFC 8601 §5's
    /// strip-on-ingress exists for, and the review sheet remains the last
    /// human check before anything sends.
    static func trustedAuthResults(_ headersInFileOrder: [String]) -> [String] {
        guard let trustedID = headersInFileOrder.first.flatMap(authservID) else { return [] }
        var out: [String] = []
        for header in headersInFileOrder {
            guard authservID(header) == trustedID else { break }
            out.append(header)
        }
        return out
    }

    /// The authserv-id of an `Authentication-Results` header — the identity of
    /// the server that made the assertions (RFC 8601 §2.2), i.e. everything
    /// before the first `;`, minus an optional trailing version number.
    ///
    /// This is what decides trust: a header is ours only if it sits in the
    /// contiguous run of headers bearing the id our own MX stamped
    /// (`trustedAuthResults`).
    static func authservID(_ header: String) -> String? {
        // Through the same comment/quote-aware splitter — an authserv-id may
        // itself carry a CFWS comment containing a semicolon.
        let field = authResultClauses(header).first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        // `box.example.net 1` → `box.example.net` (the optional version token).
        let id = field.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return id.isEmpty ? nil : id.lowercased()
    }

    /// The value of a `name=value` tag inside a structured header, unquoted.
    /// Whitespace- or semicolon-delimited, matched on a tag boundary so `d=`
    /// never matches the `d` inside `header.d=` (or `bh=`).
    static func tagValue(_ name: String, in text: String) -> String? {
        let lower = text.lowercased()
        let needle = name.lowercased() + "="
        var search = lower.startIndex
        while let r = lower.range(of: needle, range: search..<lower.endIndex) {
            let precededByBoundary = r.lowerBound == lower.startIndex
                || !isTagNameCharacter(lower[lower.index(before: r.lowerBound)])
            if precededByBoundary {
                let raw = text[r.upperBound...]
                    .prefix(while: { !$0.isWhitespace && $0 != ";" && $0 != "," })
                let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    .lowercased()
                return value.isEmpty ? nil : value
            }
            search = r.upperBound
        }
        return nil
    }

    private static func isTagNameCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "." || c == "-" || c == "_"
    }

    /// The domain part of an address, lowercased. Nil when there isn't one.
    static func domain(ofAddress address: String) -> String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let d = address[address.index(after: at)...]
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>[] \t"))
            .lowercased()
        return d.isEmpty ? nil : d
    }

    /// Reduce a hostname to the domain an abuse desk actually reads:
    /// `em1234.marketing.example.com` → `example.com`.
    ///
    /// A two-label reduction, widened to three for the multi-part public suffixes
    /// in `multiPartSuffixes`. This is deliberately NOT the full Public Suffix
    /// List: the PSL is a large, churning dataset, and the failure mode here is
    /// mild and visible — an over-long domain yields an `abuse@` that bounces, and
    /// the user sees the address in the sheet before anything is sent.
    static func organizationDomain(_ host: String) -> String {
        let labels = host.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .split(separator: ".")
            .map(String.init)
        guard labels.count > 2 else { return labels.joined(separator: ".") }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        let width = multiPartSuffixes.contains(lastTwo) ? 3 : 2
        return labels.suffix(width).joined(separator: ".")
    }

    /// Two-label public suffixes common enough to matter in mail. Under-covering
    /// costs an `abuse@` one label too short; over-covering costs one too long.
    ///
    /// `onmicrosoft.com` earns its place from the field (2026-08-02): throwaway
    /// Microsoft 365 tenants are a heavy spam source, and reducing
    /// `xulmsyporg.onmicrosoft.com` to `onmicrosoft.com` loses the only part
    /// that identifies WHICH tenant to complain about.
    private static let multiPartSuffixes: Set<String> = [
        "onmicrosoft.com",
        "co.uk", "org.uk", "me.uk", "ltd.uk", "plc.uk", "net.uk", "sch.uk", "ac.uk", "gov.uk",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "id.au",
        "co.nz", "net.nz", "org.nz", "govt.nz", "ac.nz",
        "co.za", "org.za", "net.za", "web.za",
        "com.br", "net.br", "org.br", "gov.br",
        "co.jp", "or.jp", "ne.jp", "ac.jp", "go.jp",
        "co.kr", "or.kr", "ne.kr",
        "com.cn", "net.cn", "org.cn", "gov.cn",
        "com.mx", "com.ar", "com.co", "com.pe", "com.tr", "com.tw", "com.hk", "com.sg",
        "co.in", "net.in", "org.in", "co.il", "co.id", "co.th", "com.my", "com.ph",
        "com.ua", "com.pl", "com.es", "com.pt", "com.gr", "com.ru",
    ]

    // MARK: - ESP identification

    /// A recognized sending platform, for the sheet's "sent through …" line.
    /// Matched on the DKIM signing domain first (`sendgrid.net` is definitive)
    /// via the same `ProviderDirectory` the contacts use — ONE table, so the
    /// name shown and the desk reported can't drift apart — then on the vendor
    /// header prefixes a human's MUA never emits (the fingerprints
    /// `SenderScreener.espHeaderPrefixes` screens on).
    static func espName(lines: [(name: String, value: String)], dkimDomains: [String]) -> String? {
        for domain in dkimDomains {
            if let name = ProviderDirectory.provider(for: domain)?.name { return name }
        }
        for (name, _) in lines {
            if let hit = espHeaderPrefixes.first(where: { name.hasPrefix($0.key) }) { return hit.value }
        }
        return nil
    }

    private static let espHeaderPrefixes: [String: String] = [
        "x-mailchimp": "Mailchimp", "x-mc-": "Mailchimp", "x-mandrill": "Mandrill",
        "x-sg-": "SendGrid", "x-sendgrid": "SendGrid", "x-mailgun": "Mailgun",
        "x-ses-": "Amazon SES", "x-postmark": "Postmark", "x-pm-": "Postmark",
        "x-msys-": "SparkPost", "x-sib-": "Brevo", "x-cio-": "Customer.io",
        "x-hs-": "HubSpot", "x-cm-": "Campaign Monitor", "x-ctct-": "Constant Contact",
        "x-klaviyo": "Klaviyo",
    ]
}
