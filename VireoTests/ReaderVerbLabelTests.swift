import XCTest
@testable import Vireo

/// The reader's verb labels (MessageActions.readerLabel) are bare verbs.
/// They used to name their target — "Open Thread in New Window" on a single
/// email (field report 2026-10-04); the owner chose plain verbs everywhere.
final class ReaderVerbLabelTests: XCTestCase {

    func testEveryVerbIsBare() {
        XCTAssertEqual(MessageActions.readerLabel(.openInWindow), "Open in New Window")
        XCTAssertEqual(MessageActions.readerLabel(.moveToFolder), "Move to Folder")
        XCTAssertEqual(MessageActions.readerLabel(.addToFolder), "Add to Folder")
        XCTAssertEqual(MessageActions.readerLabel(.archive), "Archive")
        XCTAssertEqual(MessageActions.readerLabel(.trash), "Trash")
    }
}
