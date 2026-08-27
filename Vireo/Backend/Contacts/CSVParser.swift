import Foundation

/// Minimal RFC 4180 CSV parser for mailing-list import. Pure and dependency-
/// free — the repo had NO quote-aware CSV handling before this (the only
/// comma-splitting around is `EmailAddress.parseList`, which is a naive split
/// and breaks on `"Doe, Jane" <jane@x>`), so this exists rather than reusing.
///
/// Handles: quoted fields with embedded commas/newlines/escaped quotes (`""`),
/// CRLF and LF records, a UTF-8 BOM, and a trailing newline. Ragged rows are
/// returned as-is — the import layer decides what a short row means.
enum CSVParser {
    static func parse(_ text: String) -> [[String]] {
        var input = Substring(text)
        if input.hasPrefix("\u{FEFF}") { input = input.dropFirst() }   // BOM

        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var i = input.startIndex

        func endField() { row.append(field); field = "" }
        func endRow() { endField(); rows.append(row); row = [] }

        while i < input.endIndex {
            let c = input[i]
            if inQuotes {
                if c == "\"" {
                    let next = input.index(after: i)
                    if next < input.endIndex, input[next] == "\"" {
                        field.append("\"")            // escaped quote
                        i = next
                    } else {
                        inQuotes = false              // closing quote
                    }
                } else {
                    field.append(c)                   // commas/newlines ride verbatim
                }
            } else {
                switch c {
                case "\"": inQuotes = true
                case ",":  endField()
                // Swift groups CRLF into ONE Character (grapheme cluster), so
                // "\r\n" is its own case — a `c == "\r"` branch with a "\n"
                // lookahead never fires on a CRLF file.
                case "\r\n", "\r", "\n": endRow()
                default:   field.append(c)
                }
            }
            i = input.index(after: i)
        }
        // Final record when the file doesn't end in a newline.
        if !field.isEmpty || !row.isEmpty { endRow() }
        // A trailing newline produces one empty single-field record — drop it,
        // along with any fully-empty lines (spreadsheet exports pad with them).
        return rows.filter { !$0.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty } }
    }
}

/// Turns a parsed CSV into mailing-list members: guesses which columns hold
/// the email and the name (the user can override in the import sheet), and
/// reports every skipped row explicitly — an import must never silently drop
/// people.
struct MailingListImport {
    /// The parsed file plus the column guesses, shown in the mapping sheet.
    struct Plan {
        var headers: [String]      // synthesized ("Column 1"…) when the file has none
        var rows: [[String]]       // data rows only
        /// Whether row 0 of the FILE was a header — display math: data row N
        /// is file line N + 1 when true (so "line 19" matches what the user
        /// sees opening the CSV in a spreadsheet).
        var hasHeader: Bool
        var emailColumn: Int?
        var nameColumn: Int?
        /// Separate given/family columns to join when no single name column
        /// exists ("First Name" + "Last Name" exports).
        var firstNameColumn: Int?
        var lastNameColumn: Int?
    }

    struct SkippedRow: Equatable {
        let rowNumber: Int         // 1-based, counting data rows
        let value: String          // what sat in the email cell
    }

    struct Result {
        var members: [EmailAddress]
        var skipped: [SkippedRow]
    }

    /// Parse + guess. Returns nil for an empty file.
    static func plan(from text: String) -> Plan? {
        let parsed = CSVParser.parse(text)
        guard let first = parsed.first else { return nil }

        // Header detection: a header row does not itself contain an email
        // address. If any cell of row 0 is shaped like one, the file has no
        // header — synthesize column names and keep row 0 as data.
        let hasHeader = !first.contains { EmailAddress.isValidShape($0.trimmingCharacters(in: .whitespaces)) }
        let headers = hasHeader
            ? first.map { $0.trimmingCharacters(in: .whitespaces) }
            : (0..<first.count).map { "Column \($0 + 1)" }
        let rows = hasHeader ? Array(parsed.dropFirst()) : parsed

        var plan = Plan(headers: headers, rows: rows, hasHeader: hasHeader,
                        emailColumn: nil, nameColumn: nil,
                        firstNameColumn: nil, lastNameColumn: nil)

        if hasHeader {
            plan.emailColumn = headers.firstIndex { matchesEmailHeader($0) }
            plan.nameColumn = headers.firstIndex { matchesNameHeader($0) }
            if plan.nameColumn == nil {
                plan.firstNameColumn = headers.firstIndex { matchesFirstNameHeader($0) }
                plan.lastNameColumn = headers.firstIndex { matchesLastNameHeader($0) }
            }
        }
        // No header (or no header matched): the first column whose first
        // data value is address-shaped.
        if plan.emailColumn == nil, let probe = rows.first {
            plan.emailColumn = probe.firstIndex { EmailAddress.isValidShape($0.trimmingCharacters(in: .whitespaces)) }
        }
        return plan
    }

    /// Extract members with the (possibly user-overridden) column choices.
    /// Rows whose email cell isn't address-shaped are skipped AND reported.
    /// Duplicate addresses within the file keep the first row's name.
    static func members(rows: [[String]], emailColumn: Int,
                        nameColumn: Int? = nil,
                        firstNameColumn: Int? = nil, lastNameColumn: Int? = nil) -> Result {
        var seen = Set<String>()
        var members: [EmailAddress] = []
        var skipped: [SkippedRow] = []
        for (index, row) in rows.enumerated() {
            let raw = cell(row, emailColumn).trimmingCharacters(in: .whitespaces)
            // Cells like `Jane <jane@x.com>` (some exports) parse down to the address.
            let parsed = EmailAddress.parse(raw)
            guard EmailAddress.isValidShape(parsed.address) else {
                skipped.append(SkippedRow(rowNumber: index + 1, value: raw))
                continue
            }
            guard seen.insert(parsed.address.lowercased()).inserted else { continue }

            var name: String?
            if let nameColumn {
                let n = cell(row, nameColumn).trimmingCharacters(in: .whitespaces)
                if !n.isEmpty { name = n }
            } else {
                let first = firstNameColumn.map { cell(row, $0).trimmingCharacters(in: .whitespaces) } ?? ""
                let last = lastNameColumn.map { cell(row, $0).trimmingCharacters(in: .whitespaces) } ?? ""
                let joined = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
                if !joined.isEmpty { name = joined }
            }
            members.append(EmailAddress(name: name ?? parsed.name, address: parsed.address))
        }
        return Result(members: members, skipped: skipped)
    }

    private static func cell(_ row: [String], _ index: Int) -> String {
        row.indices.contains(index) ? row[index] : ""
    }

    // MARK: - Header matching (case-insensitive, punctuation-tolerant)

    private static func normalized(_ h: String) -> String {
        h.lowercased().filter { $0.isLetter }
    }
    static func matchesEmailHeader(_ h: String) -> Bool {
        let n = normalized(h)
        return n.contains("email") || n == "address" || n == "emailaddress"
    }
    static func matchesNameHeader(_ h: String) -> Bool {
        let n = normalized(h)
        return n == "name" || n == "fullname" || n == "displayname" || n == "contactname"
    }
    static func matchesFirstNameHeader(_ h: String) -> Bool {
        let n = normalized(h)
        return n == "firstname" || n == "first" || n == "givenname"
    }
    static func matchesLastNameHeader(_ h: String) -> Bool {
        let n = normalized(h)
        return n == "lastname" || n == "last" || n == "surname" || n == "familyname"
    }
}
