import SwiftUI
import AppKit

/// The empty-input backspace state machine: first press arms (selects) the
/// last pill, second press deletes the armed one. Pure — the field feeds it
/// state and applies the action, tests exercise it directly. Pills live in
/// ONE index space: list chips first, then address chips (see
/// `RecipientPillIndex`), so the machine needs no notion of pill kind.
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

/// The combined pill index space: `[list chips][address chips]`. Pure mapping
/// so selection/backspace arithmetic is testable without a view.
enum RecipientPillIndex {
    enum Target: Equatable {
        case list(Int)        // index into the field's list refs
        case address(Int)     // index into the field's addresses
    }

    static func target(_ index: Int, listCount: Int) -> Target {
        index < listCount ? .list(index) : .address(index - listCount)
    }
}

/// Recipient field with pills + autocomplete. Added addresses show as removable
/// pills; typing fuzzy-matches contacts AND mailing lists in a dropdown
/// navigable by ↑/↓ (Enter or click to accept). A mailing list becomes ONE
/// chip ("Book Club · 14") that stays a chip — it expands to its members at
/// send time, never in the field. Keyboard highlight and mouse hover share one
/// highlighted index. Backspace on empty input arms the last pill; a second
/// press removes it. Pills drag between the To / Cc / Bcc rows (and the chip
/// menu's "Move to …" verbs do the same), and typing a name that's already in
/// another row offers that person first — picking them moves them here.
struct RecipientTokenField: View {
    @EnvironmentObject var contactStore: ContactStore
    @EnvironmentObject var state: AppState
    /// The mailing-list library, passed (not an @EnvironmentObject) because
    /// the pop-out compose window's scene injects only AppState — an env
    /// requirement here would be an assertion crash in that window.
    @ObservedObject var lists: MailingListStore
    let label: String
    @Binding var recipients: [EmailAddress]
    @Binding var listRefs: [MailingListRef]
    /// Typed-but-not-yet-chipped text. OWNED BY THE COMPOSER (not private state)
    /// so Send can fold a pasted address in even if the user never pressed
    /// Return — "it's in the box" must mean "it gets the mail".
    @Binding var input: String
    var focus: FocusState<ComposeView.Field?>.Binding
    let row: RecipientSlot
    @ObservedObject var drag: RecipientDragState
    /// Addresses on the draft in the OTHER rows — offered first by the
    /// autocomplete, since a reply's Cc people may not be contacts yet.
    let draftElsewhere: [DraftRecipient]
    /// Moves a chip to a row — the drag drop, the chip menu, and a draft
    /// recipient picked from the autocomplete all go through this.
    let onMove: (RecipientItem, RecipientSlot) -> Void

    private var field: ComposeView.Field { row.field }

    @State private var suggestions: [Suggestion] = []
    @State private var highlighted = 0
    @State private var selectedPill: Int?   // pill highlighted for deletion (combined index)
    @State private var rowHeight: CGFloat = 0   // field height, to drop the suggestions below it
    /// AppKit-level backspace hook, installed only while this field is focused.
    /// SwiftUI's `.onKeyPress(.delete)` on a TextField is at the mercy of the
    /// field editor's event handling (it stopped firing for the empty-field
    /// case — field report 2026-07-29), so the two-step chip delete listens to
    /// the raw event stream instead. The monitor swallows what it handles, so
    /// the onKeyPress fallback below can never double-fire.
    @State private var backspaceMonitor: Any?
    @Environment(\.openWindow) private var openWindow

    private enum Suggestion: Identifiable {
        case list(MailingListStore.NameMatch)
        case onDraft(DraftRecipient)
        case contact(Contact)
        var id: String {
            switch self {
            case .list(let m): "list:\(m.list.id.uuidString)"
            case .onDraft(let d): "draft:\(d.address.address.lowercased())"
            case .contact(let c): "contact:\(c.id)"
            }
        }
    }

    private var pillCount: Int { listRefs.count + recipients.count }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading).padding(.top, 4)
            VStack(alignment: .leading, spacing: 6) {
                FlowLayout(spacing: 6) {
                    ForEach(Array(listRefs.enumerated()), id: \.element.id) { index, ref in
                        listPill(ref, index: index)
                    }
                    ForEach(Array(recipients.enumerated()), id: \.element.address) { index, recipient in
                        pill(recipient, index: listRefs.count + index)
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
                                         pillCount: pillCount) {
        case .none:
            return false
        case .select(let index):
            selectedPill = index
            return true
        case .delete(let index):
            remove(at: index)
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

    // MARK: - Pills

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
        .opacity(drag.isDragging(.address(recipient)) ? 0.35 : 1)
        .onTapGesture { selectedPill = index }   // click selects; the × deletes
        .onDrag { dragProvider(.address(recipient)) }
        // The shared address-chip verbs (AddressChipMenu — identical on the
        // reader's header chips; Kess's field find: right-click gave nothing
        // here), plus this surface's own editing verbs.
        .contextMenu {
            AddressChipMenu(person: recipient)
            Divider()
            moveVerbs(.address(recipient))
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

    /// A mailing-list chip: "Book Club · 14". Stays a chip — expansion is a
    /// send-time affair. A ref whose list was deleted shows a warning triangle
    /// instead of a count; Send refuses it with a pointed message.
    private func listPill(_ ref: MailingListRef, index: Int) -> some View {
        let selected = selectedPill == index
        let memberCount = lists.list(id: ref.id)?.members.count
        return HStack(spacing: 5) {
            Image(systemName: memberCount == nil ? "exclamationmark.triangle" : "person.3.fill")
                .font(.caption)
                .foregroundStyle(selected ? Color.white : (memberCount == nil ? .orange : Theme.accent))
            Text(memberCount.map { "\(ref.name) \u{00B7} \($0)" } ?? ref.name).lineLimit(1)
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
        .opacity(drag.isDragging(.list(ref)) ? 0.35 : 1)
        .onTapGesture { selectedPill = index }
        .onDrag { dragProvider(.list(ref)) }
        .contextMenu {
            Button("Edit List\u{2026}") {
                state.requestedSettingsTab = .mailingLists
                openWindow(id: "settings")
            }
            // The escape hatch from the chip model: replace the chip with its
            // members as ordinary pills (dedup against what's already chipped
            // — the ForEach is keyed by address).
            Button("Expand to Members") { expandToMembers(ref) }
                .disabled((memberCount ?? 0) == 0)
            Divider()
            moveVerbs(.list(ref))
            Button("Remove") { remove(at: index) }
        }
        .onContinuousHover { phase in
            if case .active = phase { NSCursor.pointingHand.set() } else { NSCursor.iBeam.set() }
        }
    }

    /// "Move to To / Cc / Bcc" — every row but this one. The keyboard-and-menu
    /// twin of dragging the pill.
    @ViewBuilder private func moveVerbs(_ item: RecipientItem) -> some View {
        ForEach(RecipientSlot.allCases.filter { $0 != row }, id: \.self) { target in
            Button("Move to \(target.label)") { selectedPill = nil; onMove(item, target) }
        }
    }

    private func dragProvider(_ item: RecipientItem) -> NSItemProvider {
        selectedPill = nil
        drag.begin(item, from: row)
        return RecipientDragState.itemProvider()
    }

    private func remove(at index: Int) {
        switch RecipientPillIndex.target(index, listCount: listRefs.count) {
        case .list(let i):
            guard listRefs.indices.contains(i) else { break }
            listRefs.remove(at: i)
        case .address(let i):
            guard recipients.indices.contains(i) else { break }
            recipients.remove(at: i)
        }
        selectedPill = nil
    }

    private func expandToMembers(_ ref: MailingListRef) {
        guard let members = lists.members(for: ref.id) else { return }
        listRefs.removeAll { $0.id == ref.id }
        var seen = Set(recipients.map { $0.address.lowercased() })
        for member in members where seen.insert(member.address.lowercased()).inserted {
            recipients.append(member)
        }
    }

    // MARK: - Suggestions

    private var suggestionList: some View {
        VStack(spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                Group {
                    switch suggestion {
                    case .list(let match):
                        ListSuggestionRow(match: match, highlighted: index == highlighted) {
                            accept(match.list)
                        } onHover: { hovering in if hovering { highlighted = index } }
                    case .onDraft(let recipient):
                        SuggestionRow(contact: Contact(address: recipient.address.address,
                                                       name: recipient.address.name,
                                                       seenCount: 0, lastSeen: .distantPast),
                                      highlighted: index == highlighted,
                                      currentRow: recipient.row) {
                            accept(recipient)
                        } onHover: { hovering in if hovering { highlighted = index } }
                    case .contact(let contact):
                        SuggestionRow(contact: contact, highlighted: index == highlighted) {
                            accept(contact)
                        } onHover: { hovering in if hovering { highlighted = index } }
                    }
                }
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
        guard !token.isEmpty else { suggestions = []; highlighted = 0; return }
        // Lists first (few, and a name match is almost always the intent),
        // already-chipped ones excluded; then contacts.
        let listMatches = lists.match(token).filter { match in
            !listRefs.contains { $0.id == match.list.id }
        }
        // People already on the draft in another row come next — that's
        // almost always "move them here" — then contacts, minus anyone
        // already offered or already in this row.
        let draftMatches = RecipientSuggest.draftMatches(token, in: draftElsewhere)
        var taken = Set((draftMatches.map(\.address) + recipients).map { $0.address.lowercased() })
        let contacts = contactStore.match(token).filter { taken.insert($0.address.lowercased()).inserted }
        suggestions = listMatches.map(Suggestion.list)
            + draftMatches.map(Suggestion.onDraft)
            + contacts.map(Suggestion.contact)
        highlighted = 0
    }

    /// Someone already on the draft: move them here rather than adding a
    /// second copy.
    private func accept(_ recipient: DraftRecipient) {
        input = ""; suggestions = []
        onMove(.address(recipient.address), row)
    }

    private func accept(_ contact: Contact) {
        recipients.append(EmailAddress(name: contact.name, address: contact.address))
        input = ""; suggestions = []
    }

    /// The chip lands in the field the user typed in — no Bcc second-guessing
    /// (nudge removed by owner ruling 2026-08-27; the chip menu's deliberate
    /// "Move to Bcc" verb remains the escape hatch).
    private func accept(_ list: MailingList) {
        input = ""; suggestions = []
        guard !listRefs.contains(where: { $0.id == list.id }) else { return }
        listRefs.append(list.ref)
    }

    @discardableResult private func acceptCurrent() -> Bool {
        if !suggestions.isEmpty, suggestions.indices.contains(highlighted) {
            switch suggestions[highlighted] {
            case .list(let match): accept(match.list)
            case .onDraft(let recipient): accept(recipient)
            case .contact(let contact): accept(contact)
            }
            return true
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
    /// Set when this person is already on the draft in another row — shown as
    /// "in Cc" so it's clear picking them MOVES them.
    var currentRow: RecipientSlot? = nil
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
            if let currentRow {
                Text("in \(currentRow.label)")
                    .font(.caption)
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(highlighted ? Theme.accent : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover(perform: onHover)
    }
}

/// A mailing list in the dropdown: group icon, name, member count — plus the
/// alias that matched when the name didn't ("— hockey"), so a keyword hit is
/// legible instead of looking like a mis-match.
private struct ListSuggestionRow: View {
    let match: MailingListStore.NameMatch
    let highlighted: Bool
    let onTap: () -> Void
    let onHover: (Bool) -> Void

    private var list: MailingList { match.list }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.3.fill")
                .foregroundStyle(highlighted ? Color.white : Theme.accent)
            Text(list.name).foregroundStyle(highlighted ? Color.white : .primary)
            Text(list.members.count == 1 ? "1 member" : "\(list.members.count) members")
                .font(.caption)
                .foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
            if let keyword = match.keyword {
                Text("\u{2014} \(keyword)")
                    .font(.caption.italic())
                    .foregroundStyle(highlighted ? Color.white.opacity(0.85) : .secondary)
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
