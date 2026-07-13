import SwiftUI

/// Recipient field with pills + autocomplete. Added addresses show as removable
/// pills; typing fuzzy-matches contacts in a dropdown navigable by ↑/↓ (Enter or
/// click to accept). Keyboard highlight and mouse hover share one highlighted
/// index. Backspace on empty input removes the last pill.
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
            // Fill the row and make the whole line a focus target, so a click
            // anywhere on it (not just the narrow text field) starts typing.
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { focus.wrappedValue = field }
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
                if f != field {
                    commitTyped()                      // leaving the field chips the typed address
                    suggestions = []; selectedPill = nil
                }
            }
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
                guard !suggestions.isEmpty else { return .ignored }
                suggestions = []; return .handled
            }
            .onKeyPress(.delete) {
                guard input.isEmpty else { return .ignored }
                if let sel = selectedPill, recipients.indices.contains(sel) {
                    recipients.remove(at: sel); selectedPill = nil; return .handled   // 2nd press: delete
                }
                if !recipients.isEmpty {
                    selectedPill = recipients.count - 1; return .handled               // 1st press: select last
                }
                return .ignored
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
