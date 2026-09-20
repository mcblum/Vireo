import Foundation

/// Vireo's OWN contacts — the people you typed in yourself (0.0.81).
///
/// The other two sources are reflections Vireo can't edit: harvested contacts
/// are whatever `notmuch address` found in your mail, and address-book contacts
/// belong to the macOS Contacts app. This is the only one Vireo owns, so it is
/// the only one it can create, rename or delete.
///
/// Plain JSON in Application Support, the `reader-sender-prefs.json` shape
/// rather than a database: these are people you added by hand — tens, not
/// thousands — and a file you can read and back up beats a table you can't.
struct ContactBookStore {
    private let url: URL

    /// `url` is injectable for tests; the default sits beside the harvested
    /// cache in the support directory.
    init(url: URL? = nil) {
        self.url = url ?? BundledTools.supportDirectory
            .appendingPathComponent("contacts-book.json")
    }

    /// Stored shape — deliberately not `Contact`: rank fields are a property of
    /// correspondence, which a hand-added person has none of until they appear
    /// in real mail (at which point the harvested source supplies it on merge).
    struct Person: Codable, Hashable, Identifiable {
        var address: String
        var name: String?
        var added: Date
        var id: String { address.lowercased() }
    }

    func load() -> [Person] {
        guard let data = try? Data(contentsOf: url),
              let people = try? JSONDecoder().decode([Person].self, from: data) else { return [] }
        return people
    }

    @discardableResult
    func save(_ people: [Person]) -> Bool {
        guard let data = try? JSONEncoder().encode(people) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// Add or update one person, keyed case-insensitively on address. Returns
    /// the new roster so the caller publishes exactly what was written.
    func upsert(_ person: Person, into people: [Person]) -> [Person] {
        var out = people
        if let i = out.firstIndex(where: { $0.id == person.id }) {
            // Keep the original "added" date — an edit is not a re-add.
            out[i] = ContactBookStore.Person(address: person.address, name: person.name,
                                             added: out[i].added)
        } else {
            out.append(person)
        }
        return out
    }

    func removing(_ address: String, from people: [Person]) -> [Person] {
        let key = address.lowercased()
        return people.filter { $0.id != key }
    }

    /// The autocomplete shape. `lastSeen` is the add date so a freshly added
    /// person sorts above one added months ago, all else being equal.
    static func asContact(_ p: Person) -> Contact {
        Contact(address: p.address, name: p.name, seenCount: 0,
                lastSeen: p.added, source: .userCreated)
    }
}
