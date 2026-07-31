import SwiftUI
import AppKit

/// The empty-input backspace state machine: first press arms (selects) the
/// last pill, second press deletes the armed one. Pure — the field feeds it
/// state and applies the action, tests exercise it directly.
enum RecipientBackspace {
    enum Action: Equatable {
        case none            // let the event through (text editing, empty field…)
        case select(Int)     // arm this pill
        case delete(Int)     // remove this pill
    }

    static func action(inputEmpty: Bool, selectedPill: Int?, pillCount: Int) -> Action {
        guard inputEmpty else { return .none }
        if let sel = selectedPill, sel < pillCount { return .delete(sel) }
        guard pillCount > 0 else { return .none }
        return .select(pillCount - 1)
    }
}

/// Recipient field with pills + autocomplete. Added addresses show as removable
/// pills; typing fuzzy-matches contacts in a dropdown navigable by ↑/↓ (Enter or
/// click to accept). Keyboard highlight and mouse hover share one highlighted
/// index. Backspace on empty input arms the last pill; a second press removes it.
struct RecipientTokenField: View {
    @EnvironmentObject var contactStore: ContactStore
    @EnvironmentObject var state: AppState
    let label: String
    @Binding var recipients: [EmailAddress]
    /// Typed-but-not-yet-chipped text. OWNED BY THE COMPOSER (not private state)
    /// so Send can fold a pasted address in even if the user never pressed
    /// Return — "it's in the box" must mean "it gets the mail".
    @Binding var input: String
    var focus: FocusState<ComposeView.Field?>.Binding
    let field: ComposeView.Field
    @State private var suggestions: [Contact] = []
    @State private var highlighted = 0
    @State private var selectedPill: Int?   // pill highlighted for deletion
    @State private var rowHeight: CGFloat = 0   // field height, to drop the suggestions below it
    /// AppKit-level backspace hook, installed only while this field is focused.
    /// SwiftUI's `.onKeyPress(.delete)` on a TextField is at the mercy of the
    /// field editor's event handling (it stopped firing for the empty-field
    /// case — field report 2026-07-29), so the two-step chip delete listens to
    /// the raw event stream instead. The monitor swallows what it handles, so
    /// the onKeyPress fallback below can never double-fire.
    @State private var backspaceMonitor: Any?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading).padding(.top, 4)
            VStack(alignment: .leading, spacing: 6) {
                FlowLayout(spacing: 6) {
                    ForEach(Array(recipients.enumerated()), id: \.element.address) { index, recipient in
                        pill(recipient, index: index)
                    }
                    inputField
                }
            }
            // The whole ROW (label, padding, trailing space) is the focus target
            // — the composer wraps each row in `fieldRowHitArea`, which also
            // carries the row-wide I-beam. No inner tap target needed.
            .frame(maxWidth: .infinity, alignment: .leading)
            // Measure the field row so we can drop the suggestions just below it.
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { rowHeight = g.size.height }
                    .onChange(of: g.size.height) { rowHeight = $0 }
            })
            // Float the suggestions directly below the field (offset by its height)
            // so they overlay the content beneath (e.g. Subject) without pushing the
            // layout down.
            .overlay(alignment: .topLeading) {
                if !suggestions.isEmpty {
                    suggestionList.offset(y: rowHeight + 2)
                }
            }
        }
    }

    private var inputField: some View {
        TextField("", text: $input)
            .textFieldStyle(.plain)
            .frame(minWidth: 120)
            .padding(.top, 4)   // line the caret up with the label and pills
            .focused(focus, equals: field)
            .onChange(of: input) { _, new in selectedPill = nil; recompute(new) }
            .onChange(of: focus.wrappedValue) { _, f in
                if f == field {
                    installBackspaceMonitor()
                } else {
                    removeBackspaceMonitor()
                    commitTyped()                      // leaving the field chips the typed address
                    suggestions = []; selectedPill = nil
                }
            }
            .onAppear { if focus.wrappedValue == field { installBackspaceMonitor() } }
            .onDisappear { removeBackspaceMonitor() }
            .onKeyPress(.downArrow) {
                guard !suggestions.isEmpty else { return .ignored }
                highlighted = min(highlighted + 1, suggestions.count - 1); return .handled
            }
            .onKeyPress(.upArrow) {
                guard !suggestions.isEmpty else { return .ignored }
                highlighted = max(highlighted - 1, 0); return .handled
            }
            .onKeyPress(.return) { acceptCurrent() ? .handled : .ignored }
            .onKeyPress(",") { commitTyped() ? .handled : .ignored }
            .onKeyPress(.escape) {
                guard !suggestions.isEmpty || selectedPill != nil else { return .ignored }
                suggestions = []; selectedPill = nil; return .handled
            }
            // Fallback only — the AppKit monitor above handles (and swallows)
            // the empty-field backspace when installed.
            .onKeyPress(.delete) { handleBackspace() ? .handled : .ignored }
    }

    /// Apply the two-step delete state machine. Returns true when the event
    /// was consumed (a pill was armed or removed).
    private func handleBackspace() -> Bool {
        switch RecipientBackspace.action(inputEmpty: input.isEmpty,
                                         selectedPill: selectedPill,
                                         pillCount: recipients.count) {
        case .none:
            return false
        case .select(let index):
            selectedPill = index
            return true
        case .delete(let index):
            recipients.remove(at: index)
            selectedPill = nil
            return true
        }
    }

    private func installBackspaceMonitor() {
        guard backspaceMonitor == nil else { return }
        backspaceMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // keyCode 51 = ⌫. Plain presses only — ⌥⌫/⌘⌫ are text-editing
            // gestures that belong to the field editor.
            guard event.keyCode == 51,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  focus.wrappedValue == field else { return event }
            return handleBackspace() ? nil : event
        }
    }

    private func removeBackspaceMonitor() {
        if let monitor = backspaceMonitor {
            NSEvent.removeMonitor(monitor)
            backspaceMonitor = nil
        }
    }

    private func pill(_ recipient: EmailAddress, index: Int) -> some View {
        let selected = selectedPill == index
        return HStack(spacing: 5) {
            Text(recipient.display).lineLimit(1)
                .foregroundStyle(selected ? Color.white : .primary)
            Button { remove(at: index) } label: {
                Image(systemName: "xmark.circle.fill").font(.callout)
            }
            .buttonStyle(.plain)
            .foregroundStyle(selected ? Color.white.opacity(0.9) : .secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(selected ? Theme.accent : Theme.accent.opacity(0.16)))
        .overlay(Capsule().stroke(Theme.accent.opacity(selected ? 0 : 0.35)))
        .contentShape(Capsule())
        .onTapGesture { selectedPill = index }   // click selects; the × deletes
        // The shared address-chip verbs (AddressChipMenu — identical on the
        // reader's header chips; Kess's field find: right-click gave nothing
        // here), plus this surface's own editing verb.
        .contextMenu {
            AddressChipMenu(person: recipient)
            Divider()
            Button("Remove") { remove(at: index) }
        }
        // A pill is a clickable object inside an I-beam row — pointing hand
        // over it (STYLEGUIDE Rule #0). set() not push/pop: hover can move
        // pill→pill without a clean exit/enter ordering, which desyncs a
        // stack; exiting a pill is by construction still inside the row, so
        // restoring the row's I-beam directly is always right.
        .onContinuousHover { phase in
            if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.iBeam.set() }
        }
    }

    private func remove(at index: Int) {
        guard recipients.indices.contains(index) else { return }
        recipients.remove(at: index)
        selectedPill = nil
    }

    private var suggestionList: some View {
        VStack(spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, contact in
                SuggestionRow(contact: contact, highlighted: index == highlighted) {
                    accept(contact)
                } onHover: { hovering in if hovering { highlighted = index } }
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(.quaternary))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .frame(maxWidth: 380, alignment: .leading)
    }

    // MARK: - Logic

    private func recompute(_ text: String) {
        let token = text.trimmingCharacters(in: .whitespaces)
        suggestions = token.isEmpty ? [] : contactStore.match(token)
        highlighted = 0
    }

    private func accept(_ contact: Contact) {
        recipients.append(EmailAddress(name: contact.name, address: contact.address))
        input = ""; suggestions = []
    }

    @discardableResult private func acceptCurrent() -> Bool {
        if !suggestions.isEmpty, suggestions.indices.contains(highlighted) {
            accept(suggestions[highlighted]); return true
        }
        return commitTyped()
    }

    @discardableResult private func commitTyped() -> Bool {
        let trimmed = input.trimmingCharacters(in: CharacterSet(charactersIn: ", "))
        guard !trimmed.isEmpty else { return false }
        recipients.append(EmailAddress.parse(trimmed))
        input = ""; suggestions = []
        return true
    }
}

private struct SuggestionRow: View {
    let contact: Contact
    let highlighted: Bool
    let onTap: () -> Void
    let onHover: (Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(highlighted ? Color.white : .secondary)
            if let name = contact.name {
                Text(name).foregroundStyle(highlighted ? Color.white : .primary)
                Text(contact.address).font(.caption)
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
            } else {
                Text(contact.address).foregroundStyle(highlighted ? Color.white : .primary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(highlighted ? Theme.accent : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover(perform: onHover)
    }
}
