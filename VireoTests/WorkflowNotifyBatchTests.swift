import XCTest
@testable import Vireo

/// The §8 batched-notify decision: one arrival tick that fires a workflow's
/// notify for N>1 messages posts ONE "(+N more)" banner (the pipeline shape),
/// while a lone match keeps full templated rendering. The decision is pure
/// (`WorkflowNotifyBatch.banners`), so it's tested without the engine.
@MainActor
final class WorkflowNotifyBatchTests: XCTestCase {

    private typealias Batch = AppState.WorkflowNotifyBatch

    private func pending(_ mid: String, subject: String = "s", from: String = "f",
                         priority: NotificationPipeline.Priority = .standard,
                         sound: Bool = true, summaryPending: Bool = false) -> Batch.Pending {
        .init(priority: priority, sound: sound, template: "{{subject}}",
              messageID: mid, subject: subject, from: from,
              context: WorkflowTemplate.Context(subject: subject, from: from),
              summaryPending: summaryPending)
    }

    func test_singleMatch_staysSingle_fullRender() {
        let banners = Batch.banners(for: [pending("m1", subject: "Dinner?")])
        XCTAssertEqual(banners.count, 1)
        guard case let .single(p) = banners[0] else { return XCTFail("expected single") }
        XCTAssertEqual(p.messageID, "m1")
        // A single banner renders the template — the caller renders p.template
        // against p.context; here we only assert the decision kept it single.
    }

    func test_multipleMatches_collapseToOneBatchedBanner() {
        let banners = Batch.banners(for: [
            pending("m1", subject: "First", from: "Alice"),
            pending("m2", subject: "Second", from: "Bob"),
            pending("m3", subject: "Third", from: "Carol"),
        ])
        XCTAssertEqual(banners.count, 1, "N messages → ONE banner")
        guard case let .batched(bucket) = banners[0] else {
            return XCTFail("expected batched")
        }
        XCTAssertEqual(bucket[0].subject, "First", "batched body leads with the first match's subject")
        XCTAssertEqual(bucket.count - 1, 2)
        XCTAssertEqual(bucket[0].from, "Alice", "subtitle is the first match's sender")
        XCTAssertEqual(bucket.map(\.messageID), ["m1", "m2", "m3"],
                       "every id rides along so Mark Read clears them all")
        XCTAssertEqual(bucket[0].priority, .standard)
        XCTAssertTrue(bucket[0].sound)
    }

    func test_batchedBody_matchesPipelinePhrasing() {
        XCTAssertEqual(Batch.batchedBody(subject: "Field trip", extra: 4),
                       "Field trip  (+4 more)")
    }

    func test_differentDeliveryStyles_neverMerge() {
        // Same workflow, one timeSensitive + two quiet → two banners, each
        // internally correct (the quiet pair batches).
        let banners = Batch.banners(for: [
            pending("m1", subject: "Loud", priority: .timeSensitive),
            pending("m2", subject: "Quiet one", priority: .quiet, sound: false),
            pending("m3", subject: "Quiet two", priority: .quiet, sound: false),
        ])
        XCTAssertEqual(banners.count, 2, "different priorities never share a banner")
        guard case .single(let loud) = banners[0] else { return XCTFail("first is single") }
        XCTAssertEqual(loud.subject, "Loud")
        guard case let .batched(bucket) = banners[1] else {
            return XCTFail("second is batched")
        }
        XCTAssertEqual(bucket[0].subject, "Quiet one")
        XCTAssertEqual(bucket.count - 1, 1)
        XCTAssertEqual(bucket.map(\.messageID), ["m2", "m3"])
        XCTAssertEqual(bucket[0].priority, .quiet)
        XCTAssertFalse(bucket[0].sound, "the quiet pair keeps sound off")
    }

    func test_soundIsPartOfTheStyleKey() {
        // Same priority, differing sound → two banners (sound is a delivery
        // property that must survive into the banner).
        let banners = Batch.banners(for: [
            pending("m1", priority: .standard, sound: true),
            pending("m2", priority: .standard, sound: false),
        ])
        XCTAssertEqual(banners.count, 2)
    }

    func test_emptyPendings_yieldNoBanners() {
        XCTAssertTrue(Batch.banners(for: []).isEmpty)
    }
}
