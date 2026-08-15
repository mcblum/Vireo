import Foundation

/// Learns how the user writes from their OWN sent mail — locally and
/// deterministically. No model call, no bytes off-machine: the analyzer is
/// plain text statistics over notmuch's copy of the Sent folder, distilled
/// into one compact sentence ("the sketch") that compose-assist prompts
/// append so drafts come out sounding like the user, not like a model
/// (Spark's "My Writing Style", minus their cloud).
///
/// Sketches are per SENDING ADDRESS — the voice on a work account is not the
/// voice on a personal one. Built lazily when a composer opens, cached in the
/// support directory, refreshed when a month old.

/// The distilled style for one sending address. Codable for the SQLite store
/// (AssistStore.style_sketches).
struct WritingStyleSketch: Codable, Equatable {
    var greeting: String?        // "Hey <name>," — most common opener form
    var signoff: String?         // "Thanks," — most common closer
    var traits: [String]         // rendered observations, already prose
    var sampleCount: Int
    var builtAt: Date
    /// A model-written profile (the opt-in provider path). When set it IS the
    /// sketch; the deterministic fields above stay empty.
    var modelLine: String?
    /// What built this sketch: "local" (deterministic analyzer) or the
    /// provider's UUID string — so changing the Settings choice retriggers a
    /// build instead of serving a sketch of the other kind.
    var source: String = "local"

    /// The one line prompts consume. Empty when nothing was learned.
    var line: String {
        if let modelLine, !modelLine.isEmpty { return modelLine }
        var parts: [String] = []
        if let greeting { parts.append("They usually open with \"\(greeting)\"") }
        if let signoff { parts.append("close with \"\(signoff)\"") }
        var sentence = parts.joined(separator: " and ")
        if !sentence.isEmpty { sentence += ". " }
        sentence += traits.joined(separator: "; ")
        return sentence.trimmingCharacters(in: .whitespaces)
    }

    private enum CodingKeys: String, CodingKey {
        case greeting, signoff, traits, sampleCount, builtAt, modelLine, source
    }
    init(greeting: String?, signoff: String?, traits: [String], sampleCount: Int,
         builtAt: Date, modelLine: String? = nil, source: String = "local") {
        self.greeting = greeting
        self.signoff = signoff
        self.traits = traits
        self.sampleCount = sampleCount
        self.builtAt = builtAt
        self.modelLine = modelLine
        self.source = source
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        greeting = try c.decodeIfPresent(String.self, forKey: .greeting)
        signoff = try c.decodeIfPresent(String.self, forKey: .signoff)
        traits = try c.decodeIfPresent([String].self, forKey: .traits) ?? []
        sampleCount = try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 0
        builtAt = try c.decodeIfPresent(Date.self, forKey: .builtAt) ?? .distantPast
        modelLine = try c.decodeIfPresent(String.self, forKey: .modelLine)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "local"
    }
}

/// The pure analysis — every function static and deterministic so tests pin
/// the whole pipeline on fixture bodies.
enum WritingStyleAnalyzer {

    /// Sent mail below this count says nothing reliable about style.
    nonisolated static let minimumSamples = 5

    /// Bodies → sketch. `nil` when there aren't enough usable samples.
    nonisolated static func sketch(fromBodies bodies: [String],
                                   builtAt: Date = Date()) -> WritingStyleSketch? {
        let cleaned = bodies.map(ownWords).filter { $0.count >= 20 }
        guard cleaned.count >= minimumSamples else { return nil }

        return WritingStyleSketch(greeting: dominantForm(cleaned.compactMap(greetingForm)),
                                  signoff: dominantForm(cleaned.compactMap(signoffForm)),
                                  traits: traits(of: cleaned),
                                  sampleCount: cleaned.count,
                                  builtAt: builtAt)
    }

    /// Strip everything that isn't the user's own voice: quoted lines, the
    /// attribution line above them, forwarded blocks, and the signature.
    nonisolated static func ownWords(_ body: String) -> String {
        var kept: [String] = []
        for line in body.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Everything from an attribution / forward marker / sig delimiter
            // down belongs to someone else (or is boilerplate).
            if trimmed.range(of: #"^On .{4,80} wrote:$"#, options: .regularExpression) != nil { break }
            if trimmed.hasPrefix("Begin forwarded message") { break }
            if trimmed.hasPrefix("---------- Forwarded message") { break }
            if trimmed == "--" || trimmed == "-- " { break }
            if trimmed.hasPrefix(">") { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first line as a greeting FORM — the name replaced with a
    /// placeholder so "Hey Priya," and "Hey Sam," count as the same habit.
    nonisolated static func greetingForm(_ text: String) -> String? {
        guard let first = text.components(separatedBy: "\n").first?
            .trimmingCharacters(in: .whitespaces), first.count <= 40 else { return nil }
        let words = first.components(separatedBy: " ").filter { !$0.isEmpty }
        guard let opener = words.first else { return nil }
        let known = ["hi", "hey", "hello", "dear", "greetings", "morning", "afternoon", "evening", "good"]
        let bare = opener.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",!"))
        guard known.contains(bare) else { return nil }
        // Trailing punctuation stays part of the habit ("Hey Priya —" vs "Hi Priya,").
        let tail = first.hasSuffix("!") ? "!" : (first.hasSuffix(",") ? "," : "")
        if words.count == 1 { return opener.hasSuffix(",") || opener.hasSuffix("!") ? first : nil }
        // "Good morning Priya," keeps its two-word opener.
        let openerWords = bare == "good" && words.count >= 3 ? 2 : 1
        let head = words.prefix(openerWords).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ",!"))
        return "\(head) <name>\(tail)"
    }

    /// A closing habit from the last few lines: "Thanks," "Best," "Cheers!" —
    /// short, conventional, and NOT a sentence.
    nonisolated static func signoffForm(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let known = ["thanks", "thank you", "best", "cheers", "regards", "best regards",
                     "kind regards", "warm regards", "talk soon", "take care", "warmly",
                     "sincerely", "later", "thanks again", "much appreciated"]
        for line in lines.suffix(3) where line.count <= 20 {
            let bare = line.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",!."))
            if known.contains(bare) { return line }
        }
        return nil
    }

    /// The most common form, but only when it's an actual habit — present in
    /// at least a quarter of the samples it could have appeared in.
    nonisolated static func dominantForm(_ forms: [String]) -> String? {
        guard !forms.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for f in forms { counts[f, default: 0] += 1 }
        guard let (form, count) = counts.max(by: { $0.value < $1.value }),
              count >= 2, count * 4 >= forms.count else { return nil }
        return form
    }

    /// Measured habits rendered as prose the prompt can append directly.
    nonisolated static func traits(of cleaned: [String]) -> [String] {
        var out: [String] = []
        let all = cleaned.joined(separator: "\n")
        let words = all.split(whereSeparator: { $0 == " " || $0 == "\n" })
        guard !words.isEmpty else { return out }

        // Message length: words per mail.
        let avgWords = words.count / cleaned.count
        if avgWords < 60 { out.append("They keep emails brief") }
        else if avgWords > 200 { out.append("They write long-form emails") }

        // Sentence rhythm: words per sentence.
        let sentences = all.components(separatedBy: CharacterSet(charactersIn: ".!?"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 2 }
        if !sentences.isEmpty {
            let perSentence = words.count / sentences.count
            if perSentence <= 11 { out.append("sentences are short and direct") }
            else if perSentence >= 20 { out.append("sentences run long and flowing") }
        }

        // Contractions per 100 words.
        let contractions = matches(#"\b\w+['’](t|s|re|ll|ve|d|m)\b"#, in: all)
        let per100 = Double(contractions) * 100 / Double(words.count)
        if per100 >= 1.5 { out.append("they use contractions freely") }
        else if per100 < 0.3 { out.append("they avoid contractions (formal register)") }

        // Exclamation habit: average per mail.
        let bangs = all.filter { $0 == "!" }.count
        if Double(bangs) / Double(cleaned.count) >= 0.6 { out.append("exclamation points are common") }

        // Emoji presence.
        if all.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) {
            out.append("they occasionally use emoji")
        }
        return out
    }

    private nonisolated static func matches(_ pattern: String, in text: String) -> Int {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return re.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }
}

/// Builds and stores sketches — in `assist.sqlite` (AssistStore), keyed by
/// lowercased sending address; a sketch refreshes when it turns a month old,
/// or when the Settings choice of HOW to build it changed. All notmuch work
/// rides `lane: .background` — building style is never a user gesture.
///
/// Two build paths, chosen in Settings (`LLMConfig.styleProviderID`):
/// - nil (default): the deterministic local analyzer above — zero egress.
/// - a provider: sent-mail excerpts go to THAT model, which writes a richer
///   profile. Explicit opt-in; nil never falls through to the default
///   provider. `LLMConfig.styleLearning` is the master off-switch: off means
///   no analysis runs and `sketchLine` returns nothing.
@MainActor
final class WritingStyleEngine: ObservableObject {

    private let notmuch: NotmuchClient
    private let store: AssistStore
    private let config: () -> LLMConfig
    @Published private(set) var sketches: [String: WritingStyleSketch] = [:]
    private var inFlight: Set<String> = []
    private var loaded = false

    /// Test seam for the provider path — swapped for a fake chat client.
    var makeStyleClient: (LLMConfig, AIProvider) -> any LLMChatting = { cfg, p in cfg.makeClient(for: p) }

    nonisolated static let sampleLimit = 60
    nonisolated static let refreshAfter: TimeInterval = 30 * 24 * 3600
    /// The provider path sends at most this many excerpts, each capped.
    nonisolated static let modelSampleCount = 8
    nonisolated static let modelSampleChars = 600

    init(notmuch: NotmuchClient, store: AssistStore = AssistStore(),
         config: @escaping () -> LLMConfig = { .default }) {
        self.notmuch = notmuch
        self.store = store
        self.config = config
    }

    /// The prompt line for this address, if a sketch exists AND style
    /// learning is on. Never builds.
    func sketchLine(for address: String?) -> String? {
        guard config().styleLearning else { return nil }
        loadIfNeeded()
        guard let key = address?.lowercased(),
              let sketch = sketches[key] else { return nil }
        let line = sketch.line
        return line.isEmpty ? nil : line
    }

    /// What "how it's built" is currently selected, as a sketch `source` tag.
    private var desiredSource: String {
        config().styleProvider.map(\.id.uuidString) ?? "local"
    }

    /// Pure staleness rule, pinned by tests: rebuild when there is no sketch,
    /// the sketch is a month old, or it was built by the OTHER path.
    nonisolated static func needsRebuild(_ sketch: WritingStyleSketch?,
                                         desiredSource: String, now: Date) -> Bool {
        guard let sketch else { return true }
        if sketch.source != desiredSource { return true }
        return now.timeIntervalSince(sketch.builtAt) >= refreshAfter
    }

    /// Kick a background build when this address has no fresh sketch — called
    /// when a composer opens, so the sketch is ready by the first sparkle.
    func ensureSketch(for address: String?) {
        guard config().styleLearning else { return }
        loadIfNeeded()
        guard let key = address?.lowercased(), !key.isEmpty,
              !inFlight.contains(key) else { return }
        guard Self.needsRebuild(sketches[key], desiredSource: desiredSource, now: Date()) else { return }
        inFlight.insert(key)
        Task { [weak self] in
            await self?.build(for: key)
            self?.inFlight.remove(key)
        }
    }

    /// Settings' "Relearn" button: drop what's stored and build fresh.
    func rebuild(for address: String?) {
        guard let key = address?.lowercased(), !key.isEmpty else { return }
        loadIfNeeded()
        sketches[key] = nil
        store.deleteSketch(for: key)
        ensureSketch(for: key)
    }

    private func build(for address: String) async {
        let selector = "tag:sent and from:\"\(address)\""
        guard let ids = try? await notmuch.messageIDs(matching: selector,
                                                      limit: Self.sampleLimit,
                                                      lane: .background) else { return }
        var bodies: [String] = []
        for id in ids {
            guard let m = try? await notmuch.show(messageID: id, lane: .background),
                  !m.isHTML || !m.body.isEmpty else { continue }
            // HTML sent mail still carries the user's words — flatten crudely
            // by dropping tags; the analyzer's own-words pass does the rest.
            bodies.append(m.isHTML ? Self.flattenHTML(m.body) : m.body)
        }
        let cfg = config()
        let sketch: WritingStyleSketch?
        if let provider = cfg.styleProvider {
            sketch = await modelSketch(fromBodies: bodies, provider: provider, config: cfg)
        } else {
            sketch = WritingStyleAnalyzer.sketch(fromBodies: bodies)
        }
        guard let sketch else {
            NSLog("style: %@ — %d sent samples, not enough signal", address, bodies.count)
            return
        }
        sketches[address] = sketch
        store.saveSketch(sketch, for: address)
        NSLog("style: %@ — sketch (%@) from %d mails: %@",
              address, sketch.source == "local" ? "local" : "model", sketch.sampleCount, sketch.line)
    }

    /// The opt-in provider path: a few own-words excerpts go to the assigned
    /// model, which writes ONE compact profile sentence.
    private func modelSketch(fromBodies bodies: [String], provider: AIProvider,
                             config cfg: LLMConfig) async -> WritingStyleSketch? {
        let samples = bodies.map(WritingStyleAnalyzer.ownWords)
            .filter { $0.count >= 20 }
            .prefix(Self.modelSampleCount)
            .map { String($0.prefix(Self.modelSampleChars)) }
        guard samples.count >= WritingStyleAnalyzer.minimumSamples else { return nil }
        let system = "You analyze how one person writes email. From the samples, describe their style in ONE compact sentence (under 60 words): typical greeting, sign-off, sentence rhythm, formality, and quirks worth imitating. Return only that sentence — no preamble, no list."
        let user = samples.joined(separator: "\n---\n")
        let client = makeStyleClient(cfg, provider)
        guard let raw = try? await client.chat(system: system, user: user,
                                               jsonFormat: false, schema: nil, timeout: 60) else { return nil }
        let line = ComposeAssistEngine.sanitize(raw)
        guard !line.isEmpty else { return nil }
        return WritingStyleSketch(greeting: nil, signoff: nil, traits: [],
                                  sampleCount: samples.count, builtAt: Date(),
                                  modelLine: line, source: provider.id.uuidString)
    }

    /// Tag stripper for sent HTML — good enough for statistics, never shown.
    nonisolated static func flattenHTML(_ html: String) -> String {
        var text = html
        for block in ["</p>", "</div>", "<br>", "<br/>", "<br />"] {
            text = text.replacingOccurrences(of: block, with: "\n", options: .caseInsensitive)
        }
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
        return text
    }

    // MARK: - Persistence (AssistStore / assist.sqlite)

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        importLegacyJSONIfPresent()
        sketches = store.allSketches()
    }

    /// One-shot import from the short-lived `writing-style.json` cache (the
    /// pre-SQLite home, 2026-08-15 morning builds only) — read, migrate,
    /// remove.
    private func importLegacyJSONIfPresent() {
        let url = BundledTools.supportDirectory.appendingPathComponent("writing-style.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: WritingStyleSketch].self, from: data)
        else { return }
        for (address, sketch) in decoded { store.saveSketch(sketch, for: address) }
        try? FileManager.default.removeItem(at: url)
    }
}
