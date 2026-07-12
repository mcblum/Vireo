import XCTest
@testable import Vireo

/// `RawMessageSource.load` — the core of "View Raw Source": read a maildir file
/// verbatim, lossy-decode whatever bytes are there, and cap how much comes back.
final class RawMessageSourceTests: XCTestCase {
    /// A scratch file under the test run's temp dir, cleaned up after each test.
    private var tempURL: URL!

    override func setUp() {
        super.setUp()
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("RawMessageSourceTests-\(UUID().uuidString).eml")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempURL)
        tempURL = nil
        super.tearDown()
    }

    private func write(_ data: Data) {
        try? data.write(to: tempURL)
    }

    func test_readsFileVerbatim() {
        let body = "From: a@b.com\r\nSubject: Hello\r\n\r\nBody text.\r\n"
        write(Data(body.utf8))

        let content = RawMessageSource.load(path: tempURL.path)

        XCTAssertEqual(content?.text, body)
        XCTAssertEqual(content?.isTruncated, false)
        XCTAssertEqual(content?.byteCount, body.utf8.count)
    }

    func test_lossyDecodesNonUTF8Bytes() {
        // 0xFF is not valid UTF-8 anywhere — a real raw file can carry a
        // non-UTF8-encoded header or body (Latin-1 subject, binary noise).
        var bytes = Array("Subject: bad-".utf8)
        bytes.append(contentsOf: [0xFF, 0xFE])
        bytes.append(contentsOf: Array("-byte\r\n".utf8))
        write(Data(bytes))

        let content = RawMessageSource.load(path: tempURL.path)

        // Must not fail/return nil, and the replacement character stands in for
        // the invalid bytes rather than the read silently dropping or crashing.
        XCTAssertNotNil(content)
        XCTAssertTrue(content!.text.contains("Subject: bad-"))
        XCTAssertTrue(content!.text.contains("\u{FFFD}"))
        XCTAssertTrue(content!.text.contains("-byte"))
    }

    func test_truncatesAtTheCapAndReportsTheFullSize() {
        let body = String(repeating: "x", count: 1000)
        write(Data(body.utf8))

        let content = RawMessageSource.load(path: tempURL.path, cap: 100)

        XCTAssertEqual(content?.isTruncated, true)
        XCTAssertEqual(content?.byteCount, 1000)
        XCTAssertEqual(content?.text.utf8.count, 100)
    }

    func test_underTheCap_isNotTruncated() {
        let body = String(repeating: "x", count: 50)
        write(Data(body.utf8))

        let content = RawMessageSource.load(path: tempURL.path, cap: 100)

        XCTAssertEqual(content?.isTruncated, false)
        XCTAssertEqual(content?.text, body)
    }

    func test_missingFile_returnsNil() {
        XCTAssertNil(RawMessageSource.load(path: "/no/such/file/at/this/path.eml"))
    }
}
