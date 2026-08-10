import XCTest
@testable import Vireo

/// The known-set DELTA rescreen (0.0.64): a correspondent-set change used to
/// strip `screened` from EVERY stranger (~10k messages) at most every 6h —
/// and the first contacts top-up after launch almost always changes the set,
/// so almost every relaunch bought a multi-sync re-crawl whose background
/// batch tag writes held the Xapian write lock under the user's interactive
/// reads (the 2026-08-08 "interactive tag took 300–700ms" bursts). The plan
/// is pure; these pin it.
final class StrangerRescreenTests: XCTestCase {

    func test_noSnapshot_fallsBackToBulk() {
        XCTAssertEqual(SpamPipeline.strangerRescreenPlan(previous: nil, current: ["a@x"]),
                       .full, "first pass after upgrading has nothing to diff")
    }

    func test_unchangedSet_isNoop() {
        XCTAssertEqual(SpamPipeline.strangerRescreenPlan(previous: ["a@x", "b@x"],
                                                         current: ["a@x", "b@x"]),
                       .none)
    }

    func test_smallDelta_namesExactSenders_sorted() {
        let plan = SpamPipeline.strangerRescreenPlan(previous: ["a@x", "b@x", "gone@x"],
                                                     current: ["a@x", "b@x", "new2@x", "new1@x"])
        XCTAssertEqual(plan, .delta(added: ["new1@x", "new2@x"], removed: ["gone@x"]))
    }

    func test_oversizedDelta_fallsBackToBulk() {
        let previous: Set<String> = []
        let current = Set((0..<150).map { "s\($0)@x" })
        XCTAssertEqual(SpamPipeline.strangerRescreenPlan(previous: previous, current: current),
                       .full, "a contacts re-prime is a bulk rescreen, not 150 chunked queries")
    }

    func test_senderClause_quotesAndLowercases() {
        XCTAssertEqual(SpamPipeline.senderClause(["New@X.example", "b@y.example"]),
                       #"(from:"new@x.example" or from:"b@y.example")"#)
    }
}
