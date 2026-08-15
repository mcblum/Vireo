import SwiftUI

/// Reader-side translation — Spark's AI Translate, Vireo-shaped, ANCHORED:
/// a translated message's block renders the translation in place of its body
/// (a text swap at the `htmlFor` seam — the render pipeline never changes),
/// with a slim strip on the block naming the language and offering "Show
/// original". Results are stored in `assist.sqlite` per (message, language),
/// so a translated message reads as translated on every revisit — including
/// message #3 of a thread while the whole thread is showing (owner ruling
/// 2026-08-15: anchor inline, "not such a huge lift" — hence the swap, not a
/// per-message overlay). The band above the conversation now handles ONLY
/// in-flight progress and errors.
@MainActor
final class MessageTranslationEngine: ObservableObject {

    struct Translation: Equatable {
        let messageID: String
        let language: String
        let text: String
        let engine: String
        let cached: Bool
    }

    enum Phase: Equatable {
        case idle
        case running(String)         // language, for the band's spinner line
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// Bumped on every display mutation (swap in, revert, re-show) — the
    /// reader observes it and re-evaluates `htmlFor`.
    @Published private(set) var displayVersion = 0

    /// Test seam — swapped for a fake so tests never build a client.
    var makeClient: (LLMConfig) -> any LLMChatting = { $0.makeTranslateClient() }

    private let store: AssistStore
    private var task: Task<Void, Never>?
    /// Blocks currently rendering their translation.
    private var shown: [String: Translation] = [:]
    /// Blocks the user flipped back to the original this session — auto-show
    /// must respect that until they ask again.
    private var reverted: Set<String> = []
    /// Store-lookup memo, fillable during view evaluation (deliberately NOT
    /// published — reads never re-render).
    private var probed: [String: Translation?] = [:]

    /// Whole emails, not scan snippets — but still bounded: past this the
    /// input is cut with an honest marker (`ComposeAssistEngine.truncate`).
    nonisolated static let inputCap = 12_000

    init(store: AssistStore = AssistStore()) {
        self.store = store
    }

    nonisolated static func prompts(language: String, text: String) -> (system: String, user: String) {
        let system = "You translate email. Translate the email into \(language). Keep the meaning and tone exactly; preserve paragraph breaks; return ONLY the translation — no preamble, no notes."
        return (system, ComposeAssistEngine.truncate(text, to: inputCap))
    }

    /// What the model reads: the SANITIZER's readable flattening — the same
    /// pass that builds a forward's text/plain part. A crude tag-stripper here
    /// kept the CONTENTS of `<style>` blocks, so marketing-formatted mail fed
    /// the model a wall of CSS before its first real sentence (owner report
    /// 2026-08-15, LCS newsletter — Apple Intelligence's whole window went to
    /// `box-sizing:border-box`).
    nonisolated static func plainInput(body: String, isHTML: Bool) -> String {
        isHTML ? HTMLSanitizer.plainText(from: body) : body
    }

    // MARK: - Display (the text swap)

    /// The translation this message's block should render instead of its
    /// body, or nil for the original. Consults the store lazily (memoized),
    /// so a translated message auto-shows on any visit — unless the user
    /// flipped it back this session. Safe to call during view evaluation.
    func displayTranslation(for messageID: String) -> Translation? {
        guard !reverted.contains(messageID) else { return nil }
        if let t = shown[messageID] { return t }
        return probeStore(messageID)
    }

    /// A stored translation the user flipped away from — what the strip's
    /// "Show translation" state offers (never a dead end).
    func storedButReverted(for messageID: String) -> Translation? {
        guard reverted.contains(messageID) else { return nil }
        return probeStore(messageID)
    }

    /// The block's strip: "Show original" while swapped, "Show translation"
    /// after a revert, nothing for untouched messages.
    func stripModel(for messageID: String) -> TranslationStrip.Model? {
        if let t = displayTranslation(for: messageID) {
            return .shown(language: t.language, engine: t.engine,
                          revert: { [weak self] in self?.revert(messageID) })
        }
        if let t = storedButReverted(for: messageID) {
            return .available(language: t.language,
                              show: { [weak self] in self?.reshow(messageID) })
        }
        return nil
    }

    /// The swapped body: the translated plain text as minimal HTML, riding
    /// the same reader pipeline (theme vars, text size) as any message.
    nonisolated static func swappedHTML(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return "<div style=\"white-space:pre-wrap\">\(escaped)</div>"
    }

    func revert(_ messageID: String) {
        shown.removeValue(forKey: messageID)
        reverted.insert(messageID)
        displayVersion += 1
    }

    private func reshow(_ messageID: String) {
        reverted.remove(messageID)
        displayVersion += 1
    }

    private func probeStore(_ messageID: String) -> Translation? {
        if let memo = probed[messageID] { return memo }
        let hit = store.latestTranslation(messageID: messageID).map {
            Translation(messageID: messageID, language: $0.language,
                        text: $0.text, engine: $0.engine, cached: true)
        }
        probed[messageID] = hit
        return hit
    }

    // MARK: - Translating

    func translate(_ m: ParsedMessage, into language: String, config: LLMConfig) {
        cancel()
        if let hit = store.translation(messageID: m.id, language: language) {
            apply(Translation(messageID: m.id, language: language,
                              text: hit.text, engine: hit.engine, cached: true))
            return
        }
        let plain = Self.plainInput(body: m.body, isHTML: m.isHTML)
        guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            phase = .failed("Nothing to translate in this message.")
            return
        }
        let client = makeClient(config)
        let (system, user) = Self.prompts(language: language, text: plain)
        phase = .running(language)
        let messageID = m.id
        task = Task { [weak self] in
            do {
                let raw = try await client.chat(system: system, user: user,
                                                jsonFormat: false, schema: nil, timeout: 120)
                guard !Task.isCancelled else { return }
                let cleaned = ComposeAssistEngine.sanitize(raw)
                guard !cleaned.isEmpty else {
                    self?.phase = .failed("The model returned nothing usable.")
                    return
                }
                self?.store.saveTranslation(messageID: messageID, language: language,
                                            text: cleaned, engine: client.service)
                self?.phase = .idle
                self?.apply(Translation(messageID: messageID, language: language,
                                        text: cleaned, engine: client.service, cached: false))
            } catch let abstain as LLMAbstainError {
                guard !Task.isCancelled else { return }
                self?.phase = .failed("The model declined: \(abstain.why).")
            } catch is CancellationError {
                // cancel() reset the phase
            } catch {
                guard !Task.isCancelled else { return }
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    private func apply(_ t: Translation) {
        shown[t.messageID] = t
        probed[t.messageID] = t
        reverted.remove(t.messageID)
        displayVersion += 1
    }

    func cancel() {
        task?.cancel()
        task = nil
        if case .running = phase { phase = .idle }
    }

    /// Reset transient chrome (in-flight call, error) — display state and the
    /// stored translations are untouched.
    func clear() {
        task?.cancel()
        task = nil
        phase = .idle
    }
}

/// The slim per-message strip between a block's header and its body: names
/// the language, credits the engine, and always offers the way back —
/// "Show original" while the translation is displayed, "Show translation"
/// after a revert. Never a dead end.
struct TranslationStrip: View {
    enum Model {
        case shown(language: String, engine: String, revert: () -> Void)
        case available(language: String, show: () -> Void)
    }
    let model: Model

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "translate").font(.caption).foregroundStyle(.secondary)
            switch model {
            case .shown(let language, let engine, let revert):
                Text("Translated to \(language)").font(.caption).foregroundStyle(.secondary)
                Text(engine).font(.caption2).foregroundStyle(.tertiary)
                stripButton("Show original", action: revert)
            case .available(let language, let show):
                Text("\(language) translation saved").font(.caption).foregroundStyle(.secondary)
                stripButton("Show translation", action: show)
            }
            Spacer(minLength: 0)
        }
    }

    private func stripButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.borderless)
            .font(.caption)
            .foregroundStyle(Theme.accent)
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
    }
}

/// The band above the conversation — since translations anchor inline, this
/// only surfaces the transient states: an in-flight call (with Cancel) and
/// failures (with Dismiss).
struct TranslationBand: View {
    @ObservedObject var engine: MessageTranslationEngine

    var body: some View {
        Group {
            switch engine.phase {
            case .idle:
                EmptyView()
            case .running(let language):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Translating to \(language)…").font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    bandButton("Cancel") { engine.cancel() }
                }
            case .failed(let why):
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.body).foregroundStyle(.secondary)
                    Text(why).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 0)
                    bandButton("Dismiss") { engine.clear() }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, engine.phase == .idle ? 0 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(engine.phase == .idle ? 0 : 0.05))
    }

    private func bandButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
    }
}
