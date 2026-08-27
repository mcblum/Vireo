import SwiftUI
import AppKit

/// The shared right-click verbs for ANY chip that names an email address
/// (Kess's field find + owner ruling 2026-07-31: a destination chip is the
/// same object wherever it appears — a compose recipient pill and a reader
/// header chip answer right-click identically). Surfaces append their own
/// editing verbs AFTER these (compose adds Remove; the reader adds Show
/// Contact Card). Actions reuse the contact card's AppState intents — one
/// code path for New Message / Filter wherever they're invoked.
struct AddressChipMenu: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    let person: EmailAddress

    private var hasName: Bool {
        let display = person.display.trimmingCharacters(in: .whitespaces)
        return !display.isEmpty && display != person.address
    }

    var body: some View {
        Button("Copy Address") { copy(person.address) }
        if hasName {
            Button("Copy Name and Address") { copy("\(person.display) <\(person.address)>") }
        }
        Divider()
        Button("New Message") {
            state.composeNew(to: EmailAddress(name: hasName ? person.display : nil,
                                              address: person.address))
        }
        Button("Filter Mail Involving Them") { state.filterMail(involving: person.address) }
        // Mailing lists (0.0.69): grow a list from any chip — most lists start
        // as "these people I keep writing to", not as a CSV. Reads through
        // AppState (not an env object) so every AddressChipMenu surface —
        // reader windows included — works without new scene injections.
        Menu("Add to Mailing List") {
            ForEach(state.mailingLists.lists) { list in
                Button(list.name) {
                    state.mailingLists.addMembers([addedMember], to: list.id)
                }
            }
            if !state.mailingLists.lists.isEmpty { Divider() }
            Button("New Mailing List\u{2026}") {
                let list = state.mailingLists.create(name: "New List")
                state.mailingLists.addMembers([addedMember], to: list.id)
                state.requestedSettingsTab = .mailingLists
                openWindow(id: "settings")
            }
        }
    }

    private var addedMember: EmailAddress {
        EmailAddress(name: hasName ? person.display : nil, address: person.address)
    }

    private func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}
