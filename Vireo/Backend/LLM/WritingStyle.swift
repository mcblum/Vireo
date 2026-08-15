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

/// The distilled style for one sending address. Codable for the disk cache.
struct WritingStyleSketch: Codable, Equatable {
    var greeting: String?        // "Hey <name>," — most common opener form
    var signoff: String?         // "Thanks," — most common closer
    var traits: [String]         // rendered observations, already prose
    var sampleCount: Int
    var builtAt: Date

    /// The one line prompts consume. Empty when nothing was learned.
    var line: String {
        var parts: [String] = []
        if let greeting { parts.append("They usually open with \"\(greeting)\"") }
        if let signoff { parts.append("close with \"\(signoff)\"") }
        var sentence = parts.joined(separator: " and ")
        if !sentence.isEmpty { sentence += ". " }
        sentence += traits.joined(separator: "; ")
        return sentence.trimmingCharacters(in: .whitespaces)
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

/// Builds and caches sketches. One JSON file in the support directory keyed by
/// lowercased sending address; a sketch refreshes when it turns a month old.
/// All notmuch work rides `lane: .background` — building style is never a
/// user gesture.
@MainActor
final class WritingStyleEngine: ObservableObject {

    private let notmuch: NotmuchClient
    private let directory: URL?
    @Published private(set) var sketches: [String: WritingStyleSketch] = [:]
    private var inFlight: Set<String> = []
    private var loaded = false

    nonisolated static let sampleLimit = 60
    nonisolated static let refreshAfter: TimeInterval = 30 * 24 * 3600

    init(notmuch: NotmuchClient, directory: URL? = nil) {
        self.notmuch = notmuch
        self.directory = directory
    }

    /// The prompt line for this address, if a sketch exists. Never builds.
    func sketchLine(for address: String?) -> String? {
        loadIfNeeded()
        guard let key = address?.lowercased(),
              let sketch = sketches[key] else { return nil }
        let line = sketch.line
        return line.isEmpty ? nil : line
    }

    /// Kick a background build when this address has no fresh sketch — called
    /// when a composer opens, so the sketch is ready by the first sparkle.
    func ensureSketch(for address: String?) {
        loadIfNeeded()
        guard let key = address?.lowercased(), !key.isEmpty,
              !inFlight.contains(key) else { return }
        if let existing = sketches[key],
           Date().timeIntervalSince(existing.builtAt) < Self.refreshAfter { return }
        inFlight.insert(key)
        Task { [weak self] in
            await self?.build(for: key)
            self?.inFlight.remove(key)
        }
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
        guard let sketch = WritingStyleAnalyzer.sketch(fromBodies: bodies) else {
            NSLog("style: %@ — %d sent samples, not enough signal", address, bodies.count)
            return
        }
        sketches[address] = sketch
        save()
        NSLog("style: %@ — sketch from %d mails: %@", address, sketch.sampleCount, sketch.line)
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

    // MARK: - Disk cache

    private var cacheURL: URL {
        (directory ?? BundledTools.supportDirectory).appendingPathComponent("writing-style.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: WritingStyleSketch].self, from: data)
        else { return }
        sketches = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(sketches) else { return }
        try? data.write(to: cacheURL, options: .atomic)
    }
}
