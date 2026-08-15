import Foundation

/// How aggressively the assistant acts on its verdicts — modeled on Claude's
/// tool-permission modes.
enum AssistantMode: String, Codable, CaseIterable, Identifiable {
    case fullAuto       // move flagged mail to Spam automatically
    case confirmFirst   // flag suspected spam in the panel for the user to approve
    case previewOnly    // scan + log only; never change mail

    var id: String { rawValue }
    var title: String {
        switch self {
        case .fullAuto:     return "Full auto"
        case .confirmFirst: return "Confirm first"
        case .previewOnly:  return "Preview only"
        }
    }
    var icon: String {
        switch self {
        case .fullAuto:     return "bolt.fill"
        case .confirmFirst: return "checkmark.circle"
        case .previewOnly:  return "eye"
        }
    }
    var caption: String {
        switch self {
        case .fullAuto:     return "Flagged mail is moved to Spam automatically."
        case .confirmFirst: return "Suspected spam is flagged here for you to approve — nothing moves until you say so."
        case .previewOnly:  return "Scans and logs only — your mail is never changed."
        }
    }
    /// Whether the assistant acts on its own (only Full auto does).
    var actsAutomatically: Bool { self == .fullAuto }
}

/// Local-LLM assistant settings, persisted in config.json. Strictly opt-in
/// (`enabled` defaults false) — the spam baseline (bogofilter) works without it.
/// No secrets here: Ollama needs no auth; if a token is ever required it goes in
/// the Keychain, not this file.
/// Which engine answers the assistant's calls.
enum AssistantBackend: String, Codable {
    case api                // an Ollama-compatible HTTP endpoint (the original path)
    case appleIntelligence  // on-device, via FoundationModels (macOS 26+, Apple Silicon)
}

struct LLMConfig: Codable, Equatable {
    var enabled: Bool = false
    /// The engine. Legacy configs (pre-backend) decode as `.api`, preserving
    /// their Ollama setup untouched.
    var backend: AssistantBackend = .api
    /// Ollama base URL (OpenAI-style host). Empty by default — the user points this at
    /// their own Ollama server when they enable the assistant.
    var baseURL: String = ""
    var model: String = "qwen2.5:7b-instruct"
    /// Use the LLM to catch phishing/sextortion/scams the Bayesian filter misses.
    var spamDetection: Bool = true
    /// How the assistant acts on its verdicts. Defaults to Confirm first — safe
    /// (nothing moves without approval) but actionable.
    var mode: AssistantMode = .confirmFirst
    /// Legacy free-text corrections (pre-0.0.39) — global guidance, still
    /// injected as fallback filler. New corrections land in
    /// `structuredCorrections`; these age out as the cap favors matches.
    var corrections: [String] = []
    /// Structured user corrections (0.0.39 spam learning): matched to the mail
    /// being judged by sender, then domain, at prompt-build time. Newest last;
    /// capped when injected.
    var structuredCorrections: [AssistantCorrection] = []
    /// Generate a one-line, notification-style summary of each message (Apple-style).
    /// For scanned mail it rides along in the spam-classification call (no extra cost);
    /// for trusted senders (spam scan skipped) it's a separate summary-only call.
    var summaries: Bool = false
    /// Model to use for summaries. Empty = use the same model as spam detection (`model`),
    /// which keeps summaries free (one combined call). Set a different — e.g. cheaper —
    /// model to summarize with it instead; scanned mail then costs a second call.
    var summaryModel: String = ""
    /// Max characters of message text one scan call may carry (body snippet;
    /// thread context rides on top and is dropped first under pressure). The
    /// default is sized for Apple Intelligence's on-device session window —
    /// 4,096 tokens SHARED by the instructions, the content, and the response —
    /// so no fixed number is provably safe: when a provider still reports an
    /// overflow, the classifier retries with progressively less content
    /// (LLMClassifier.chatFittingWindow). Server models with bigger windows can
    /// raise this for richer judgments and summaries.
    var scanCharLimit: Int = LLMConfig.defaultScanCharLimit
    static let defaultScanCharLimit = 2_000
    /// Settings bounds: below the floor the model has nothing to judge; the
    /// ceiling is what `cleanBody` retains before budgeting even applies.
    static let scanCharLimitRange = 500...12_000

    static let `default` = LLMConfig()

    /// The single dormancy gate (BETA.md Gate B): AI surfaces render and model
    /// calls fire only when the assistant is switched on AND its default
    /// engine has what it needs. Everything else must work with zero AI setup.
    var isConfigured: Bool {
        guard enabled else { return false }
        if let p = provider(withID: defaultProviderID) { return p.isReady }
        if backend == .appleIntelligence { return true }   // no endpoint to point at
        return !baseURL.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: - AI Providers

    /// Additional named engines beyond the built-in assistant engine above
    /// (the `backend`/`baseURL`/`model` trio, which remains the zero-setup
    /// path): more Ollama boxes, OpenAI-compatible endpoints, the Claude API.
    /// Each AI task resolves: its own override → the default provider → the
    /// built-in engine. API keys live in the Keychain (`AIProviderKeyStore`),
    /// never in this file.
    var providers: [AIProvider] = []
    /// Default engine for every task without an explicit override.
    /// nil = the built-in assistant engine.
    var defaultProviderID: UUID? = nil
    /// Per-task overrides. nil = follow the default.
    var detectionProviderID: UUID? = nil   // spam screening, flocks, metadata
    var summaryProviderID: UUID? = nil
    var composeProviderID: UUID? = nil
    var translateProviderID: UUID? = nil   // reader + compose Translate verbs

    // MARK: - Writing style (learned from sent mail)

    /// Master switch for writing-style learning. On = a per-account sketch is
    /// built from sent mail and colors compose prompts; off = no analysis
    /// runs and no sketch reaches any prompt.
    var styleLearning: Bool = true
    /// HOW the sketch is built. nil = on this Mac — the deterministic local
    /// analyzer, zero egress (the default and the selling point). A provider
    /// id = that model reads sent-mail excerpts and writes a richer profile —
    /// an explicit opt-in to sending sent mail to that provider. Unlike the
    /// task overrides above, nil does NOT fall through to the default
    /// provider: "no choice" must stay "nothing leaves".
    var styleProviderID: UUID? = nil

    /// The style-analysis provider — deliberately no default-provider
    /// fallback (see `styleProviderID`).
    var styleProvider: AIProvider? { provider(withID: styleProviderID) }

    /// Deterministic ids for providers synthesized from the legacy engine
    /// fields, so re-running the migration before the first save can't churn
    /// identities (and task assignments stay stable across launches).
    static let migratedAppleProviderID = UUID(uuidString: "A11E0000-0000-4000-8000-000000000001")!
    static let migratedServerProviderID = UUID(uuidString: "A11E0000-0000-4000-8000-000000000002")!
    static let migratedSummaryProviderID = UUID(uuidString: "A11E0000-0000-4000-8000-000000000003")!
    static let migratedComposeProviderID = UUID(uuidString: "A11E0000-0000-4000-8000-000000000004")!

    /// Express the legacy engine (`backend`/`baseURL`/`model` + the per-task
    /// model overrides) as provider-list entries, so the Settings list always
    /// shows Apple Intelligence plus whatever server the user had configured
    /// (owner ruling 2026-08-10: one roster, no separate Engine section).
    /// Runs only when `providers` is empty — a config that has saved a roster
    /// is authoritative. Dormancy semantics are preserved exactly: the default
    /// stays unset when the legacy engine was an API backend without a URL.
    mutating func migrateLegacyEngineIntoProviders() {
        guard providers.isEmpty else { return }
        var apple = AIProvider(id: Self.migratedAppleProviderID)
        apple.kind = .appleIntelligence
        apple.name = "Apple Intelligence"
        providers.append(apple)

        var server: AIProvider?
        if !baseURL.trimmingCharacters(in: .whitespaces).isEmpty {
            var s = AIProvider(id: Self.migratedServerProviderID)
            s.kind = .ollama
            s.name = "Ollama"
            s.baseURL = baseURL
            s.model = model
            providers.append(s)
            server = s
        }
        defaultProviderID = backend == .appleIntelligence ? apple.id : server?.id

        if summariesUseSeparateModel, server != nil {
            var s = AIProvider(id: Self.migratedSummaryProviderID)
            s.kind = .ollama
            s.name = "Ollama — summaries"
            s.baseURL = baseURL
            s.model = summaryModel
            providers.append(s)
            summaryProviderID = s.id
        }
        if let legacyCompose = composeBackend {
            if legacyCompose == .appleIntelligence {
                composeProviderID = apple.id
            } else if server != nil {
                if !composeModel.isEmpty, composeModel != model {
                    var s = AIProvider(id: Self.migratedComposeProviderID)
                    s.kind = .ollama
                    s.name = "Ollama — compose"
                    s.baseURL = baseURL
                    s.model = composeModel
                    providers.append(s)
                    composeProviderID = s.id
                } else {
                    composeProviderID = server?.id
                }
            }
        }
    }

    func provider(withID id: UUID?) -> AIProvider? {
        id.flatMap { pid in providers.first { $0.id == pid } }
    }

    /// A task's provider after fallback — nil means "use the built-in engine".
    func resolvedProvider(for taskOverride: UUID?) -> AIProvider? {
        provider(withID: taskOverride) ?? provider(withID: defaultProviderID)
    }

    /// The chat engine for one provider. `modelOverride` serves the
    /// per-workflow model choice; on-device has one model, so it only
    /// applies to the URL-based kinds.
    func makeClient(for provider: AIProvider, modelOverride: String? = nil) -> any LLMChatting {
        let chosenModel = modelOverride ?? provider.model
        switch provider.kind {
        case .appleIntelligence:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) { return AppleIntelligenceClient() }
            #endif
            return LLMClient(baseURL: baseURL, model: model)   // pre-26 fallback: built-in engine
        case .ollama:
            return LLMClient(baseURL: provider.baseURL, model: chosenModel)
        case .openAICompatible:
            return OpenAIChatClient(baseURL: provider.baseURL, model: chosenModel,
                                    apiKey: AIProviderKeyStore.read(provider.id))
        case .anthropic:
            return AnthropicChatClient(baseURL: provider.baseURL, model: chosenModel,
                                       apiKey: AIProviderKeyStore.read(provider.id))
        }
    }

    /// The built-in assistant engine (legacy `backend` trio) with a model choice.
    private func makeBuiltInClient(model chosenModel: String) -> any LLMChatting {
        if backend == .appleIntelligence {
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) { return AppleIntelligenceClient() }
            #endif
        }
        return LLMClient(baseURL: baseURL, model: chosenModel)
    }

    /// The chat engine for classification (and combined-call summaries).
    func makeClient() -> any LLMChatting {
        if let p = resolvedProvider(for: detectionProviderID) { return makeClient(for: p) }
        return makeBuiltInClient(model: model)
    }

    /// The engine for a workflow `llm` action's chosen model. Workflows run
    /// on the DEFAULT engine; the per-workflow model choice applies wherever
    /// the engine can host more than one model.
    func makeWorkflowClient(model chosenModel: String) -> any LLMChatting {
        if let p = resolvedProvider(for: nil) {
            return p.kind == .appleIntelligence ? makeClient(for: p)
                                                : makeClient(for: p, modelOverride: chosenModel)
        }
        if backend == .appleIntelligence { return makeBuiltInClient(model: model) }
        return makeBuiltInClient(model: chosenModel)
    }

    /// The engine for summary/metadata calls. On the built-in engine the
    /// legacy `summaryModel` override still applies.
    func makeSummaryClient() -> any LLMChatting {
        if let p = resolvedProvider(for: summaryProviderID) { return makeClient(for: p) }
        return makeBuiltInClient(model: effectiveSummaryModel)
    }

    // MARK: - Compose assist (writing help)

    /// Compose-assist engine override. nil = the assistant's backend. Exists
    /// because writing is harder than screening: the on-device model that
    /// classifies spam acceptably measurably fumbles rewrites (2026-08-10
    /// harness), so compose can point at a stronger server model while spam
    /// scanning stays wherever it is — or vice versa.
    var composeBackend: AssistantBackend? = nil
    /// Model for compose-assist calls (API backend only). Empty = the
    /// assistant's model — the `summaryModel` convention.
    var composeModel: String = ""

    /// The backend compose actually uses.
    var effectiveComposeBackend: AssistantBackend { composeBackend ?? backend }
    /// The model compose actually uses (meaningful for the API backend only).
    var effectiveComposeModel: String { composeModel.isEmpty ? model : composeModel }

    /// The engine for compose-assist calls: provider override first, then
    /// the legacy built-in compose path (`composeBackend`/`composeModel`).
    func makeComposeClient() -> any LLMChatting {
        if let p = resolvedProvider(for: composeProviderID) { return makeClient(for: p) }
        if effectiveComposeBackend == .appleIntelligence {
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) { return AppleIntelligenceClient() }
            #endif
        }
        return LLMClient(baseURL: baseURL, model: effectiveComposeModel)
    }

    /// Compose assist obeys the same dormancy gate as everything else, plus
    /// its own engine must be reachable: an API compose override with no
    /// endpoint URL stays dormant rather than erroring on click.
    var isComposeConfigured: Bool {
        guard isConfigured else { return false }
        if let p = resolvedProvider(for: composeProviderID) { return p.isReady }
        if effectiveComposeBackend == .appleIntelligence { return true }
        return !baseURL.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: - Translation (reader + compose Translate verbs)

    /// The engine for translation calls: task override → default → built-in.
    func makeTranslateClient() -> any LLMChatting {
        if let p = resolvedProvider(for: translateProviderID) { return makeClient(for: p) }
        return makeBuiltInClient(model: model)
    }

    /// Same dormancy shape as compose: the translate surfaces render only
    /// when their engine is actually reachable.
    var isTranslateConfigured: Bool {
        guard isConfigured else { return false }
        if let p = resolvedProvider(for: translateProviderID) { return p.isReady }
        if backend == .appleIntelligence { return true }
        return !baseURL.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Free-text STYLE guidance for summaries ("max 10 words; always include
    /// dollar amounts"). Appended to the summary prompts as marked user
    /// preference — the app-owned contract (JSON format, length ceiling, the
    /// analysis/summary firewall) always wins over it. Editable in Settings ▸
    /// Assistant and, like everything here, via the Advanced raw-JSON pane.
    var summaryStyle: String = ""
    /// Standing free-text guidance for spam judging ("mail from *.mydomain.net
    /// is my own infrastructure — never spam"). Injected alongside the learned
    /// corrections; never changes the output format.
    var spamGuidance: String = ""

    /// The effective summary model — falls back to the detection model when unset.
    var effectiveSummaryModel: String { summaryModel.isEmpty ? model : summaryModel }
    /// Whether summaries need their own model call (a distinct model was chosen).
    var summariesUseSeparateModel: Bool { !summaryModel.isEmpty && summaryModel != model }

    enum CodingKeys: String, CodingKey {
        case enabled, backend, baseURL, model, spamDetection, mode, corrections, structuredCorrections, summaries, summaryModel, summaryStyle, spamGuidance, scanCharLimit, composeBackend, composeModel, providers, defaultProviderID, detectionProviderID, summaryProviderID, composeProviderID, translateProviderID, styleLearning, styleProviderID
    }
    private enum LegacyKeys: String, CodingKey { case observeOnly }   // migrate the old bool
    init() { migrateLegacyEngineIntoProviders() }   // Apple Intelligence is always listed
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        backend = try c.decodeIfPresent(AssistantBackend.self, forKey: .backend) ?? .api
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? LLMConfig.default.baseURL
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? LLMConfig.default.model
        spamDetection = try c.decodeIfPresent(Bool.self, forKey: .spamDetection) ?? true
        corrections = try c.decodeIfPresent([String].self, forKey: .corrections) ?? []
        structuredCorrections = try c.decodeIfPresent([AssistantCorrection].self, forKey: .structuredCorrections) ?? []
        summaries = try c.decodeIfPresent(Bool.self, forKey: .summaries) ?? false
        summaryModel = try c.decodeIfPresent(String.self, forKey: .summaryModel) ?? ""
        scanCharLimit = (try c.decodeIfPresent(Int.self, forKey: .scanCharLimit) ?? LLMConfig.defaultScanCharLimit)
            .clamped(to: LLMConfig.scanCharLimitRange)
        summaryStyle = try c.decodeIfPresent(String.self, forKey: .summaryStyle) ?? ""
        spamGuidance = try c.decodeIfPresent(String.self, forKey: .spamGuidance) ?? ""
        composeBackend = try c.decodeIfPresent(AssistantBackend.self, forKey: .composeBackend)
        composeModel = try c.decodeIfPresent(String.self, forKey: .composeModel) ?? ""
        providers = try c.decodeIfPresent([AIProvider].self, forKey: .providers) ?? []
        defaultProviderID = try c.decodeIfPresent(UUID.self, forKey: .defaultProviderID)
        detectionProviderID = try c.decodeIfPresent(UUID.self, forKey: .detectionProviderID)
        summaryProviderID = try c.decodeIfPresent(UUID.self, forKey: .summaryProviderID)
        composeProviderID = try c.decodeIfPresent(UUID.self, forKey: .composeProviderID)
        translateProviderID = try c.decodeIfPresent(UUID.self, forKey: .translateProviderID)
        styleLearning = try c.decodeIfPresent(Bool.self, forKey: .styleLearning) ?? true
        styleProviderID = try c.decodeIfPresent(UUID.self, forKey: .styleProviderID)
        if let m = try c.decodeIfPresent(AssistantMode.self, forKey: .mode) {
            mode = m
        } else if let observe = try? decoder.container(keyedBy: LegacyKeys.self)
                    .decodeIfPresent(Bool.self, forKey: .observeOnly) {
            mode = observe ? .previewOnly : .fullAuto   // migrate old observeOnly
        } else {
            mode = .confirmFirst
        }
        migrateLegacyEngineIntoProviders()   // no-op once a roster has been saved
    }
}

/// One user correction of the assistant, structured so prompt-building can
/// match it to the mail being judged: exact sender first, then same domain.
/// Created when a user spam/not-spam decision contradicts the model's verdict.
struct AssistantCorrection: Codable, Equatable {
    /// Lowercased sender address the correction is about.
    var sender: String
    /// The sender's domain, precomputed for domain matching.
    var domain: String
    /// The user's ruling: this mail IS spam (true) or is legitimate (false).
    var isSpam: Bool
    /// The corrected message's subject — the "mail like this" example.
    var subject: String
    var reason: String?
    var date: Date

    /// The sentence injected into the system prompt (same shape the legacy
    /// free-text corrections used).
    var guidance: String {
        let base = isSpam
            ? "Mail like “\(subject)” from \(sender) is spam."
            : "Mail like “\(subject)” from \(sender) is legitimate — do NOT mark it spam."
        guard let reason, !reason.isEmpty else { return base }
        return "\(base) Reason: \(reason)"
    }
}

extension Comparable {
    /// The value pinned into `range` — shared by config decode and the Settings
    /// field so an out-of-bounds scan limit can't arrive from either door.
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

/// One recorded LLM decision, shown in the Assistant Activity view so the user can
/// always see exactly what the model did and why (and that it's optional/auditable).
struct LLMActivity: Codable, Identifiable {
    var id: UUID = UUID()
    let date: Date
    let from: String
    let subject: String
    /// The reviewed message's Message-ID, so verdicts can be shown inline in the
    /// message list. Optional for back-compat / errors.
    var messageID: String? = nil
    let model: String
    var verdict: String          // "spam" | "ham" | "trusted" | "abstain" (the model declined the content — not a decision) | "summary" | "error" (mutable: a user spam/not-spam decision overrides the model)
    let confidence: Double?
    let category: String?
    let reason: String?
    let latencyMs: Int?
    /// Whether this verdict actually changed the mail (false in preview/confirm —
    /// logged but not acted on). Optional for back-compat.
    var applied: Bool? = nil
    /// In Confirm-first mode, whether the user has handled this flag (approved or
    /// dismissed). nil/false + spam verdict = still awaiting review.
    var resolved: Bool? = nil
    /// True when `verdict` is the USER's explicit spam/not-spam decision — ground
    /// truth. An automatic verdict must never replace it (`LLMActivityLog.record`
    /// enforces this; the notmuch side is the `llm-user` tag). nil for back-compat.
    var userDecided: Bool? = nil
    /// What became of the message *outside* the assistant (trashed, archived, moved,
    /// filed as spam from the list). When set, the row reads as struck-through with
    /// this label, so the log reflects reality. nil = still where the assistant left it.
    var outcome: String? = nil
    /// The raw response the model returned (the JSON, or the unparseable text on an
    /// error). Surfaced via the row's {} button so you can see exactly what it said.
    var raw: String? = nil
    /// One-line, notification-style summary of the message (Apple-style), when the
    /// summaries option is on. nil = not generated.
    var summary: String? = nil
    /// The canonical MailKind slug (e.g. "receipt") for NON-spam mail — the durable
    /// watermark behind the `kind/<slug>` notmuch tag (the Flocks). nil for spam and
    /// for pre-taxonomy entries (the backlog migration fills those from `category`).
    var kind: String? = nil
    /// True when the USER explicitly chose this message's Flock (the `kind-user` tag) —
    /// ground truth; no automatic pass may overwrite it. nil = automatic / back-compat.
    var kindUserDecided: Bool? = nil
}
