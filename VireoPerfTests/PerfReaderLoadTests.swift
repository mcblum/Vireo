import XCTest
@testable import Vireo

/// Conversation load prep — `ReaderView.load()`'s non-UI part: the thread
/// read, the newest message's HTML classification, and the per-message
/// sanitize + linkify build and visible-content check that load() pre-warms
/// OFF main before it publishes the thread. Run the same way here (detached),
/// so the main-thread budget proves it stays off main and the wall budget
/// is what the user waits for between click and render.
@MainActor
final class PerfReaderLoadTests: XCTestCase {

    /// A 20-message conversation, half designed-newsletter HTML (~30 KB). Measured under load on
    /// 2026-10-06 (Debug, load avg 8–12: other agents building): longest main-thread block 8 ms,
    /// wall 1,736 ms. Budget ≈ 3×, 50 ms main floor. Re-baseline on a quiet machine.
    static let conversationBudget = PerfBudget(mainThreadMs: 50, wallMs: 5_500)

    /// One ~30 KB HTML message's reader build (uncached). Measured under load on 2026-10-06 (Debug,
    /// load avg 8–12: other agents building): median 74 ms. Budget ≈ 3×. Re-baseline on a quiet
    /// machine.
    static let singleBuildBudgetMs = 250

    private func conversation(_ run: String) -> [FakeNotmuchIndex.Message] {
        (0..<PerfScale.conversationLength).map { i in
            let p = PerfFixtures.parsedMessage(id: "conv-\(run)-\(i)@perf.example", thread: 7, index: i,
                                               html: i % 2 == 1)
            return FakeNotmuchIndex.Message(id: p.id, threadID: "conv-\(run)", from: p.from, to: p.to,
                                            subject: p.subject, date: p.date, body: p.body, isHTML: p.isHTML)
        }
    }

    func test_conversationLoadPrep_20Messages() async throws {
        let run = UUID().uuidString            // unique ids: ReaderHTML memoizes by message id
        let messages = conversation(run)
        let index = FakeNotmuchIndex(messages)
        var count = 0

        let report = try await MainThreadBudget.measure {
            let thread = try await index.showThread(messageID: messages[0].id, lane: .interactive)
            guard let newest = thread.last else { return }
            _ = await Task.detached(priority: .userInitiated) { HTMLMailKind.classify(newest) }.value
            await Task.detached(priority: .userInitiated) {
                for m in thread {
                    _ = ReaderHTML.built(m, reader: true, stripQuotes: true, loadRemote: false,
                                         preExpandQuotes: thread.count == 1)
                    _ = ReaderHTML.hasVisibleContent(m, stripQuotes: true, loadRemote: false)
                }
            }.value
            count = thread.count
        }

        XCTAssertEqual(count, PerfScale.conversationLength)
        assertWithinBudget(report, "reader conversation prep (20 messages)", Self.conversationBudget)
    }

    func test_singleHTMLMessageBuild() {
        var n = 0
        func fresh() -> ParsedMessage {
            n += 1
            return PerfFixtures.parsedMessage(id: "single-\(UUID().uuidString)-\(n)", thread: 3, index: n, html: true)
        }

        let median = medianMs {
            _ = ReaderHTML.built(fresh(), reader: true, stripQuotes: true, loadRemote: false)
        }
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()]) {
            _ = ReaderHTML.built(fresh(), reader: true, stripQuotes: true, loadRemote: false)
        }

        print("[perf] reader HTML build (one ~30 KB message): median \(median) ms — budget \(Self.singleBuildBudgetMs) ms")
        XCTAssertLessThanOrEqual(median, Self.singleBuildBudgetMs)
    }
}
