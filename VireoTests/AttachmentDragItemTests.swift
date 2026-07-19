import XCTest
import UniformTypeIdentifiers
@testable import Vireo

final class AttachmentDragItemTests: XCTestCase {

    private func item(_ filename: String, mime: String,
                      fetch: @escaping @Sendable () async throws -> Data = { Data() }) -> AttachmentDragItem {
        AttachmentDragItem(filename: filename, mimeType: mime, fetch: fetch)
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

    func testCommonEmailTypesDeriveConcreteTypes() {
        XCTAssertTrue(item("a.csv", mime: "text/csv").contentType.conforms(to: .commaSeparatedText))
        XCTAssertTrue(item("a.zip", mime: "application/zip").contentType.conforms(to: .zip))
        XCTAssertTrue(item("a.heic", mime: "image/heic").contentType.conforms(to: .heic))
    }

    // MARK: - safeFilename

    func testSafeFilenameKeepsOrdinaryNames() {
        XCTAssertEqual(AttachmentSanitizer.safeFilename("Invoice March.pdf"), "Invoice March.pdf")
    }

    func testSafeFilenameStripsPathSeparators() {
        XCTAssertEqual(AttachmentSanitizer.safeFilename("../../etc/passwd"), "..-..-etc-passwd")
        XCTAssertEqual(AttachmentSanitizer.safeFilename("a/b:c.txt"), "a-b-c.txt")
    }

    func testSafeFilenameStripsControlCharacters() {
        XCTAssertEqual(AttachmentSanitizer.safeFilename("re\u{0000}port\n.pdf"), "report.pdf")
    }

    func testSafeFilenameFallsBackWhenEmptyOrDotsOnly() {
        XCTAssertEqual(AttachmentSanitizer.safeFilename(""), "attachment")
        XCTAssertEqual(AttachmentSanitizer.safeFilename("   "), "attachment")
        XCTAssertEqual(AttachmentSanitizer.safeFilename(".."), "attachment")
    }

    // MARK: - File promise provider

    func testPromiseProviderExportsDerivedFileType() {
        let provider = AttachmentFilePromiseProvider(item: item("Invoice.pdf", mime: "application/octet-stream"))
        XCTAssertEqual(provider.fileType, UTType.pdf.identifier)
    }

    func testPromiseProviderRetainsItsDelegate() {
        // NSFilePromiseProvider.delegate is weak — without the provider holding
        // a strong reference, the delegate would deallocate before the drop.
        let provider = AttachmentFilePromiseProvider(item: item("a.pdf", mime: "application/pdf"))
        XCTAssertNotNil(provider.delegate)
    }

    func testPromisedFilenameIsExactOriginalName() {
        // THE bug this pins: the promised name (what Finder uses for the
        // dropped file) must be the attachment's own filename + extension —
        // never a type-derived placeholder like "data".
        let delegate = AttachmentPromiseDelegate(item: item("Invoice March.pdf", mime: "application/pdf"))
        XCTAssertEqual(delegate.filePromiseProvider(NSFilePromiseProvider(),
                                                    fileNameForType: UTType.pdf.identifier),
                       "Invoice March.pdf")
    }

    func testPromisedFilenameSanitizesHostileNames() {
        let delegate = AttachmentPromiseDelegate(item: item("../../etc/passwd", mime: "application/octet-stream"))
        XCTAssertEqual(delegate.filePromiseProvider(NSFilePromiseProvider(),
                                                    fileNameForType: UTType.data.identifier),
                       "..-..-etc-passwd")
    }

    func testWritePromiseWritesFetchedBytesToDestination() throws {
        let payload = Data("hello".utf8)
        let delegate = AttachmentPromiseDelegate(item: item("note.txt", mime: "text/plain") { payload })
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("promise-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }

        let done = expectation(description: "promise fulfilled")
        delegate.filePromiseProvider(NSFilePromiseProvider(), writePromiseTo: url) { error in
            XCTAssertNil(error)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try Data(contentsOf: url), payload)
    }

    func testWritePromiseSurfacesFetchFailure() {
        struct Boom: Error {}
        let delegate = AttachmentPromiseDelegate(item: item("x.pdf", mime: "application/pdf") { throw Boom() })
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("promise-\(UUID().uuidString).pdf")

        let done = expectation(description: "promise failed")
        delegate.filePromiseProvider(NSFilePromiseProvider(), writePromiseTo: url) { error in
            XCTAssertNotNil(error)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
