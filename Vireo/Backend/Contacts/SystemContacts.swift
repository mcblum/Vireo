import Foundation
import Contacts
import AppKit

/// What we surface from the macOS address book for a contact card.
struct SystemContact {
    let identifier: String
    let fullName: String?
    let organization: String?
    let phones: [(label: String, number: String)]
    let emails: [String]
    let imageData: Data?
}

/// Thin wrapper over `CNContactStore` for contact-card enrichment. Looks up a
/// person by email address and returns the few fields the card shows. Access is
/// requested lazily the first time a card needs it.
actor SystemContacts {
    private let store = CNContactStore()
    private var cache: [String: SystemContact?] = [:]   // address → result (nil = not found)

    private static let keys: [CNKeyDescriptor] = [
        CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey,
        CNContactEmailAddressesKey, CNContactPhoneNumbersKey,
        CNContactImageDataKey, CNContactThumbnailImageDataKey,
    ].map { $0 as CNKeyDescriptor }

    /// Current authorization, without prompting.
    nonisolated var authorization: CNAuthorizationStatus { Self.status }

    /// The macOS address book's authorization — except in an XCTest host,
    /// which reports `.denied`: the host is the real, signed app and inherits
    /// its Contacts grant, so without this every `AppState` in a test run (the
    /// host's own included) enumerated the developer's REAL address book, and
    /// "Add to Contacts" could write to it (TestHostIsolation).
    private static var status: CNAuthorizationStatus {
        TestHostIsolation.isActive ? .denied : CNContactStore.authorizationStatus(for: .contacts)
    }

    /// Ask for Contacts access if we haven't decided yet. Returns whether we can read.
    func ensureAccess() async -> Bool {
        switch Self.status {
        case .authorized: return true
        case .notDetermined:
            return (try? await store.requestAccess(for: .contacts)) ?? false
        default:
            return false   // denied / restricted — card falls back to harvested data
        }
    }

    /// The system contact matching `address`, or nil if none / no access. Cached.
    func contact(for address: String) async -> SystemContact? {
        let key = address.lowercased()
        if let hit = cache[key] { return hit }
        guard await ensureAccess() else { cache[key] = .some(nil); return nil }

        let predicate = CNContact.predicateForContacts(matchingEmailAddress: address)
        let found = try? store.unifiedContacts(matching: predicate, keysToFetch: Self.keys)
        let result = found?.first.map(Self.map)
        cache[key] = .some(result)
        return result
    }

    /// Every email address in the macOS address book, lowercased — used to seed the
    /// trusted-sender allowlist. Enumerates ONLY when access is already granted, so
    /// building the allowlist at launch never triggers a permission prompt on its own.
    func allEmails() async -> Set<String> {
        guard Self.status == .authorized else { return [] }
        let request = CNContactFetchRequest(keysToFetch: [CNContactEmailAddressesKey as CNKeyDescriptor])
        var out: Set<String> = []
        try? store.enumerateContacts(with: request) { contact, _ in
            for e in contact.emailAddresses {
                let a = (e.value as String).lowercased().trimmingCharacters(in: .whitespaces)
                if !a.isEmpty { out.insert(a) }
            }
        }
        return out
    }

    /// Everyone in the macOS address book who has an email address, as
    /// name+address pairs — the autocomplete's third source (0.0.81). One
    /// entry per address, so a person with work and home addresses is offered
    /// under both.
    ///
    /// Like `allEmails`, enumerates ONLY when access is already granted, so
    /// nothing here can trigger a permission prompt on its own — the prompt is
    /// Settings' business (`ensureAccess`), not a side effect of typing.
    func allPeople() async -> [(name: String?, address: String)] {
        guard Self.status == .authorized else { return [] }
        let request = CNContactFetchRequest(keysToFetch: [
            CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey,
        ].map { $0 as CNKeyDescriptor })
        var out: [(name: String?, address: String)] = []
        try? store.enumerateContacts(with: request) { contact, _ in
            let full = [contact.givenName, contact.familyName]
                .filter { !$0.isEmpty }.joined(separator: " ")
            for e in contact.emailAddresses {
                let a = (e.value as String).trimmingCharacters(in: .whitespaces)
                guard !a.isEmpty else { continue }
                out.append((name: full.isEmpty ? nil : full, address: a))
            }
        }
        return out
    }

    /// Create a new address-book contact (card "Add to Contacts" action).
    /// Returns the new identifier, or nil if access/save failed.
    func add(name: String?, email: String) async -> String? {
        guard await ensureAccess() else { return nil }
        let c = CNMutableContact()
        if let name, !name.isEmpty {
            let parts = name.split(separator: " ", maxSplits: 1).map(String.init)
            c.givenName = parts.first ?? ""
            if parts.count > 1 { c.familyName = parts[1] }
        }
        c.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: email as NSString)]
        let request = CNSaveRequest()
        request.add(c, toContainerWithIdentifier: nil)
        do {
            try store.execute(request)
            cache[email.lowercased()] = nil   // invalidate so the next lookup finds it
            return c.identifier
        } catch {
            return nil
        }
    }

    private static func map(_ c: CNContact) -> SystemContact {
        let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        return SystemContact(
            identifier: c.identifier,
            fullName: name.isEmpty ? nil : name,
            organization: c.organizationName.isEmpty ? nil : c.organizationName,
            phones: c.phoneNumbers.map {
                (label: $0.label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? "",
                 number: $0.value.stringValue)
            },
            emails: c.emailAddresses.map { $0.value as String },
            imageData: c.imageData ?? c.thumbnailImageData)
    }
}
