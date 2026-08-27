import XCTest
@testable import Vireo

/// The RFC 4180 parser + import planning that feed mailing-list CSV import.
/// Pure logic — no store, no disk.
final class CSVParserTests: XCTestCase {

    // MARK: - Parser

    func test_simpleRows() {
        XCTAssertEqual(CSVParser.parse("a,b,c\nd,e,f"),
                       [["a", "b", "c"], ["d", "e", "f"]])
    }

    func test_crlfRecords() {
        XCTAssertEqual(CSVParser.parse("a,b\r\nc,d\r\n"),
                       [["a", "b"], ["c", "d"]])
    }

    func test_quotedFieldWithComma() {
        XCTAssertEqual(CSVParser.parse("\"Doe, Jane\",jane@example.com"),
                       [["Doe, Jane", "jane@example.com"]])
    }

    func test_quotedFieldWithEscapedQuote() {
        XCTAssertEqual(CSVParser.parse("\"say \"\"hi\"\"\",x"),
                       [["say \"hi\"", "x"]])
    }

    func test_quotedFieldWithEmbeddedNewline() {
        XCTAssertEqual(CSVParser.parse("\"line1\nline2\",x\ny,z"),
                       [["line1\nline2", "x"], ["y", "z"]])
    }

    func test_utf8BOMStripped() {
        XCTAssertEqual(CSVParser.parse("\u{FEFF}email\njane@x.com"),
                       [["email"], ["jane@x.com"]])
    }

    func test_trailingNewlineAndBlankLinesDropped() {
        XCTAssertEqual(CSVParser.parse("a,b\n\n , \nc,d\n"),
                       [["a", "b"], ["c", "d"]])
    }

    func test_raggedRowsSurviveAsIs() {
        XCTAssertEqual(CSVParser.parse("a,b,c\nd\ne,f"),
                       [["a", "b", "c"], ["d"], ["e", "f"]])
    }

    func test_emptyFieldsKept() {
        XCTAssertEqual(CSVParser.parse("a,,c"), [["a", "", "c"]])
    }

    // MARK: - Plan (header + column guessing)

    func test_planGuessesEmailAndNameHeaders() throws {
        let plan = try XCTUnwrap(MailingListImport.plan(from:
            "Full Name,E-mail Address\nJane Doe,jane@x.com"))
        XCTAssertEqual(plan.headers, ["Full Name", "E-mail Address"])
        XCTAssertTrue(plan.hasHeader)   // display shows FILE lines: data row N = line N+1
        XCTAssertEqual(plan.emailColumn, 1)
        XCTAssertEqual(plan.nameColumn, 0)
        XCTAssertEqual(plan.rows, [["Jane Doe", "jane@x.com"]])
    }

    func test_planGuessesFirstLastNameColumns() throws {
        let plan = try XCTUnwrap(MailingListImport.plan(from:
            "First Name,Last Name,Email\nJane,Doe,jane@x.com"))
        XCTAssertEqual(plan.emailColumn, 2)
        XCTAssertNil(plan.nameColumn)
        XCTAssertEqual(plan.firstNameColumn, 0)
        XCTAssertEqual(plan.lastNameColumn, 1)
    }

    func test_planDetectsHeaderlessFile() throws {
        let plan = try XCTUnwrap(MailingListImport.plan(from:
            "Jane Doe,jane@x.com\nJohn,john@x.com"))
        XCTAssertEqual(plan.headers, ["Column 1", "Column 2"])
        XCTAssertFalse(plan.hasHeader)
        XCTAssertEqual(plan.rows.count, 2)          // row 0 is DATA, not a header
        XCTAssertEqual(plan.emailColumn, 1)         // probed from the first data row
    }

    func test_planEmptyFileIsNil() {
        XCTAssertNil(MailingListImport.plan(from: ""))
    }

    // MARK: - Member extraction

    func test_membersSkipAndReportInvalidRows() {
        let result = MailingListImport.members(
            rows: [["Jane", "jane@x.com"], ["Bob", "not-an-email"], ["", ""]],
            emailColumn: 1, nameColumn: 0)
        XCTAssertEqual(result.members, [EmailAddress(name: "Jane", address: "jane@x.com")])
        XCTAssertEqual(result.skipped,
                       [.init(rowNumber: 2, value: "not-an-email"), .init(rowNumber: 3, value: "")])
    }

    func test_membersDedupeCaseInsensitively_firstRowWins() {
        let result = MailingListImport.members(
            rows: [["Jane", "jane@x.com"], ["Janet", "JANE@X.COM"]],
            emailColumn: 1, nameColumn: 0)
        XCTAssertEqual(result.members, [EmailAddress(name: "Jane", address: "jane@x.com")])
        XCTAssertTrue(result.skipped.isEmpty)       // a duplicate is not an error
    }

    func test_membersJoinFirstAndLastNames() {
        let result = MailingListImport.members(
            rows: [["Jane", "Doe", "jane@x.com"], ["", "Solo", "solo@x.com"]],
            emailColumn: 2, firstNameColumn: 0, lastNameColumn: 1)
        XCTAssertEqual(result.members, [EmailAddress(name: "Jane Doe", address: "jane@x.com"),
                                        EmailAddress(name: "Solo", address: "solo@x.com")])
    }

    func test_membersParseAngleBracketCells() {
        let result = MailingListImport.members(
            rows: [["\"Doe, Jane\" <jane@x.com>"]], emailColumn: 0)
        XCTAssertEqual(result.members, [EmailAddress(name: "Doe, Jane", address: "jane@x.com")])
    }

    func test_membersRaggedRowMissingEmailCellIsSkipped() {
        let result = MailingListImport.members(rows: [["only-name"]], emailColumn: 1)
        XCTAssertEqual(result.members, [])
        XCTAssertEqual(result.skipped, [.init(rowNumber: 1, value: "")])
    }
}
