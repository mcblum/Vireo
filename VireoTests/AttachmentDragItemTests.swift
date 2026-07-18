import XCTest
import UniformTypeIdentifiers
@testable import Vireo

final class AttachmentDragItemTests: XCTestCase {

    private func item(_ filename: String, mime: String) -> AttachmentDragItem {
        AttachmentDragItem(filename: filename, mimeType: mime) { Data() }
    }

    // MARK: - contentType

    func testContentTypeFromExtensionBeatsGenericMime() {
        // Senders routinely declare octet-stream; the extension is the truth.
        XCTAssertEqual(item("Invoice.pdf", mime: "application/octet-stream").contentType, .pdf)
        XCTAssertEqual(item("photo.JPG", mime: "application/octet-stream").contentType, .jpeg)
    }

    func testContentTypeFallsBackToMimeWithoutExtension() {
        XCTAssertEqual(item("scan", mime: "image/png").contentType, .png)
        XCTAssertEqual(item("scan", mime: "image/png; name=scan").contentType, .png)
    }

    func testContentTypeFallsBackToDataWhenUnknown() {
        XCTAssertEqual(item("blob", mime: "application/x-vireo-mystery").contentType, .data)
    }

    func testCommonEmailTypesConformToAPromisedRepresentation() {
        XCTAssertTrue(item("a.csv", mime: "text/csv").contentType.conforms(to: .commaSeparatedText))
        XCTAssertTrue(item("a.zip", mime: "application/zip").contentType.conforms(to: .zip))
        XCTAssertTrue(item("a.heic", mime: "image/heic").contentType.conforms(to: .heic))
    }

    // MARK: - safeFilename

    func testSafeFilenameKeepsOrdinaryNames() {
        XCTAssertEqual(AttachmentStaging.safeFilename("Invoice March.pdf"), "Invoice March.pdf")
    }

    func testSafeFilenameStripsPathSeparators() {
        XCTAssertEqual(AttachmentStaging.safeFilename("../../etc/passwd"), "..-..-etc-passwd")
        XCTAssertEqual(AttachmentStaging.safeFilename("a/b:c.txt"), "a-b-c.txt")
    }

    func testSafeFilenameStripsControlCharacters() {
        XCTAssertEqual(AttachmentStaging.safeFilename("re\u{0000}port\n.pdf"), "report.pdf")
    }

    func testSafeFilenameFallsBackWhenEmptyOrDotsOnly() {
        XCTAssertEqual(AttachmentStaging.safeFilename(""), "attachment")
        XCTAssertEqual(AttachmentStaging.safeFilename("   "), "attachment")
        XCTAssertEqual(AttachmentStaging.safeFilename(".."), "attachment")
    }

    // MARK: - stage

    func testStageWritesDataUnderExactFilename() throws {
        let data = Data("hello".utf8)
        let url = try AttachmentStaging.stage(data: data, filename: "note.txt")
        XCTAssertEqual(url.lastPathComponent, "note.txt")
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testStageRepeatedDragsOfSameNameDoNotCollide() throws {
        let first = try AttachmentStaging.stage(data: Data("one".utf8), filename: "same.txt")
        let second = try AttachmentStaging.stage(data: Data("two".utf8), filename: "same.txt")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("two".utf8))
    }
}
