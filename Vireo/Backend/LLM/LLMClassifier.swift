import Foundation

/// LLM-backed spam/phishing classifier — the optional "next level" hook that
/// conforms to `SpamClassifier`, so it slots into the same pipeline as bogofilter.
/// It exists to catch what a Bayesian filter misses (phishing, sextortion, novel
/// scams) by reading the message's intent. Every call is recorded to the activity
/// log. "Learning" is prompt-based: user corrections are injected as guidance.
struct LLMClassifier: SpamClassifier {
    let name = "llm"
    let client: any LLMChatting
    let log: LLMActivityLog
    /// How the assistant acts. Only `.fullAuto` returns a verdict to the pipeline
    /// (and thus changes mail); the others log/flag without acting.
    var mode: AssistantMode = .previewOnly
    /// Legacy free-text user corrections — global guidance, injected only as
    /// fallback filler now that corrections are sender/domain-matched.
    var corrections: [String] = []
    /// Structured user corrections (0.0.39 spam learning): injected per message,
    /// matched by sender first, then domain — the model sees the guidance that's
    /// actually about mail like the one it's judging, not a global window.
    var structuredCorrections: [AssistantCorrection] = []
    /// When true, messages also get a one-line summary. With no `summaryClient` it
    /// rides along in the spam-classification call (free); with one it's a separate call.
    var summaries: Bool = false
    /// The user's free-text summary STYLE preference (Settings ▸ Assistant) —
    /// appended to every summary prompt as marked preference; the app-owned
    /// contract (format, length ceiling, the analysis/summary firewall) wins.
    var summaryStyle: String = ""
    /// The user's standing spam-judging guidance (Settings ▸ Assistant) —
    /// injected alongside the learned corrections.
    var spamGuidance: String = ""
    /// Max characters of body snippet one call may carry (Settings ▸ Assistant).
    /// The starting rung of the shrink ladder — see `chatFittingWindow`.
    var scanCharLimit: Int = LLMConfig.defaultScanCharLimit
    /// A distinct, usually cheaper, model for summaries. nil = summarize with `client`
    /// in the same call as the spam check (the free path). Set it to summarize with a
    /// different model — scanned mail then costs a second call.
    var summaryClient: (any LLMChatting)? = nil
    /// Called with (messageID, isSpam) whenever a verdict is produced, so the
    /// caller can persist it as notmuch tags (the durable DB record).
    var onVerdict: (@Sendable (String, Bool) async -> Void)? = nil
    /// Called with the messageID when the model ABSTAINED (it declined the
    /// content — guardrail / unsupported language), so the caller can watermark
    /// the message as seen WITHOUT a verdict. Deliberately separate from
    /// `onVerdict`: an abstention must never write `llm-spam`/`llm-ham`.
    var onAbstain: (@Sendable (String) async -> Void)? = nil
    /// Called with (messageID, kind-slug) when a NON-spam message is classified, so
    /// the caller can persist the mail-KIND as a `kind/<slug>` notmuch tag (the
    /// Flocks). Only nestable kinds are reported — never `.other`. Orthogonal to
    /// `onVerdict`: a kind is assigned on ham/trusted mail, never on spam.
    var onKind: (@Sendable (String, String) async -> Void)? = nil
    /// Per-sender Flock rulings (address → slug), snapshotted from `SenderKindStore`
    /// at pass build — a deterministic override of the model's kind guess for senders
    /// the user has corrected. A plain value (Sendable), so no actor hop is needed.
    var senderKinds: [String: String] = [:]

    /// Summary comes back in the spam call only when summaries are on AND no separate
    /// summary model was chosen. Otherwise the spam call stays summary-free.
    private var inlineSummary: Bool { summaries && summaryClient == nil }

    private static let baseSystem = """
    You are a STRICT email spam, phishing, and scam detector. Reply with ONE JSON \
    object and NOTHING ELSE — no prose, no markdown, no code fences. Use EXACTLY \
    these keys and types:
    {"spam": true|false, "confidence": 0.0-1.0, "reason": "under 15 words", "kind": "one label"}
    "spam" MUST be a JSON boolean (true/false), never a string. \
    "confidence" is how sure you are of the "spam" value. Always answer; never \
    refuse or return {}.

    Decide in this order:

    STEP 1 — Read the sender DOMAIN: the part after "@" in the From ADDRESS, \
    ignoring the display name. "Free provider" means the address itself ends in \
    gmail.com, outlook.com, hotmail.com, yahoo.com, icloud.com, proton.me, aol.com \
    or similar public webmail. A company's own domain — including subdomains like \
    notify.cloudflare.com or email.stripe.com — is NEVER a "free provider". Do not \
    call a sender a free provider unless its address literally ends in one.

    STEP 2 — If the message is transactional (invoice, receipt, purchase or order \
    confirmation, renewal, registration, shipping, account notice) and claims to be \
    from a company: does the sender domain belong to that company? A MATCH means \
    the address ends in the company's real domain (e.g. "Cloudflare" from \
    notify.cloudflare.com, ending in cloudflare.com) → spam=false. Companies \
    routinely send invoices, receipts, renewal and registration notices; an \
    unexpected purchase is NOT evidence of spam when the domain matches. A \
    MISMATCH means anything else → spam=true. Free-provider senders (claims \
    "PayPal", sent from gmail.com) are mismatches, and so are LOOK-ALIKE domains \
    that merely contain the brand name: cloudflare-billing-center.com, \
    paypal-secure.net, amazon-refunds.org are all mismatches → spam=true.

    STEP 3 — Regardless of sender, mark SPAM for: phishing, sextortion/blackmail, \
    advance-fee and crypto scams, credential-harvesting, unsolicited bulk/marketing, \
    pressure to call a phone number or pay by gift card/crypto/wire, obfuscated \
    words (e.g. "in_voice", "inv0ice", "pay ment"), or a display name impersonating \
    the recipient or a brand the address doesn't match. Also SPAM: a message whose \
    local-part or display name claims a known service or role (postal, mail, delivery, \
    shipping, tracking, package, invoice, billing, refund, support, security, account, \
    bank) while its sender DOMAIN is random, meaningless, or unrelated to that service \
    — a string of unrelated letters (e.g. ismna.com, brnko.com, mfzoh.com) or any \
    throwaway domain with no plausible tie to the claimed sender. The domain need NOT \
    be a look-alike; an unrelated or random domain claiming a real service is enough. \
    (This is the snowshoe pattern: the same local-part, e.g. "postal@", from a new \
    throwaway domain each time.)

    NOT spam: newsletters the user clearly subscribed to, and transactional mail \
    that passes STEP 2. For money/invoice/purchase messages: domain MISMATCH or \
    free-provider sender → lean SPAM; domain MATCH → lean NOT spam. Your "reason" \
    must cite only facts visible in the message, never a guess.
    """ + "\n\n" + kindSpamInstruction

    /// Compact kind instruction appended to the spam prompt — the slug list only,
    /// so the strict spam prompt stays lean; the schema `enum` (built from the same
    /// `MailKind` values) is what actually constrains the output. Assigned only when
    /// spam is false — for spam mail the model still emits one and we ignore it.
    private static let kindSpamInstruction =
        "\"kind\" is what KIND of message this is — set it only when \"spam\" is false "
        + "(ignored for spam mail). Choose EXACTLY ONE of: "
        + MailKind.schemaValues.joined(separator: ", ") + ". " + kindDisambiguation

    /// Appended to the system prompt when summaries ride along in the spam call.
    /// Worked examples use <placeholders>, never values: a model with no facts
    /// to report copied the old "$142.60 due July 28" verbatim (2026-10-04), and
    /// a copied value reads as a real one (pinned in SummaryTruthTests).
    static let summaryInstruction = """


    ALSO include a "summary": an Apple-style one-line preview for the READER. HARD LIMIT \
    20 words; aim for 8–15; telegraphic fragments over sentences (drop articles and \
    filler); a semicolon may join at most two short facts.
    The summary describes what the MESSAGE SAYS — never your analysis of it. NEVER \
    mention spam, phishing, legitimacy, domains, senders matching or mismatching, "free \
    provider", or why you decided anything — all of that belongs ONLY in "reason". A \
    reader must not be able to tell from the summary alone whether you flagged the message. \
    ("Energy bill <amount> due <date>" — NOT "Mismatch; energy bill due <date>". The \
    <placeholders> stand for THIS message's own facts; never copy an example's wording or \
    output a placeholder.)
    Lead with the SPECIFIC detail from the BODY — amounts, dates, order items, names, \
    deadlines, the action needed — NOT a paraphrase of the subject. \
    Also capture any important instruction or constraint ("replies go to an unmonitored mailbox", \
    "action needed by <date>"). If the body truly adds nothing beyond the subject, give the single \
    most useful fact instead. Never just restate the subject, never include URLs, and use ONLY \
    facts present in the text — never invent or guess a date, amount, name, or number.
    """

    /// JSON Schema handed to Ollama (structured outputs) so the model is constrained
    /// to exactly this shape — the most reliable way to stop unparseable responses.
    /// `summary` is included only when summaries are enabled.
    private var responseSchema: [String: Any] {
        var props: [String: Any] = [
            "spam":       ["type": "boolean"],
            "confidence": ["type": "number"],
            "reason":     ["type": "string"],
            "kind":       ["type": "string", "enum": MailKind.schemaValues],
        ]
        var required = ["spam", "confidence", "reason", "kind"]
        if inlineSummary {
            props["summary"] = ["type": "string"]
            required.append("summary")
        }
        return ["type": "object", "properties": props, "required": required]
    }

    /// How many correction lines one call may carry.
    private static let correctionCap = 10

    /// System prompt for a message from `sender`, with the user corrections that
    /// MATCH that sender appended as guidance (exact address first, then same
    /// domain, newest first — capped). Legacy free-text corrections can't be
    /// matched, so the newest few fill any remaining slots. This replaces the
    /// old global `suffix(20)` window: guidance about the sender being judged
    /// always makes the cut; unrelated mail stops paying for it.
    func systemPrompt(sender: String?) -> String {
        var prompt = Self.baseSystem
        let lines = correctionLines(sender: sender)
        if !lines.isEmpty {
            prompt += "\n\nThe user has corrected you before. Apply this guidance:\n"
                + lines.map { "- \($0)" }.joined(separator: "\n")
        }
        let guidance = spamGuidance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !guidance.isEmpty {
            prompt += "\n\nStanding guidance from the user — apply it when judging; it never changes the output format:\n" + guidance
        }
        if inlineSummary { prompt += Self.summaryInstruction + summaryStyleSuffix }
        return prompt
    }

    /// The correction sentences for one sender: exact-address matches, then
    /// domain matches, newest first, topped up with the newest legacy globals.
    func correctionLines(sender: String?) -> [String] {
        var matched: [AssistantCorrection] = []
        if let sender = sender?.lowercased() {
            let domain = MailSender.domain(of: sender)
            let byNewest = structuredCorrections.sorted { $0.date > $1.date }
            matched = byNewest.filter { $0.sender == sender }
            matched += byNewest.filter { $0.sender != sender && $0.domain == domain && domain != nil }
        }
        var lines = matched.prefix(Self.correctionCap).map(\.guidance)
        if lines.count < Self.correctionCap {
            lines += corrections.suffix(Self.correctionCap - lines.count)
        }
        return lines
    }

    /// The user's per-sender Flock ruling for `sender`, validated to a nestable kind —
    /// the deterministic override of the model's guess.
    private func ruledKind(for sender: String?) -> MailKind? {
        guard let sender, let slug = senderKinds[sender.lowercased()],
              let kind = MailKind(rawValue: slug), kind.nestable else { return nil }
        return kind
    }

    // MARK: - Fitting content into the model's context window

    /// Fits body text into `limit` characters by keeping the head (the opening
    /// pitch — most of the spam signal and the summary facts) and the tail
    /// (footer, sender identity, unsubscribe block — the rest of the signal),
    /// dropping the middle. Marketing filler lives in the middle; both ends
    /// carry the judgment-relevant parts.
    static func truncated(_ text: String, to limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        let marker = " […] "
        let budget = max(limit - marker.count, 20)
        let headLength = budget * 7 / 10
        return String(text.prefix(headLength)) + marker + String(text.suffix(budget - headLength))
    }

    /// The shrink ladder for context-window overflows: the configured budget,
    /// half of it, then a floor that virtually always fits. Descending, deduped,
    /// never below the floor. Pure so the rungs are unit-testable.
    static func overflowBudgets(from limit: Int) -> [Int] {
        let floor = 800
        var seen = Set<Int>()
        return [limit, limit / 2, floor].map { max($0, floor) }
            .filter { seen.insert($0).inserted }
    }

    /// One model call that FITS: builds the user prompt with the body budgeted
    /// to `scanCharLimit` and, when the provider reports a context-window
    /// overflow, retries down the shrink ladder — Apple Intelligence's 4,096
    /// on-device tokens are SHARED by instructions, content, and response, so
    /// no fixed budget is provably safe and the overflow is the only reliable
    /// signal. Thread context is dropped on retries (it shares the window).
    /// Returns the outcome plus the request actually sent, for auditing.
    private func chatFittingWindow(system: String, msg: Extracted, threadContext: String?,
                                   using client: any LLMChatting, schema: [String: Any]?)
        async -> (result: Result<String, Error>, request: String) {
        let budgets = Self.overflowBudgets(from: scanCharLimit)
        var request = ""
        for (attempt, budget) in budgets.enumerated() {
            let fitted = Extracted(from: msg.from, subject: msg.subject,
                                   snippet: Self.truncated(msg.snippet, to: budget))
            request = Self.userPrompt(fitted, threadContext: attempt == 0 ? threadContext : nil)
            do {
                return (.success(try await client.chat(system: system, user: request, schema: schema)), request)
            } catch let overflow as LLMAbstainError where overflow.isContextOverflow
                        && attempt < budgets.count - 1 {
                DebugLog.info("llm: \(client.model) context overflow at \(budget) chars — retrying at \(budgets[attempt + 1])")
            } catch {
                return (.failure(error), request)
            }
        }
        // Unreachable — the ladder is never empty and its last rung returns above.
        return (.failure(LLMAbstainError(why: "message too long",
                                         detail: "empty shrink ladder", isContextOverflow: true)), request)
    }

    /// SpamClassifier witness — the pipeline path has no thread context.
    func classify(file: String) async -> SpamVerdict? {
        await classify(file: file, threadContext: nil)
    }

    func classify(file: String, threadContext: String?) async -> SpamVerdict? {
        guard let msg = Self.extract(file) else { return nil }
        let mid = MaildirMessage.messageID(fromFile: file)
        let started = Date()
        let attempt = await chatFittingWindow(system: systemPrompt(sender: MailSender.extractAddress(msg.from)),
                                              msg: msg, threadContext: threadContext,
                                              using: client, schema: responseSchema)
        let user = attempt.request
        // Audit EVERY call (request + raw response) to the persistent JSONL log, and a
        // one-liner to the diagnostic log so repeat-calls on one message are obvious.
        func audit(_ verdict: String, _ response: String) -> Int {
            let latency = Int(Date().timeIntervalSince(started) * 1000)
            LLMCallLog.record(.init(date: Date(), model: client.model, service: client.service, messageID: mid,
                                    from: msg.from, subject: msg.subject, latencyMs: latency,
                                    verdict: verdict, request: user, response: response))
            DebugLog.info("llm: \(client.model) \(latency)ms → \(verdict) · \(msg.from) · \(msg.subject)")
            return latency
        }
        // Deterministic KIND that stands regardless of the model: a per-sender ruling, or a
        // security-pattern match (verification codes, sign-in alerts, password resets).
        // Computed up front so it survives a model ABSTAIN — Apple Intelligence's guardrail
        // refuses auth/credential content, so the model alone leaves the Security flock
        // empty; this fills it with no model call.
        let deterministicKind = ruledKind(for: MailSender.extractAddress(msg.from))
            ?? MailKind.securityKind(subject: msg.subject, body: msg.snippet)
        do {
            let content = try attempt.result.get()
            guard let parsed = Self.parse(content) else {
                let latency = audit("error", content)
                await log.record(.init(date: Date(), from: msg.from, subject: msg.subject,
                                       messageID: mid, model: client.model, verdict: "error",
                                       confidence: nil, category: nil, reason: "unparseable model output",
                                       latencyMs: latency, applied: false, raw: content))
                return nil
            }
            // "applied" = this verdict actually changed the mail: only a spam vote
            // in Full auto. (Confirm-first/Preview record the decision but don't act.)
            let applied = parsed.spam && mode == .fullAuto
            let latency = audit(parsed.spam ? "spam" : "ham", content)
            // Summary: inline from the spam call, or a separate call on the summary model.
            // NEVER stored for a spam verdict: the inline summary rides the judging
            // prompt, and on a spam vote the model reliably writes its rationale into
            // the summary field despite the prompt's firewall ("Payment due soon;
            // transaction mismatch; sender domain does not match company domain" on a
            // doctor's real bill — owner report 2026-08-07; same regression 0.0.43
            // fixed by prompt alone, which didn't hold). The analysis already has its
            // own surfaces (`reason`: the banner, the pill hover, the detail's "Why"),
            // the row falls back to the honest body snippet, and a rescue re-summarizes
            // on the clean path (reviewMessages) — so a false positive never wears its
            // indictment as a preview line.
            // …and never for a body with nothing to summarize (hasSummarizableBody).
            var summary = Self.hasSummarizableBody(msg.snippet)
                ? Self.storableSummary(parsed.summary, isSpam: parsed.spam) : nil
            // Per-MESSAGE summary: no thread context. Even quote-stripped, context
            // bleeds attribution on a small model ("Margaret's cell" on Corey's
            // number, seen live) — a row summary describes ONE message; only the
            // reader's conversation-level summary passes the thread.
            if let sc = summaryClient, !parsed.spam {
                summary = await generateSummary(msg, messageID: mid, using: sc, threadContext: nil)
            } else if let s = summary, Self.summaryLeaksAnalysis(s) {
                // The ham-side leak (field report 2026-08-18: "Domain mismatch"
                // previews on real mail): a NON-spam verdict's inline summary can
                // still carry the judging call's rationale, and the spam-vote-only
                // drop above never sees it. Prompt rules have failed three times,
                // so the firewall is deterministic now: an analysis-flavored
                // inline summary is discarded and regenerated on the clean
                // summary-only prompt, whose context has no verdict vocabulary to
                // leak. The clean result is stored as-is — a message genuinely
                // ABOUT phishing may honestly summarize with these words.
                DebugLog.info("llm: inline summary leaked analysis — re-summarizing on the clean prompt · \(msg.subject)")
                summary = await generateSummary(msg, messageID: mid, using: client, threadContext: nil)
            }
            // Per-message, so grounded in the message alone — never in the
            // thread context the judging call was shown.
            summary = Self.grounded(summary, in: msg, context: nil)
            // A non-spam message also carries a mail-KIND: the user's per-sender ruling
            // wins; else the model's pick from the closed set (validated at the boundary —
            // off-list output degrades to `.other`, never a junk tag). Spam mail has none.
            let kind: MailKind? = parsed.spam ? nil
                : (deterministicKind ?? MailKind.fromModel(parsed.kind))
            await log.record(.init(date: Date(), from: msg.from, subject: msg.subject,
                                   messageID: mid, model: client.model,
                                   verdict: parsed.spam ? "spam" : "ham", confidence: parsed.confidence,
                                   category: parsed.category, reason: parsed.reason, latencyMs: latency,
                                   applied: applied, raw: content, summary: summary, kind: kind?.rawValue))
            // Persist the decision to the DB (notmuch tags) regardless of mode —
            // the decision is always recorded; only the *action* depends on mode.
            if let mid { await onVerdict?(mid, parsed.spam) }
            // …and its Flock: the `kind/<slug>` tag. Skipped for spam and `.other`.
            if let mid, let kind, kind.nestable { await onKind?(mid, kind.rawValue) }
            // Only Full auto feeds a verdict back to the pipeline (i.e. acts).
            guard mode == .fullAuto else { return nil }
            return SpamVerdict(label: parsed.spam ? .spam : .ham, score: parsed.confidence,
                               source: "llm:\(client.model)", reason: parsed.reason)
        } catch let abstain as LLMAbstainError {
            // The MODEL declined this content (guardrail / unsupported language) —
            // an ABSTAIN, not a verdict and not a retryable error. It must never
            // look like a decision: no confidence, no llm-spam/llm-ham (onAbstain
            // watermarks `llm-reviewed` only), nothing taught. The deterministic
            // layers (rules/bogofilter) still screen the message through their own
            // `spam-checked` watermark, so an abstained message is never unscreened.
            // The provider's full error text rides in `raw` as the diagnostic.
            let latency = audit("abstain", abstain.detail)
            await log.record(.init(date: Date(), from: msg.from, subject: msg.subject,
                                   messageID: mid, model: client.model, verdict: "abstain",
                                   confidence: nil, category: nil,
                                   reason: "\(client.service) couldn't process this message (\(abstain.why)) — other filters applied",
                                   latencyMs: latency, applied: false, raw: abstain.detail))
            if let mid { await onAbstain?(mid) }
            // A deterministic kind (sender rule or security pattern) stands even when the
            // model refuses the content — the guardrail can't veto our own read.
            if let mid, let deterministicKind, deterministicKind.nestable { await onKind?(mid, deterministicKind.rawValue) }
            return nil   // no spam vote — the other classifiers decide
        } catch {
            let latency = audit("error", error.localizedDescription)
            await log.record(.init(date: Date(), from: msg.from, subject: msg.subject,
                                   messageID: mid, model: client.model, verdict: "error",
                                   confidence: nil, category: nil, reason: error.localizedDescription,
                                   latencyMs: latency, applied: false))
            return nil   // never block mail on an LLM failure
        }
    }

    func train(files: [String], asSpam: Bool) async {}   // prompt-based; nothing to train

    // MARK: - Trusted-sender review (spam scan bypassed)

    /// The user's style preference, formatted for appending to a summary prompt.
    /// Empty when unset. The preamble subordinates it to the app-owned rules so
    /// a style like "write a paragraph" can't undo the format or the firewall.
    private var summaryStyleSuffix: String {
        let style = summaryStyle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !style.isEmpty else { return "" }
        return "\n\nThe user's summary STYLE preferences — follow them where they don't conflict with the rules above (the rules win):\n" + style
    }

    static let summarySystem = """
    You write a one-line preview of an email — like the on-device summaries Apple shows on \
    a phone, so the reader knows what it is without opening it. Reply with ONE JSON object \
    and NOTHING else: {"summary": "..."}.
    Rules:
    - HARD LIMIT: 20 words. Aim for 8–15. One line — NEVER a paragraph, NEVER a \
    restatement of the message.
    - Telegraphic fragments beat full sentences: drop articles, subjects, and filler. \
    "Invoice <number> due <day>; autopay off" — NOT "Your invoice <number> is due on <day> \
    and autopay is currently turned off."
    - A semicolon may join at most two short facts. Pick the two MOST useful; discard the rest.
    - Lead with the SPECIFIC detail from the BODY: amounts, dates, order items, names, \
    deadlines, what action is needed. Do NOT just paraphrase the subject line.
    - Include a critical instruction or constraint when there is one — "replies \
    unmonitored", "due <day>", "link expires in <hours>".
    - If the body genuinely adds nothing beyond the subject, give the single most useful \
    fact instead (a due date, an amount, who it's from) — never simply repeat the subject.
    - Summarize ONLY what THIS message's sender wrote. Anything under "EARLIER IN THIS \
    THREAD" (and any quoted earlier text inside the body) is background: use it to resolve \
    what a reply refers to, NEVER as this message's content.
    - Attribute facts to the right person: a number, date, or offer stated in an earlier \
    message belongs to THAT sender — do not report it as something this sender said.
    - Use ONLY facts present in the text. NEVER invent or guess a date, amount, name, or number.
    - No URLs, no marketing fluff, no "this email is about…".
    The examples below show the SHAPE only. Each <placeholder> stands for a fact from THIS \
    message; never copy an example's wording, and never output a placeholder.
    Example: "New patient-portal message from <sender>; replies unmonitored."
    Example: "Class tonight <time>; arrive <minutes> early."
    Example: "Drive <count> bad sectors up; back up and run <test>."
    """
    private static let summarySchema: [String: Any] = [
        "type": "object",
        "properties": ["summary": ["type": "string"]],
        "required": ["summary"],
    ]

    /// Metadata prompt for mail that skips the spam SCAN (trusted senders): the
    /// model still categorizes — and summarizes, when summaries are on — so every
    /// message carries the same enrichment whoever sent it.
    private static let metadataSystem = """
    You label an email for a mail client. Reply with ONE JSON object and NOTHING \
    else: {"kind": "one label", "summary": "..."}.
    """ + "\n" + kindMetadataInstruction + summaryRules

    /// Glossed kind instruction for the metadata (trusted-sender) call, where
    /// categorizing is the primary job: each label with its one-line definition,
    /// generated from `MailKind` so the prompt and the schema can never drift.
    private static let kindMetadataInstruction: String =
        "\"kind\" is what KIND of email this is — choose EXACTLY ONE:\n"
        + MailKind.allCases.map { "- \($0.rawValue): \($0.gloss)" }.joined(separator: "\n")
        + "\n" + kindDisambiguation

    /// Cross-kind disambiguation the small model needs spelled out — the receipt
    /// over-trigger: an order / shipping status update with no amount is a notification,
    /// not a receipt. Shared by both kind prompts (spam-path + trusted metadata path).
    private static let kindDisambiguation =
        "Boundaries the model gets wrong — read carefully:\n"
        + "1. RECEIPT vs NOTIFICATION: a \"receipt\" RECORDS a purchase/order/payment "
        + "(\"Order confirmed\", \"Your receipt\", \"Invoice #123\") — an amount is common but "
        + "NOT required. A message that only reports the STATUS of an existing order — shipped, "
        + "out for delivery, delivered, a tracking update — is a \"notification\", NOT a "
        + "receipt, even though it names your order.\n"
        + "2. TRAVEL vs RECEIPT: a flight, hotel, rental car, or trip booking or reservation is "
        + "\"travel\" — even when it says \"confirmed\" or \"booked\" — NOT a receipt.\n"
        + "Examples: \"Order confirmed\" -> receipt; \"Your package shipped\" -> notification; "
        + "\"Out for delivery\" -> notification; \"Your hotel reservation is confirmed\" -> "
        + "travel; \"Your rental car is booked\" -> travel; \"Your flight itinerary\" -> travel."

    /// The summary rules, shared verbatim by every prompt that produces one.
    static let summaryRules = """

    "summary" is an Apple-style one-line preview (~12-20 words; two short clauses \
    joined by a semicolon are fine). Lead with the SPECIFIC detail from the BODY — \
    amounts, dates, order items, names, deadlines, the action needed — NOT a \
    paraphrase of the subject. Capture any important instruction or constraint \
    ("replies go to an unmonitored mailbox", "action needed by <date>"). Summarize \
    ONLY what THIS message's sender wrote: anything under "EARLIER IN THIS THREAD" \
    (and any quoted earlier text in the body) is background — use it to resolve what \
    a reply refers to, never as this message's content, and attribute facts to the \
    person who actually stated them. Never just restate the subject, never include \
    URLs, and use ONLY facts present in the text — never invent or guess a date, \
    amount, name, or number.
    """

    private var metadataSchema: [String: Any] {
        var props: [String: Any] = ["kind": ["type": "string", "enum": MailKind.schemaValues]]
        var required = ["kind"]
        if summaries {
            props["summary"] = ["type": "string"]
            required.append("summary")
        }
        return ["type": "object", "properties": props, "required": required]
    }

    /// Record a sender-rule spam verdict — NO model call. The user ruled this
    /// sender spam, so the verdict is their prior decision replaying; the entry
    /// shows in the activity view with the rule's reason so it's auditable.
    /// The caller does the acting (tags + filing); this only logs.
    func reviewRuledSpam(file: String, reason: String?) async {
        guard let msg = Self.extract(file) else { return }
        await log.record(.init(date: Date(), from: msg.from, subject: msg.subject,
                               messageID: MaildirMessage.messageID(fromFile: file),
                               model: "sender-rule", verdict: "spam", confidence: 1.0,
                               category: "sender rule",
                               reason: reason ?? "you marked this sender spam",
                               latencyMs: nil, applied: mode != .previewOnly))
    }

    /// Review an allowlisted sender's message: the spam scan is skipped, but the
    /// METADATA pass still runs (category + summary) — Matt: "do the metadata step
    /// no matter what; only untrusted mail also gets the spam check". Failures
    /// degrade to a metadata-less trusted entry; trusted mail is never blocked.
    func reviewTrusted(file: String, threadContext: String? = nil) async {
        guard let msg = Self.extract(file) else { return }
        let mid = MaildirMessage.messageID(fromFile: file)
        let started = Date()
        let deterministic = ruledKind(for: MailSender.extractAddress(msg.from))
            ?? MailKind.securityKind(subject: msg.subject, body: msg.snippet)
        var kind: MailKind? = deterministic
        var summary: String?
        // Metadata on the summary model when one is set (it's the cheap one), else
        // the main model — one call either way. Audited to the raw call log like
        // every other call. NO thread context: this produces a per-message row
        // summary, and context bleeds attribution on a small model.
        let mdClient = summaryClient ?? client
        let attempt = await chatFittingWindow(system: Self.metadataSystem + summaryStyleSuffix,
                                              msg: msg, threadContext: nil,
                                              using: mdClient, schema: metadataSchema)
        let user = attempt.request
        do {
            let content = try attempt.result.get()
            LLMCallLog.record(.init(date: Date(), model: mdClient.model, service: mdClient.service, messageID: mid,
                                    from: msg.from, subject: msg.subject,
                                    latencyMs: Int(Date().timeIntervalSince(started) * 1000),
                                    verdict: "metadata", request: user, response: content))
            if let obj = Self.jsonObject(content) {
                // Trusted mail skipped the spam scan, so it is non-spam by definition —
                // assign a kind: a user's sender-Flock ruling wins; else the model,
                // validated at the boundary (junk → `.other`).
                if deterministic == nil { kind = MailKind.fromModel(obj["kind"] as? String) }
                summary = summaries && Self.hasSummarizableBody(msg.snippet)
                    ? Self.grounded(Self.cleanSummary(obj["summary"] as? String), in: msg, context: nil) : nil
            }
        } catch {
            // A model decline is audited as "abstain", not "error" — same honesty
            // as the classify path (the raw call log must not imply a failure the
            // Retry machinery could fix).
            LLMCallLog.record(.init(date: Date(), model: mdClient.model, service: mdClient.service, messageID: mid,
                                    from: msg.from, subject: msg.subject,
                                    latencyMs: Int(Date().timeIntervalSince(started) * 1000),
                                    verdict: error is LLMAbstainError ? "abstain" : "error",
                                    request: user, response: error.localizedDescription))
        }
        let latency = kind == nil ? nil : Int(Date().timeIntervalSince(started) * 1000)
        await log.record(.init(date: Date(), from: msg.from, subject: msg.subject,
                               messageID: mid, model: (summaryClient ?? client).model, verdict: "trusted",
                               confidence: nil, category: nil, reason: "trusted sender",
                               latencyMs: latency, applied: false, summary: summary, kind: kind?.rawValue))
        // Persist the Flock tag for trusted mail too (nestable kinds only).
        if let mid, let kind, kind.nestable { await onKind?(mid, kind.rawValue) }
    }

    /// EVALUATION seam — classify a synthetic message's KIND with the real trusted-path
    /// prompt + schema, with NO file, log, or side effects. Returns the model's Flock, or
    /// nil if the reply couldn't be parsed. Behind `FlockEvalRunner` (the model-quality
    /// eval) and a future in-app "is this model up to the task?" check.
    func evaluateKind(from: String, subject: String, body: String) async -> MailKind? {
        // Deterministic security detection wins (and dodges the AI guardrail refusal).
        if let sec = MailKind.securityKind(subject: subject, body: body) { return sec }
        let msg = Extracted(from: from, subject: subject, snippet: Self.cleanBody(body))
        let attempt = await chatFittingWindow(system: Self.metadataSystem + summaryStyleSuffix,
                                              msg: msg, threadContext: nil,
                                              using: client, schema: metadataSchema)
        guard let content = try? attempt.result.get(), let obj = Self.jsonObject(content) else { return nil }
        return MailKind.fromModel(obj["kind"] as? String)
    }

    /// Summary-only call for a file (no spam scan, no logging) — the on-demand
    /// paths: "Summarize recent" and the reader's Re-summarize.
    func summary(file: String, threadContext: String? = nil) async -> String? {
        guard let msg = Self.extract(file) else { return nil }
        return await generateSummary(msg, messageID: MaildirMessage.messageID(fromFile: file),
                                     using: summaryClient ?? client, threadContext: threadContext)
    }

    /// One summary-only model call. Best-effort — returns nil on any failure so a
    /// missing summary never blocks or errors a message. Audited to the raw call
    /// log like every other call (summaries were invisible there — "how many
    /// calls did this message cost?" needs ALL of them).
    private func generateSummary(_ msg: Extracted, messageID mid: String?, using client: any LLMChatting,
                                 threadContext: String? = nil) async -> String? {
        // No call at all for an empty body — unless the reader's conversation
        // summary passed the thread, which then carries the substance.
        guard threadContext?.isEmpty == false || Self.hasSummarizableBody(msg.snippet) else { return nil }
        let started = Date()
        let attempt = await chatFittingWindow(system: Self.summarySystem + summaryStyleSuffix,
                                              msg: msg, threadContext: threadContext,
                                              using: client, schema: Self.summarySchema)
        let user = attempt.request
        func audit(_ verdict: String, _ response: String) {
            LLMCallLog.record(.init(date: Date(), model: client.model, service: client.service, messageID: mid,
                                    from: msg.from, subject: msg.subject,
                                    latencyMs: Int(Date().timeIntervalSince(started) * 1000),
                                    verdict: verdict, request: user, response: response))
        }
        do {
            let content = try attempt.result.get()
            audit("summary", content)
            guard let obj = Self.jsonObject(content),
                  let summary = Self.cleanSummary(obj["summary"] as? String) else { return nil }
            // Some models — Apple Intelligence in the field — blow straight
            // through the word budget and restate the whole message. One
            // corrective retry demands the telegraphic version; keep whichever
            // is shorter (a failed retry falls back to the original).
            if Self.summaryNeedsShortening(summary) {
                let nudge = "This summary is too long:\n\(summary)\n\nRewrite it in AT MOST "
                    + "15 words as telegraphic fragments (drop articles and filler; keep the "
                    + "two most useful facts). Reply with ONE JSON object: {\"summary\": \"...\"}."
                if let retry = try? await client.chat(system: Self.summarySystem + summaryStyleSuffix, user: nudge,
                                                      schema: Self.summarySchema),
                   let retryObj = Self.jsonObject(retry),
                   let shorter = Self.cleanSummary(retryObj["summary"] as? String),
                   shorter.count < summary.count {
                    audit("summary", retry)
                    return Self.grounded(shorter, in: msg, context: threadContext)
                }
            }
            return Self.grounded(summary, in: msg, context: threadContext)
        } catch {
            audit(error is LLMAbstainError ? "abstain" : "error", error.localizedDescription)
            return nil
        }
    }

    /// A summary that ignored the prompt's budget (a rambling restatement) —
    /// the threshold sits above the prompt's 20-word hard limit so obedient
    /// output is never re-asked, and only genuine ramblers cost a second call.
    static func summaryNeedsShortening(_ s: String) -> Bool {
        s.split(whereSeparator: \.isWhitespace).count > 24
    }

    /// The user message every call shares: headers + cleaned body, plus earlier
    /// thread messages when the mail is a reply — "Re: Re: dinner" summarizes to
    /// nothing without knowing what dinner.
    static func userPrompt(_ msg: Extracted, threadContext: String?) -> String {
        var user = "From: \(msg.from)\nSubject: \(msg.subject)\n\n\(msg.snippet)"
        if let threadContext, !threadContext.isEmpty {
            user += "\n\nEARLIER IN THIS THREAD (context only — do not summarize these):\n\(threadContext)"
        }
        return user
    }

    /// Compact rendering of earlier thread messages for the prompts — newest
    /// first, capped per message and in count so a long thread can't blow the
    /// prompt budget.
    static func threadContext(files: [String], cap: Int = 2, charsEach: Int = 500) -> String? {
        let parts: [String] = files.prefix(cap).compactMap { path in
            guard let m = extract(path) else { return nil }
            return "From: \(m.from)\n\(String(m.snippet.prefix(charsEach)))"
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n---\n")
    }

    // MARK: - Message extraction (lightweight; avoids a notmuch round-trip)

    struct Extracted { let from: String; let subject: String; let snippet: String }   // internal: userPrompt/tests

    static func extract(_ path: String) -> Extracted? {
        // Bounded read — never pull a multi-MB message into memory for a 48 KB peek.
        guard let head = MaildirMessage.headData(atPath: path, limit: 48 * 1024) else { return nil }
        guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return nil }
        let unfolded = text.replacingOccurrences(of: "\r\n", with: "\n")
        let split = unfolded.range(of: "\n\n")
        let headerBlock = split.map { String(unfolded[..<$0.lowerBound]) } ?? unfolded
        let body = split.map { String(unfolded[$0.upperBound...]) } ?? ""
        // Headers can be RFC 2047 encoded-words (=?utf-8?Q?…?=); decode so the
        // assistant log shows real text, not gibberish.
        let from = MIMEHeader.decode(header("from", in: headerBlock) ?? "(unknown)")
        let subject = MIMEHeader.decode(header("subject", in: headerBlock) ?? "(no subject)")
        return Extracted(from: from, subject: subject,
                         snippet: cleanBody(singlePartBody(body, headers: headerBlock)))
    }

    /// A single-part message's body with its MESSAGE-level transfer encoding
    /// undone. `bestPart` decodes per-part encodings, but a non-multipart
    /// message declares its encoding in the headers split off above — so a
    /// whole-body base64 html mail (Micro Center's order notices, 2026-10-04)
    /// reached the model as base64 noise, was judged on From/Subject alone,
    /// and one was voted spam. Quoted-printable needs nothing here: cleanBody
    /// already QP-decodes a single segment.
    static func singlePartBody(_ body: String, headers: String) -> String {
        guard isSinglePartBase64(headers: headers) else { return body }
        return decodedBase64(body) ?? body
    }

    /// A non-multipart message whose whole body is base64 — the shape that
    /// reached the model as noise before 0.0.86 (and that Base64RejudgePass
    /// finds among stored verdicts).
    static func isSinglePartBase64(headers: String) -> Bool {
        let ctype = header("content-type", in: headers)?.lowercased() ?? ""
        let cte = header("content-transfer-encoding", in: headers)?.lowercased() ?? ""
        return !ctype.hasPrefix("multipart/") && cte.contains("base64")
    }

    /// Turn a raw MIME body into clean, human-readable text the model can summarize.
    /// Three stages: pick the most useful MIME part (`bestPart`), drop quoted reply
    /// history (`stripQuotedHistory`), then strip markup (`cleanText`). The old
    /// approach concatenated every part and tag-stripped, which (a) fed the model CSS
    /// some senders dump into the text/plain part and (b) buried real content past
    /// the cap — so the model saw chrome and echoed (or hallucinated around) the
    /// subject. Internal so the unit tests can exercise it directly.
    static func cleanBody(_ raw: String) -> String {
        let part = bestPart(raw)
        let stripped = cleanText(stripQuotedHistory(part))
        // A pure forward is nothing BUT quotes — summarizing the quoted content
        // beats summarizing nothing. Only near-EMPTY results fall back, though:
        // a terse "Thanks!" or "See you at 6pm" over quoted history IS the
        // message, and falling back would reintroduce the misattribution bug.
        return stripped.count >= 3 ? stripped : cleanText(part)
    }

    /// Remove quoted reply history so the model summarizes what THE SENDER wrote:
    /// html <blockquote> blocks, plain-text "> " lines, and the "On … wrote:"
    /// attribution line. Without this, a quoted phone number or date leaks into
    /// the reply's summary attributed to the wrong person (seen live: Corey's
    /// summary reporting Kimberly's number from the message he was answering) —
    /// tag-stripping had even erased the quote markers, so the model couldn't
    /// tell quoted text from new text.
    static func stripQuotedHistory(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "(?is)<blockquote\\b[^>]*>.*?</blockquote>",
                                         with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: "(?m)^[ \\t]*>.*$",
                                       with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: "(?mi)^[ \\t]*On .{0,100}wrote:[ \\t]*$",
                                       with: " ", options: .regularExpression)
        return out
    }

    /// Decoded content of the most useful MIME part. Prefers text/html — marketing mail
    /// puts the real content there and leaves text/plain sparse or (seen in the wild) full
    /// of raw CSS — then falls back to text/plain, then the whole body. Per-part transfer
    /// encoding (quoted-printable / base64) is decoded.
    ///
    /// EXCEPT an html part the 48 KB read cut off: no boundary line follows it, so
    /// it's only the head of the part. Micro Center's receipt (2026-10-04) put a
    /// complete 29 KB text/plain first; the html after it was cut before the items,
    /// the model saw only the preheader, and invented "$142.60 due July 28" for an
    /// $879.07 purchase. A cut html part yields to a readable text/plain sibling.
    static func bestPart(_ raw: String) -> String {
        // Segment on MIME boundary lines ("--<token>", space-free). Non-multipart mail
        // has none → a single segment, which we just QP-decode and return.
        var segments: [[String]] = [[]]
        for line in raw.components(separatedBy: "\n") {
            let trimmed = line.hasSuffix("\r") ? String(line.dropLast()) : line
            if trimmed.hasPrefix("--"), trimmed.count >= 4, !trimmed.contains(" ") {
                segments.append([])
            } else {
                segments[segments.count - 1].append(trimmed)
            }
        }
        guard segments.count > 1 else { return decodeQuotedPrintable(raw) }

        var html: String?, plain: String?
        var htmlIsCut = false
        for (index, seg) in segments.enumerated() {
            guard let blank = seg.firstIndex(of: "") else { continue }   // part headers ⏐ content
            let headers = seg[..<blank].map { $0.lowercased() }
            let ctype = headers.first { $0.hasPrefix("content-type:") } ?? ""
            guard ctype.contains("text/html") || ctype.contains("text/plain") else { continue }
            let cte = headers.first { $0.hasPrefix("content-transfer-encoding:") } ?? ""
            var content = seg[(blank + 1)...].joined(separator: "\n")
            if cte.contains("quoted-printable") { content = decodeQuotedPrintable(content) }
            else if cte.contains("base64") {
                // A part that won't decode is useless to the model — skip it so a
                // readable sibling can win. (Undecoded base64 used to be kept, and
                // an html blob of it beat the correctly-decoded text/plain part —
                // the model then classified on From/Subject alone.)
                guard let decoded = decodedBase64(content) else { continue }
                content = decoded
            }
            if ctype.contains("text/html"), html == nil {
                html = content
                htmlIsCut = index == segments.count - 1   // no boundary after it
            } else if ctype.contains("text/plain"), plain == nil { plain = content }
        }
        let plainIsReadable = (plain?.count ?? 0) > 20
        if let html, html.count > 20, !(htmlIsCut && plainIsReadable) { return html }
        if let plain, plain.count > 20 { return plain }
        return decodeQuotedPrintable(raw)
    }

    /// Strip markup → readable text. Order matters.
    static func cleanText(_ raw: String) -> String {
        var s = raw
        // Drop <style>/<script>/<head> blocks ENTIRELY — inner CSS/JS is text, not tags.
        for tag in ["style", "script", "head", "title"] {
            s = s.replacingOccurrences(of: "(?is)<\(tag)\\b[^>]*>.*?</\(tag)>", with: " ", options: .regularExpression)
        }
        // Any MIME chrome that slipped through (nested parts, etc.).
        s = s.replacingOccurrences(of: "(?m)^--[-=_A-Za-z0-9.]+-{0,2}\\s*$", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?mi)^(content-(type|transfer-encoding|disposition|id)|mime-version)\\b.*$", with: " ", options: .regularExpression)
        // Remaining tags → spaces; decode HTML entities (named + numeric).
        s = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        // …and a tag the 48 KB read cut in half (`<table width="100%" cellp`).
        s = s.replacingOccurrences(of: "<[a-zA-Z/!][^>]*$", with: " ", options: .regularExpression)
        s = decodeEntities(s)
        // Kill invisible spacer chars (zero-width, soft-hyphen, BOM) that marketing mail
        // pads the preheader with — they otherwise ate the snippet budget.
        s = s.replacingOccurrences(of: "[\\u200B-\\u200F\\u2028\\u2029\\u202A-\\u202E\\u2060\\u034F\\u00AD\\uFEFF]",
                                   with: "", options: .regularExpression)
        // Drop very long whitespace-free tokens — leftover base64, data: URIs, CSS, tracking links.
        s = s.replacingOccurrences(of: "\\S{80,}", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Raw retention ceiling only — the per-call budget (`scanCharLimit`,
        // user-set) is applied by `chatFittingWindow` at prompt-build time.
        return String(s.prefix(LLMConfig.scanCharLimitRange.upperBound))
    }

    /// Base64 → text, or nil when the input genuinely isn't base64. Tolerates a part
    /// cut off mid-stream — `extract()` reads only the first 48KB of a message, so a
    /// large html part arrives truncated and its length is no longer a multiple of 4,
    /// which strict `Data(base64Encoded:)` rejects wholesale. Trimming to the last
    /// complete 4-char quantum decodes everything up to the cut instead.
    static func decodedBase64(_ s: String) -> String? {
        var compact = s.replacingOccurrences(of: "\\s", with: "", options: .regularExpression)
        guard !compact.isEmpty else { return nil }
        compact = String(compact.prefix(compact.count - compact.count % 4))
        guard let data = Data(base64Encoded: compact) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decode quoted-printable text: `=\n` soft breaks vanish, `=XX` → that byte; the
    /// assembled bytes are read back as UTF-8 (so multi-byte `=C3=A9` → "é"). Applied
    /// broadly — a stray literal "=AB" mis-decoding only affects model input, never the user.
    static func decodeQuotedPrintable(_ s: String) -> String {
        guard s.contains("=") else { return s }
        let chars = Array(s.utf8)
        var out = [UInt8](); out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == UInt8(ascii: "=") {
                if i + 1 < chars.count, chars[i + 1] == 0x0A { i += 2; continue }                 // =\n
                if i + 2 < chars.count, chars[i + 1] == 0x0D, chars[i + 2] == 0x0A { i += 3; continue } // =\r\n
                if i + 2 < chars.count, let hi = hexNibble(chars[i + 1]), let lo = hexNibble(chars[i + 2]) {
                    out.append(hi << 4 | lo); i += 3; continue
                }
            }
            out.append(c); i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexNibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        default: return nil
        }
    }

    /// Decode HTML entities common in mail bodies: the frequent named ones, plus ALL
    /// numeric entities (`&#8482;` → ™, `&#x2022;` → •) so they don't litter summaries.
    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = s
        let map = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
                   "&apos;": "'", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…"]
        for (k, v) in map { out = out.replacingOccurrences(of: k, with: v) }
        return decodeNumericEntities(out)
    }

    /// Replace every `&#123;` / `&#xAB;` with its Unicode character.
    private static func decodeNumericEntities(_ s: String) -> String {
        guard s.contains("&#"), let re = try? NSRegularExpression(pattern: "&#(x?)([0-9A-Fa-f]+);") else { return s }
        let ns = s as NSString
        var out = ""
        var cursor = 0
        re.enumerateMatches(in: s, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            let isHex = ns.substring(with: m.range(at: 1)) == "x"
            let digits = ns.substring(with: m.range(at: 2))
            if let code = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(code) {
                out.append(Character(scalar))
            } else {
                out += ns.substring(with: m.range)   // leave undecodable as-is
            }
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    /// First value of an unfolded header (case-insensitive).
    private static func header(_ name: String, in block: String) -> String? {
        for line in block.components(separatedBy: "\n") where line.lowercased().hasPrefix(name + ":") {
            return String(line.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    struct Parsed { let spam: Bool; let confidence: Double; let category: String?; let reason: String?; let summary: String?; let kind: String? }

    // internal (not private) so the unit tests can exercise the lenient parsing directly.
    static func parse(_ content: String) -> Parsed? {
        guard let obj = jsonObject(content) else { return nil }
        // Be lenient about the spam value: a well-behaved model returns a bool, but
        // smaller models sometimes emit "true"/"yes"/1 or a sibling key. Coerce all
        // of those rather than erroring (an error = the message loops in catch-up).
        let raw = obj["spam"] ?? obj["is_spam"] ?? obj["isSpam"] ?? obj["spam?"]
        guard let spam = Self.coerceBool(raw) else { return nil }
        let confidence = (obj["confidence"] as? NSNumber)?.doubleValue ?? (spam ? 0.8 : 0.2)
        return Parsed(spam: spam, confidence: confidence,
                      category: obj["category"] as? String, reason: obj["reason"] as? String,
                      summary: cleanSummary(obj["summary"] as? String), kind: obj["kind"] as? String)
    }

    /// Pull the first `{…}` JSON object out of a (possibly prose/fence-wrapped) reply.
    static func jsonObject(_ content: String) -> [String: Any]? {
        guard let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}"), start < end,
              let data = String(content[start...end]).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Trim a model summary; treat empty/whitespace as nil so the UI shows nothing.
    /// Also strips schema punctuation the model echoed INTO the string — a
    /// summary arriving as `…due July 28}` or wrapped in stray ASCII quotes /
    /// fence backticks (field report: a rendered summary ending in `}`). No
    /// legitimate one-line preview starts or ends with these characters.
    /// The summary that may be STORED for a verdict (pure pin — LLMParseTests):
    /// nil on any spam vote. The inline summary is produced by the judging call,
    /// and a spam-voting model writes its rationale into the field despite the
    /// prompt's firewall — the analysis belongs only in `reason`, which has its
    /// own surfaces. With no summary stored, the row shows the honest body
    /// snippet, and a rescue re-summarizes on the clean path.
    static func storableSummary(_ summary: String?, isSpam: Bool) -> String? {
        isSpam ? nil : summary
    }

    /// Deterministic analysis-leak detector — the summary firewall's LAST line.
    /// True when a summary reads as the model's VERDICT RATIONALE (domain
    /// matching, free providers, spam/phishing/scam/legitimacy talk) rather than
    /// the message's content. The prompt-level firewall has failed repeatedly
    /// (0.0.43; 0.0.63's spam-vote drop; the ham-vote leak, field report
    /// 2026-08-18: "Domain mismatch" previews on real mail) — small models write
    /// their reasoning into whatever field is available, so the boundary check
    /// is code, not prompt. Deliberately narrow phrases: mail genuinely ABOUT
    /// security ("Suspicious sign-in attempt blocked") or domains ("Domain
    /// example.com renews Sept 1") must stay summarizable.
    static func summaryLeaksAnalysis(_ s: String) -> Bool {
        s.range(of: analysisLeakPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The verdict vocabulary: single words only analysis uses, plus the judging
    /// prompt's own phrases (which the model parrots when it leaks).
    private static let analysisLeakPattern =
        "\\b(spam|phish\\w*|scam\\w*|legitim\\w*|mismatch\\w*|impersonat\\w*|look-?alike\\w*|unsolicited)\\b"
        + "|sender'?s?\\s+domain|free[- ]provider|credential[- ]harvest"
        + "|domain\\s+(match\\w*|does\\s+not\\s+match|doesn'?t\\s+match)"
        + "|suspicious\\s+(sender|domain|email|message|link)"

    static func cleanSummary(_ s: String?) -> String? {
        let junk = CharacterSet(charactersIn: "{}\"`").union(.whitespacesAndNewlines)
        var t = Substring(s ?? "")
        while let first = t.unicodeScalars.first, junk.contains(first) { t.removeFirst() }
        while let last = t.unicodeScalars.last, junk.contains(last) { t.removeLast() }
        guard !t.isEmpty, !summaryEchoesInstructions(String(t)) else { return nil }
        return String(t)
    }

    /// True when the "summary" is the model talking about its OUTPUT FORMAT
    /// rather than the mail — Apple Intelligence, handed a body of just "Hi ,"
    /// (2026-10-05), answered "response format in json" for both summary and
    /// reason. Narrow phrases only: an email can honestly be about JSON
    /// ("API now returns JSON"), but no email's preview is "reply format".
    static func summaryEchoesInstructions(_ s: String) -> Bool {
        s.range(of: instructionEchoPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// …and a prompt PLACEHOLDER returned as if it were content ("Energy bill
    /// <amount> due <date>"): the worked examples use them so no example value
    /// can be copied as a fact, and a model that copies the shape instead must
    /// not reach the row either.
    private static let instructionEchoPattern =
        "\\b(response|output|reply|answer)\\s+format\\b"
        + "|<(amount|date|day|time|number|count|minutes|hours|sender|test|name|item)>"
        + "|\\bjson\\s+(object|format|schema|response)\\b"
        + "|\\b(format(ted)?|respond|reply|answer)\\s+(in|as|with)\\s+json\\b"
        + "|\\bone-line\\s+preview\\b"

    /// Whether a body says enough to be worth a summary. "Hi ," (an email whose
    /// sender sent nothing but a greeting and a signature) has nothing to
    /// preview, and a model asked to summarize it fills the gap with
    /// something — its own instructions, or an invented fact. Below this the
    /// row shows the body itself, which is its own honest preview.
    static func hasSummarizableBody(_ snippet: String) -> Bool {
        snippet.split(whereSeparator: \.isWhitespace)
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
            .count >= minimumSummarizableWords
    }

    private static let minimumSummarizableWords = 3

    /// `summary`, or nil when it states a number the source never does. The
    /// prompts' own worked example is "Energy bill $142.60 due July 28", and a
    /// model that can't find facts copies it: Micro Center's $879.07 receipt
    /// previewed as "$142.60 due July 28" (2026-10-04). Every figure in a
    /// preview — amount, date, order number, time — must be one the message
    /// (or the thread context it was shown) actually contains. A dropped
    /// summary costs only the row falling back to the body snippet; an
    /// invented amount on a receipt costs the user's trust in every summary.
    static func grounded(_ summary: String?, in msg: Extracted, context: String?) -> String? {
        guard let summary else { return nil }
        let source = [msg.subject, msg.snippet, context ?? ""].joined(separator: "\n")
        guard figures(in: summary).isSubset(of: figures(in: source, includingWholeParts: true)) else {
            DebugLog.info("llm: summary states figures the message doesn't — dropped · \(msg.subject)")
            return nil
        }
        return summary
    }

    /// The numbers in `s`, normalized so formatting can't split a match:
    /// thousands commas dropped ("1,299.99" → "1299.99"), leading zeros dropped
    /// ("10/05" → "10", "5"). `includingWholeParts` also admits the whole part
    /// of each decimal, so a source's "$879.07" grounds a summary's "$879".
    static func figures(in s: String, includingWholeParts: Bool = false) -> Set<String> {
        let unbroken = s.replacingOccurrences(of: "(?<=\\d),(?=\\d{3}\\b)", with: "", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: "\\d+(?:\\.\\d+)?") else { return [] }
        var out = Set<String>()
        for match in regex.matches(in: unbroken, range: NSRange(unbroken.startIndex..., in: unbroken)) {
            guard let r = Range(match.range, in: unbroken) else { continue }
            let parts = unbroken[r].split(separator: ".", maxSplits: 1)
            let trimmed = String(parts[0].drop { $0 == "0" })
            let whole = trimmed.isEmpty ? "0" : trimmed
            out.insert(parts.count == 2 ? "\(whole).\(parts[1])" : whole)
            if includingWholeParts, parts.count == 2 { out.insert(whole) }
        }
        return out
    }

    /// Coerce a JSON value into a Bool — accepts true bools, numbers, and common
    /// string spellings ("true"/"yes"/"spam"/"1"). Returns nil if genuinely absent.
    static func coerceBool(_ value: Any?) -> Bool? {
        switch value {
        case let b as Bool:     return b
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "yes", "y", "spam", "1":          return true
            case "false", "no", "n", "ham", "not spam", "0": return false
            default:                                        return nil
            }
        default: return nil
        }
    }
}

/// Decoder for RFC 2047 "encoded-words" — the `=?charset?B/Q?text?=` form non-ASCII
/// Subject/From headers use (e.g. `=?utf-8?Q?Caf=C3=A9?=`). notmuch decodes these
/// for the main list, but code that reads raw `.eml` headers (this classifier) must
/// decode them itself so they don't show as gibberish in the assistant log.
enum MIMEHeader {
    /// Decode every encoded-word in a header value, leaving plain text untouched.
    static func decode(_ raw: String) -> String {
        guard raw.contains("=?"), let regex = encodedWord else { return raw }
        let ns = raw as NSString
        var out = ""
        var cursor = 0
        var prevWasEncodedWord = false
        regex.enumerateMatches(in: raw, range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match else { return }
            let gap = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            // RFC 2047 §6.2: whitespace separating two adjacent encoded-words is dropped.
            if !(prevWasEncodedWord && gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                out += gap
            }
            out += decodeWord(charset: ns.substring(with: match.range(at: 1)),
                              encoding: ns.substring(with: match.range(at: 2)).uppercased(),
                              text: ns.substring(with: match.range(at: 3)))
                ?? ns.substring(with: match.range)   // undecodable → keep the raw token
            cursor = match.range.location + match.range.length
            prevWasEncodedWord = true
        }
        out += ns.substring(from: cursor)
        return out
    }

    private static let encodedWord = try? NSRegularExpression(
        pattern: "=\\?([^?]+)\\?([BbQq])\\?([^?]*)\\?=")

    private static func decodeWord(charset: String, encoding: String, text: String) -> String? {
        let bytes: Data?
        switch encoding {
        case "B": bytes = Data(base64Encoded: text)
        case "Q": bytes = qDecode(text)
        default:  bytes = nil
        }
        guard let data = bytes else { return nil }
        return String(data: data, encoding: stringEncoding(for: charset))
    }

    /// "Q" encoding: like quoted-printable, but `_` stands for space.
    private static func qDecode(_ s: String) -> Data {
        var out = [UInt8]()
        let chars = Array(s.utf8)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == UInt8(ascii: "_") {
                out.append(0x20); i += 1
            } else if c == UInt8(ascii: "="), i + 2 < chars.count,
                      let hi = hex(chars[i + 1]), let lo = hex(chars[i + 2]) {
                out.append(hi << 4 | lo); i += 3
            } else {
                out.append(c); i += 1
            }
        }
        return Data(out)
    }

    private static func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        default: return nil
        }
    }

    private static func stringEncoding(for charset: String) -> String.Encoding {
        switch charset.lowercased() {
        case "utf-8", "utf8":                     return .utf8
        case "iso-8859-1", "latin1", "iso8859-1": return .isoLatin1
        case "windows-1252", "cp1252":            return .windowsCP1252
        case "us-ascii", "ascii":                 return .ascii
        case "utf-16":                            return .utf16
        default:
            let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            guard cf != kCFStringEncodingInvalidId else { return .utf8 }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        }
    }
}
