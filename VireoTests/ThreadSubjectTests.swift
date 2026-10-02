import XCTest
@testable import Vireo

/// Expanded child rows drop the subject when it only restates the thread's
/// ("Re: Hello and question" under a parent row that already says "Hello and
/// question"), and keep it when someone actually changed it.
final class ThreadSubjectTests: XCTestCase {

    func testNormalizedStripsReplyAndForwardPrefixes() {
        XCTAssertEqual(ThreadSubject.normalized("Re: Hello and question"), "hello and question")
        XCTAssertEqual(ThreadSubject.normalized("RE: Re: Fwd: Hello and question"), "hello and question")
        XCTAssertEqual(ThreadSubject.normalized("Fw: Hello"), "hello")
        XCTAssertEqual(ThreadSubject.normalized("AW: WG: Hallo"), "hallo")
        XCTAssertEqual(ThreadSubject.normalized("Re[2]: Hello"), "hello")
        XCTAssertEqual(ThreadSubject.normalized("  Re:   Hello   and  question "), "hello and question")
    }

    func testNormalizedKeepsWordsThatMerelyStartWithAPrefix() {
        XCTAssertEqual(ThreadSubject.normalized("Review: Q3 plan"), "review: q3 plan")
        XCTAssertEqual(ThreadSubject.normalized("Awesome news"), "awesome news")
    }

    func testRepliesDoNotDiffer() {
        XCTAssertFalse(ThreadSubject.differsMaterially("Re: Hello and question", from: "Hello and question"))
        XCTAssertFalse(ThreadSubject.differsMaterially("Hello and question", from: "Re: Hello and question"))
        XCTAssertFalse(ThreadSubject.differsMaterially("FWD: hello AND question", from: "Hello and question"))
    }

    func testChangedSubjectDiffers() {
        XCTAssertTrue(ThreadSubject.differsMaterially("Re: Hello and question (new date)", from: "Hello and question"))
        XCTAssertTrue(ThreadSubject.differsMaterially("Dinner Friday?", from: "Hello and question"))
    }

    func testEmptyChildSubjectNeverShows() {
        XCTAssertFalse(ThreadSubject.differsMaterially("", from: "Hello"))
        XCTAssertFalse(ThreadSubject.differsMaterially("Re:", from: "Hello"))
    }
}
