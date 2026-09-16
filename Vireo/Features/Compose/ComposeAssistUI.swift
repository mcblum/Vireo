import SwiftUI

/// The composer's writing-help surface: the sparkles menu in the format-bar
/// row, the instruction popover for the two free-form verbs, and the proposal
/// band. The band is the contract: assist output is ALWAYS a proposal the
/// user applies or discards — never a silent mutation of the draft.

/// The two verbs that need a typed instruction before they can run.
enum ComposeAssistPromptKind: String, Identifiable {
    case draft      // "write me an email that…"
    case custom     // "rewrite this to…"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .draft: return "What should the email say?"
        case .custom: return "How should it change?"
        }
    }
    var placeholder: String {
        switch self {
        case .draft: return "e.g. ask Priya to move my review to Thursday"
        case .custom: return "e.g. make it half as formal"
        }
    }
}

/// The sparkles menu, on the house `TriageMenu` chrome (hover chip + pointer
/// cursor + the borderless-menu tint gotchas already solved there), sitting
/// beside the paperclip. Proofread and the rewrite verbs act on the
/// selection, or on the whole draft when nothing is selected (resolved at
/// click time, so the menu never goes stale). Proofread stands apart from
/// the Rewrite section on purpose — it corrects errors without changing
/// tone, so listing it among the tones misread as one (owner, 2026-08-15).
struct ComposeAssistMenu: View {
    var onVerb: (ComposeAssistEngine.Verb) -> Void
    var onPrompted: (ComposeAssistPromptKind) -> Void

    var body: some View {
        TriageMenu(systemName: "sparkles",
                   help: "Writing help — proposals appear below the editor; nothing changes until you apply.") {
            Button("Draft…") { onPrompted(.draft) }
            Divider()
            Button("Proofread") { onVerb(.proofread) }
            Menu("Translate") {
                ForEach(ComposeAssistEngine.translationLanguages, id: \.self) { language in
                    Button(language) { onVerb(.translate(language)) }
                }
            }
            Section("Rewrite") {
                Button("Friendlier") { onVerb(.friendlier) }
                Button("Firmer") { onVerb(.firmer) }
                Button("Shorter") { onVerb(.shorter) }
                Button("Custom…") { onPrompted(.custom) }
            }
        }
        .accessibilityLabel("Writing help")
    }
}

/// The instruction popover for Draft…/Custom… — a single field, Return runs.
struct ComposeAssistPromptSheet: View {
    let kind: ComposeAssistPromptKind
    var onGo: (String) -> Void
    var onCancel: () -> Void

    @State private var instruction = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(kind.title).font(.callout)
            HStack {
                TextField(kind.placeholder, text: $instruction)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
                    .onSubmit(go)
                Button("Go", action: go)
                    .disabled(instruction.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(12)
        .onExitCommand(perform: onCancel)
    }

    private func go() {
        let text = instruction.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        onGo(text)
    }
}

/// The proposal band, in the composer's band convention (metadata band's
/// look): icon + copy on the left, verbs on the right, one Divider above.
/// Running shows progress with a Cancel; a proposal shows the text
/// (scrollable past ~7 lines) with Apply/Discard; a failure explains itself.
struct ComposeAssistBand: View {
    @ObservedObject var engine: ComposeAssistEngine
    /// Applies the current proposal into the editor (the composer owns the
    /// captured range and the controller).
    var onApply: () -> Void

    var body: some View {
        Group {
            switch engine.phase {
            case .idle:
                EmptyView()
            case .running(let label):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("\(label)…").font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    bandButton("Cancel") { engine.cancel() }
                }
            case .proposal(let p):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles").font(.body).foregroundStyle(.secondary)
                        Text(p.replacesInput ? "\(p.verbLabel) — proposed replacement"
                                             : "Draft — proposed text")
                            .font(.callout)
                        Spacer(minLength: 0)
                        Text(p.latencyMs == 0 ? "\(p.engine) · cached"
                                              : "\(p.engine) · \(p.latencyMs)ms")
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                    ScrollView {
                        Text(p.text)
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 140)
                    HStack(spacing: 10) {
                        Spacer(minLength: 0)
                        bandButton(p.replacesInput ? "Replace" : "Insert", prominent: true, action: onApply)
                        bandButton("Discard") { engine.clear() }
                    }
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

    private func bandButton(_ title: String, prominent: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .tint(prominent ? Theme.accent : nil)
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
    }
}
