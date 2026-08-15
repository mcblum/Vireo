import Foundation

/// Compose assist — the writing verbs (draft from an instruction, rewrite a
/// passage friendlier/firmer/shorter, proofread) behind the composer's
/// sparkles menu. Verbs produce a PROPOSAL the user applies or discards from
/// a band in the composer; nothing ever touches the draft text without an
/// explicit click, and nothing here can send mail.
///
/// The engine is per-composer state (a `@StateObject` beside
/// `RichTextController`, its precedent) — a rewrite running in one compose
/// window must not surface in another. Model calls go through the same
/// `LLMChatting` seam as every other pass; which engine answers is
/// `LLMConfig.makeComposeClient()` — the assistant's engine by default, or
/// the compose-specific override (`composeBackend`/`composeModel`), because
/// the on-device model that screens spam acceptably is not automatically
/// good enough to write with (field-tested 2026-08-10: Apple Intelligence
/// botched reply intent and proofreading that qwen2.5:7b handled).
@MainActor
final class ComposeAssistEngine: ObservableObject {

    /// One writing verb. Proofread, Translate, and the rewrites operate on the
    /// text the composer hands us (selection, or the whole draft); draft writes
    /// new text.
    enum Verb: Equatable {
        case draft(String)      // instruction → new text at the caret
        case friendlier
        case firmer
        case shorter
        case proofread
        case translate(String)  // target language (display name)
        case custom(String)     // rewrite per free-form instruction

        var label: String {
            switch self {
            case .draft: return "Draft"
            case .friendlier: return "Friendlier"
            case .firmer: return "Firmer"
            case .shorter: return "Shorter"
            case .proofread: return "Proofread"
            case .translate: return "Translate"
            case .custom: return "Rewrite"
            }
        }
        /// Draft inserts; every other verb replaces its input text.
        var replacesInput: Bool { if case .draft = self { return false }; return true }
        /// Whether the user's learned writing style should color the output.
        /// Proofread must not restyle ("change nothing else") and a translation
        /// carries the input's own voice — styling either would fight the verb.
        var wantsStyle: Bool {
            switch self {
            case .proofread, .translate: return false
            default: return true
            }
        }
    }

    /// The languages offered by the Translate submenu — Apple Translate's set,
    /// alphabetical, so the list feels like the system's own dropdown.
    nonisolated static let translationLanguages = [
        "Arabic", "Chinese (Simplified)", "Chinese (Traditional)", "Dutch",
        "English", "French", "German", "Hindi", "Indonesian", "Italian",
        "Japanese", "Korean", "Polish", "Portuguese", "Russian", "Spanish",
        "Thai", "Turkish", "Ukrainian", "Vietnamese",
    ]

    /// What the prompt may know about the mail being written. All optional —
    /// prompts degrade gracefully.
    struct Context: Equatable {
        var senderName: String?      // how the user signs, kills "[Your Name]"
        var recipientName: String?   // first To: chip's display name
        var subject: String?
        /// The message being replied to or forwarded (headers + plain body) —
        /// THE context for "reply saying I can't make Thursday".
        var original: String?
        /// The editor's existing text when Draft… runs mid-draft (also carries
        /// the quoted original of a plain-text reply, which never gets an
        /// `original` block).
        var draftSoFar: String?
        /// The user's learned writing style (WritingStyleEngine) — one compact
        /// sentence, built locally from sent mail.
        var styleSketch: String?
    }

    /// A finished proposal, held until the user applies or discards it.
    struct Proposal: Equatable {
        let verbLabel: String
        let text: String
        /// Whether Apply replaces the captured input range (rewrites) or
        /// inserts at the caret (draft).
        let replacesInput: Bool
        let engine: String           // "Apple Intelligence" / the endpoint host
        let latencyMs: Int
    }

    enum Phase: Equatable {
        case idle
        case running(String)         // verb label, for the band's spinner line
        case proposal(Proposal)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    /// Test seam: swapped for a fake so engine tests never build a client.
    var makeClient: (LLMConfig) -> any LLMChatting = { $0.makeComposeClient() }
    /// Translate rides its own task assignment (Settings ▸ AI assignments).
    var makeTranslateClient: (LLMConfig) -> any LLMChatting = { $0.makeTranslateClient() }

    private let store: AssistStore
    private var task: Task<Void, Never>?

    init(store: AssistStore = AssistStore()) {
        self.store = store
    }

    /// Run `verb` over `text` (empty for draft). Publishes phases; never
    /// throws. Identical work is never bought twice: results land in
    /// `assist.sqlite` keyed by (prompt, input, engine), and a hit becomes a
    /// proposal instantly (`latencyMs == 0` — the band renders it "cached").
    func run(_ verb: Verb, on text: String, context: Context, config: LLMConfig) {
        guard config.isComposeConfigured else {
            phase = .failed("Compose assist isn't configured — see Settings ▸ Assistant.")
            return
        }
        cancel()
        let isTranslate = { if case .translate = verb { return true }; return false }()
        let client = isTranslate ? makeTranslateClient(config) : makeClient(config)
        let (system, user) = Self.prompts(for: verb, text: text, context: context)
        let cacheKey = AssistStore.cacheKey(system: system, user: user, engine: client.service)
        if let hit = store.cachedResult(key: cacheKey) {
            phase = .proposal(Proposal(verbLabel: verb.label, text: hit.output,
                                       replacesInput: verb.replacesInput,
                                       engine: hit.engine, latencyMs: 0))
            return
        }
        phase = .running(verb.label)
        let started = Date()
        task = Task { [weak self] in
            do {
                let raw = try await client.chat(system: system, user: user,
                                                jsonFormat: false, schema: nil, timeout: 60)
                guard !Task.isCancelled else { return }
                let cleaned = Self.sanitize(raw)
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                guard !cleaned.isEmpty else {
                    self?.phase = .failed("The model returned nothing usable.")
                    return
                }
                self?.store.saveResult(key: cacheKey, verb: verb.label,
                                       output: cleaned, engine: client.service)
                self?.phase = .proposal(Proposal(verbLabel: verb.label, text: cleaned,
                                                 replacesInput: verb.replacesInput,
                                                 engine: client.service, latencyMs: max(ms, 1)))
            } catch let abstain as LLMAbstainError {
                guard !Task.isCancelled else { return }
                self?.phase = .failed("The model declined: \(abstain.why).")
            } catch is CancellationError {
                // cancel() already reset the phase
            } catch {
                guard !Task.isCancelled else { return }
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Abandon an in-flight call (the band's Cancel; also any re-run).
    func cancel() {
        task?.cancel()
        task = nil
        if case .running = phase { phase = .idle }
    }

    /// Dismiss a proposal or an error (the band's Discard/Dismiss).
    func clear() {
        task?.cancel()
        task = nil
        phase = .idle
    }

    // MARK: - Prompts (pure; tests pin these)

    /// Every verb's system prompt starts from the same contract. The specific
    /// clauses come straight from field-testing the small models this will
    /// run on (2026-08-10 harness): they add "Subject:" lines, markdown
    /// fences, and "[Your Name]" placeholders unless forbidden; they
    /// under-shorten unless given a hard target; they miss homophone errors
    /// unless told to look.
    nonisolated static func prompts(for verb: Verb, text: String,
                                    context: Context) -> (system: String, user: String) {
        var rules = [
            "You help write email.",
            "Return ONLY the finished email text — no subject line, no preamble, no explanation, no markdown code fences.",
            "Never invent facts, names, dates, or commitments that are not in the input.",
            "Write in the same language as the input.",
        ]
        // Vireo appends the account's real signature itself — model-written
        // sign-off blocks would double up under it.
        rules.append("Do not add a sign-off or signature block — the mail client appends the sender's signature separately. Never write a placeholder like [Your Name].")
        if let sender = context.senderName, !sender.isEmpty {
            rules.append("If the text needs to reference the sender by name, they are \(sender).")
        }
        if let recipient = context.recipientName, !recipient.isEmpty {
            rules.append("The message is addressed to \(recipient).")
        }
        if let subject = context.subject, !subject.isEmpty {
            rules.append("The email's subject is: \(subject)")
        }

        let task: String
        switch verb {
        case .draft:
            task = "Write the email body the user asks for. Be concise and natural."
        case .friendlier:
            task = "Rewrite the user's text to be warmer and friendlier. Preserve the meaning and every fact exactly."
        case .firmer:
            task = "Rewrite the user's text to be politely firm and direct. Preserve the meaning and every fact exactly."
        case .shorter:
            task = "Tighten the user's text. Keep every commitment and fact; cut filler and pleasantries. The result MUST be no more than half the input's word count."
        case .proofread:
            task = "Correct ALL spelling, grammar, punctuation, and word-usage errors in the user's text — including homophones such as their/they're/there and its/it's — and change nothing else: keep the tone, meaning, and structure exactly."
        case .translate(let language):
            task = "Translate the user's text into \(language). Keep the meaning, tone, and paragraph breaks exactly; return only the translation."
        case .custom(let instruction):
            task = "Rewrite the user's text as instructed. Preserve facts unless the instruction says otherwise. Instruction: \(instruction)"
        }
        rules.append(task)
        if verb.wantsStyle, let style = context.styleSketch, !style.isEmpty {
            rules.append("Match the user's personal writing style: \(style)")
        }

        var system = rules.joined(separator: " ")
        // The message being answered rides below the rules, fenced so the
        // model can't mistake it for instructions. Capped hard — small local
        // models degrade fast past a few thousand characters of context.
        if let original = context.original,
           !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += "\n\nThe user's message responds to the email below. Use it for context and references; do not repeat or quote it unless asked.\n<<<\n\(truncate(original, to: originalContextCap))\n>>>"
        }
        if case .draft = verb, let sofar = context.draftSoFar,
           !sofar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += "\n\nThe draft so far — write text that fits with it:\n<<<\n\(truncate(sofar, to: draftContextCap))\n>>>"
        }

        let user: String
        if case .draft(let instruction) = verb {
            user = instruction
        } else {
            user = text
        }
        return (system, user)
    }

    nonisolated static let originalContextCap = 2500
    nonisolated static let draftContextCap = 1200

    /// Hard character cap with an honest marker — cut at a line boundary when
    /// one falls in the last fifth, so the fence never ends mid-sentence
    /// without saying so.
    nonisolated static func truncate(_ text: String, to cap: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > cap else { return trimmed }
        var head = String(trimmed.prefix(cap))
        if let lastBreak = head.lastIndex(of: "\n"),
           head.distance(from: lastBreak, to: head.endIndex) < cap / 5 {
            head = String(head[..<lastBreak])
        }
        return head.trimmingCharacters(in: .whitespacesAndNewlines) + "\n[… truncated]"
    }

    // MARK: - Output hygiene (pure; tests pin these)

    /// Strip the decorations small models add around otherwise-good output:
    /// markdown fences, a leading "Subject:" line, bracket-only placeholder
    /// lines ("[Your Name]"), and runaway blank lines. Conservative on
    /// purpose — never touches lines that carry real content.
    nonisolated static func sanitize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Wrapping code fence (with an optional language tag on the opener).
        if text.hasPrefix("```"), text.hasSuffix("```"), text.count > 6 {
            var lines = text.components(separatedBy: "\n")
            if lines.count >= 2 {
                lines.removeFirst()
                lines.removeLast()
                text = lines.joined(separator: "\n")
            }
        }

        var lines = text.components(separatedBy: "\n")

        // A leading "Subject: …" line (plus its trailing blank) is the model
        // ignoring "no subject line" — drop it.
        if let first = lines.first,
           first.range(of: #"^\s*subject\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil {
            lines.removeFirst()
            if lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                lines.removeFirst()
            }
        }

        // Lines that are ONLY a bracketed placeholder — "[Your Name]",
        // "[Company]" — carry no content; drop them wherever they appear.
        lines.removeAll { line in
            line.range(of: #"^\s*\[[^\]]+\]\s*$"#, options: .regularExpression) != nil
        }

        // Collapse 3+ consecutive newlines to a paragraph break.
        let joined = lines.joined(separator: "\n")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
