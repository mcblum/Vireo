import Foundation

/// Parsing what someone types into a mailing list's add field.
///
/// A list member is a plain `EmailAddress` — name plus address, stored
/// literally, with no reference into the harvested contact store
/// (`MailingList.members`). So a person Vireo has never seen mail from is a
/// perfectly good member; they just can't be found by the autocomplete, which
/// only knows people who have appeared in your mail. Typing them in is the
/// whole answer, and this is the parse that makes it work.
///
/// Three shapes, because people type all three (owner request, 2026-09-18 —
/// "a way to add a person to a mailing list and just specify their name /
/// email"):
///
///     jane@example.com
///     Jane Doe <jane@example.com>
///     Jane Doe jane@example.com
///
/// The third is the one that used to fail. `EmailAddress.parse` only finds a
/// name when it's wrapped in angle brackets, so "Jane Doe jane@example.com"
/// parsed as an address of that entire string and failed the shape check —
/// the field rejected a perfectly clear instruction.
enum MailingListMemberEntry {
    enum Outcome: Equatable {
        case member(EmailAddress)
        /// Nothing in the text looks like an address at all.
        case missingAddress
        /// Something has an "@" but isn't a deliverable shape.
        case malformed(String)
    }

    static func parse(_ raw: String) -> Outcome {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ","))
            .trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .missingAddress }

        // Angle-bracket form is already the wire format — let EmailAddress own it.
        if trimmed.contains("<"), trimmed.contains(">") {
            let parsed = EmailAddress.parse(trimmed)
            return EmailAddress.isValidShape(parsed.address)
                ? .member(parsed) : .malformed(parsed.address)
        }

        // Otherwise the address is the last whitespace-separated token that
        // carries an "@"; everything before it is the display name. Taking the
        // LAST such token (rather than the first) means a name containing an @
        // can't steal the address.
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let addressIndex = tokens.lastIndex(where: { $0.contains("@") }) else {
            return .missingAddress
        }
        let address = tokens[addressIndex].trimmingCharacters(in: CharacterSet(charactersIn: "<>,"))
        guard EmailAddress.isValidShape(address) else { return .malformed(address) }

        let name = tokens[..<addressIndex].joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            .trimmingCharacters(in: .whitespaces)
        return .member(EmailAddress(name: name.isEmpty ? nil : name, address: address))
    }
}
