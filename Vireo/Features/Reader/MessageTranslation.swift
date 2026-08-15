import SwiftUI

/// Reader-side translation — Spark's AI Translate, Vireo-shaped. The reader
/// toolbar's translate menu runs the open message through the
/// translate-assigned engine and shows the result in a band above the
/// conversation; the translated text is stored in `assist.sqlite` keyed by
/// (message, language), so clicking the same message later shows the same
/// translation instantly — one model call per message per language, ever
/// (owner ruling 2026-08-15). The band never rewrites the message view
/// itself: the original stays exactly as received, the translation rides
/// above it and says which engine produced it.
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
        case running(String)         // language, for the spinner line
        case shown(Translation)
        case hidden(Translation)     // Hide collapses to a slim Show row — never a dead end
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    /// Test seam — swapped for a fake so tests never build a client.
    var makeClient: (LLMConfig) -> any LLMChatting = { $0.makeTranslateClient() }

    private let store: AssistStore
    private var task: Task<Void, Never>?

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

    func translate(_ m: ParsedMessage, into language: String, config: LLMConfig) {
        cancel()
        if let hit = store.translation(messageID: m.id, language: language) {
            phase = .shown(Translation(messageID: m.id, language: language,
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
                self?.phase = .shown(Translation(messageID: messageID, language: language,
                                                 text: cleaned, engine: client.service,
                                                 cached: false))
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

    func cancel() {
        task?.cancel()
        task = nil
        if case .running = phase { phase = .idle }
    }

    /// Dismiss the band entirely (error dismissal; display changes go
    /// through `refresh`).
    func clear() {
        task?.cancel()
        task = nil
        phase = .idle
    }

    /// Collapse the shown translation to the slim "Show" row — the reader
    /// gets its space back, the way back stays visible (owner ask
    /// 2026-08-15: "is there a show translation button after I've hidden
    /// it?").
    func hide() {
        if case .shown(let t) = phase { phase = .hidden(t) }
    }

    /// Expand the collapsed row back to the full band.
    func show() {
        if case .hidden(let t) = phase { phase = .shown(t) }
    }

    /// The display changed to `messageID` — show its stored translation if
    /// one exists (the most recent language), else go quiet. This is why a
    /// translated message still reads as translated when you come BACK to it
    /// (owner report 2026-08-15: "when I returned to the message, there was
    /// no visible translation").
    func refresh(for messageID: String?) {
        task?.cancel()
        task = nil
        guard let messageID,
              let hit = store.latestTranslation(messageID: messageID) else {
            phase = .idle
            return
        }
        phase = .shown(Translation(messageID: messageID, language: hit.language,
                                   text: hit.text, engine: hit.engine, cached: true))
    }
}

/// The translation band above the conversation — the compose proposal band's
/// idiom: icon + status left, actions right, scrollable text under.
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
            case .shown(let t):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "translate").font(.body).foregroundStyle(.secondary)
                        Text("Translated to \(t.language)").font(.callout)
                        Text(t.cached ? "\(t.engine) · saved" : t.engine)
                            .font(.caption).foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                        bandButton("Hide") { engine.hide() }
                    }
                    ScrollView {
                        Text(t.text)
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 220)
                }
            case .hidden(let t):
                // The slim way back — one line, same slot.
                HStack(spacing: 10) {
                    Image(systemName: "translate").font(.body).foregroundStyle(.secondary)
                    Text("Translation to \(t.language) hidden")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    bandButton("Show") { engine.show() }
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
        .padding(.horizontal, 24).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.05))
    }

    private func bandButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
    }
}
