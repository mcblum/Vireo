import SwiftUI
import Contacts

/// Settings ▸ Contacts (0.0.81): the people autocomplete knows, and the only
/// ones Vireo can edit.
///
/// Three sources feed the To field — correspondents harvested from your mail,
/// the macOS address book, and people you add here — and the pane is honest
/// about which is which, because only the last is Vireo's to change. The other
/// two are reflections: a harvested contact is whatever was in a header, and an
/// address-book contact belongs to the Contacts app, which owns editing it.
///
/// Before this existed there was no way to tell Vireo about someone you had
/// never exchanged mail with (owner, 2026-09-18) — the autocomplete could only
/// offer people it had already seen, which is the wrong end of the problem when
/// you are trying to write to someone for the first time.
struct ContactsSettings: View {
    @EnvironmentObject var contactStore: ContactStore

    @State private var newName = ""
    @State private var newAddress = ""
    @State private var error: String?
    @State private var editing: ContactBookStore.Person?
    @State private var deleting: ContactBookStore.Person?
    @State private var bookAuthorization = CNContactStore.authorizationStatus(for: .contacts)

    private var people: [ContactBookStore.Person] {
        contactStore.userCreated.sorted {
            ($0.name ?? $0.address).localizedCaseInsensitiveCompare($1.name ?? $1.address) == .orderedAscending
        }
    }

    var body: some View {
        Form {
            Section("Your Mac's address book") { addressBookSection }
            Section("People you've added") {
                Text("For anyone who isn't in your mail or your address book. They appear in autocomplete everywhere \u{2014} the To field, and mailing lists.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                addRow
                if let error {
                    Text(error).foregroundStyle(.red).font(.callout)
                }
                if people.isEmpty {
                    Label("Nobody yet", systemImage: "person.crop.circle.badge.plus")
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(people) { person in row(person) }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Remove this contact?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Remove", role: .destructive) {
                if let d = deleting { contactStore.deleteContact(address: d.address) }
                deleting = nil
            }
        } message: {
            Text("\(deleting?.name ?? deleting?.address ?? "") will stop appearing in autocomplete. Mail you have exchanged with them is untouched.")
        }
    }

    // MARK: - macOS address book

    @ViewBuilder private var addressBookSection: some View {
        switch bookAuthorization {
        case .authorized:
            Label("Vireo can see your Contacts. Everyone in it is offered in autocomplete.",
                  systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Refresh from Contacts") {
                    Task { await contactStore.refreshAddressBook() }
                }
            }
        case .notDetermined:
            Text("Vireo can offer everyone in your Mac's Contacts app when you write to them. It only reads \u{2014} nothing is sent anywhere, and nothing is written to your address book unless you use \u{201C}Add to Contacts\u{201D} on a contact card.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Use My Contacts\u{2026}") {
                    Task {
                        _ = await contactStore.systemContacts.ensureAccess()
                        bookAuthorization = CNContactStore.authorizationStatus(for: .contacts)
                        await contactStore.refreshAddressBook()
                    }
                }
            }
        default:
            Label("Contacts access is turned off, so only people from your mail and the list below are offered. Turn it on in System Settings \u{25b8} Privacy & Security \u{25b8} Contacts.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One row: both fields with their prompts INSIDE the box, and the button
    /// that commits them. `labelsHidden` is load-bearing — without it Form
    /// treats each TextField's title as the row label and renders it outside
    /// the field, leaving two captions beside two empty boxes.
    @ViewBuilder private var addRow: some View {
        HStack(spacing: 8) {
            TextField(text: $newName, prompt: Text("Name (optional)")) { Text("Name") }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 140, idealWidth: 180, maxWidth: 220)
            TextField(text: $newAddress, prompt: Text("name@example.com")) { Text("Email") }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 180)
                .onSubmit(addTyped)
            if editing != nil {
                Button("Cancel") { clearForm() }
            }
            Button(editing == nil ? "Add" : "Save") { addTyped() }
                .keyboardShortcut(.defaultAction)
                .disabled(newAddress.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func row(_ person: ContactBookStore.Person) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                if let name = person.name {
                    Text(name).lineLimit(1)
                    Text(person.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(person.address).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            HoverIconButton(size: CGSize(width: 26, height: 22), action: { beginEdit(person) }) {
                Image(systemName: "pencil").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .help("Edit")
            HoverIconButton(size: CGSize(width: 26, height: 22), action: { deleting = person }) {
                Image(systemName: "minus.circle").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .help("Remove")
        }
    }

    private func beginEdit(_ person: ContactBookStore.Person) {
        editing = person
        newName = person.name ?? ""
        newAddress = person.address
        error = nil
    }

    private func addTyped() {
        // Accept everything the mailing-list field accepts, so "Jane Doe
        // jane@example.com" pasted into either box does the obvious thing.
        let combined = [newName, newAddress].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: " ")
        switch MailingListMemberEntry.parse(combined) {
        case .member(let m):
            guard contactStore.saveContact(name: m.name, address: m.address) else {
                error = "\u{201C}\(m.address)\u{201D} doesn\u{2019}t look like an email address."
                return
            }
            clearForm()
        case .missingAddress:
            error = "Add an email address \u{2014} a name on its own isn\u{2019}t something Vireo can write to."
        case .malformed(let address):
            error = "\u{201C}\(address)\u{201D} doesn\u{2019}t look like an email address."
        }
    }

    private func clearForm() {
        newName = ""; newAddress = ""; error = nil; editing = nil
    }
}
