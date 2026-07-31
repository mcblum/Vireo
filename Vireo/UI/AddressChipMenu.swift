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
    }

    private func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}
