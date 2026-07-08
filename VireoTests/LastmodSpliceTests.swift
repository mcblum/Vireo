import XCTest
@testable import Vireo

/// Parsers behind the incremental new-mail splice (MessageListView.
/// spliceChangedThreads): the `notmuch count --lastmod` revision probe and the
/// `--output=threads` changed-thread listing.
final class LastmodSpliceTests: XCTestCase {

    func test_parseLastmod_readsCountUUIDRevision() {
        let rev = NotmuchClient.parseLastmod("71234\tb73b4c88-96f6-4bfa-9c44-5658c6c11cf9\t90210\n")
        XCTAssertEqual(rev, NotmuchClient.DatabaseRevision(
            uuid: "b73b4c88-96f6-4bfa-9c44-5658c6c11cf9", revision: 90210))
    }

    func test_parseLastmod_rejectsGarbage() {
        XCTAssertNil(NotmuchClient.parseLastmod(""))
        XCTAssertNil(NotmuchClient.parseLastmod("71234"))
        XCTAssertNil(NotmuchClient.parseLastmod("count uuid not-a-number"))
    }

    func test_parseThreadIDs_stripsPrefixAndSkipsNoise() {
        let out = "thread:0000000000019f42\nthread:0000000000021c11\nnot-a-thread-line\n"
        XCTAssertEqual(NotmuchClient.parseThreadIDs(out),
                       ["0000000000019f42", "0000000000021c11"])
        XCTAssertEqual(NotmuchClient.parseThreadIDs(""), [])
    }
}
