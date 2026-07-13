import XCTest
@testable import Vireo

/// Layer-2 E2E: workflows firing on REAL arrivals through the production
/// pipeline — seed on the fixture server, `syncMail`, the detached
/// `runWorkflows()` evaluates the lastmod window, actions act (including
/// server-side IMAP moves), and a receipt lands in `WorkflowActivityLog`.
final class WorkflowE2ETests: XCTestCase {

    private var harness: E2EHarness!

    override func setUpWithError() throws {
        try XCTSkipUnless(IMAPFixture.isEnabled, IMAPFixture.skipMessage)
    }

    @MainActor
    override func tearDown() {
        harness?.shutdown()
        harness = nil
        super.tearDown()
    }

    /// An enabled arrival workflow: condition matches one of two seeded
    /// messages; a `tag` action lands locally, a `move` action files the
    /// message SERVER-SIDE into an auto-created folder; the non-matching
    /// message is untouched; the firing writes a clean receipt.
    @MainActor
    func test_arrivalWorkflow_tagsAndMovesServerSide_andWritesReceipt() async throws {
        let workflow = Workflow(name: "E2E receipts filer", enabled: true,
                                condition: "from:robot@e2e-wf.example",
                                actions: [.tag(add: ["e2e-wf-hit"], remove: [], freeform: false),
                                          .move(folder: "Receipts")])
        harness = try E2EHarness(chatHandler: { _ in FakeOllama.verdict(spam: false) },
                                 configure: { $0.workflows = [workflow] })

        // The FIRST workflow pass primes the lastmod watermark silently (by
        // design — enabling a workflow must not retroactively storm existing
        // mail). Sync once to prime, THEN seed the arrival.
        await harness.syncAndWait()
        try await harness.poll("workflow watermark priming") {
            self.harness.state.workflowState.watermark(for: workflow.id) != nil
        }

        let token = IMAPFixture.uniqueID("e2e-wf")
        let matchID = "\(token)-match@vireo.test"
        let missID = "\(token)-miss@vireo.test"
        try harness.seed(messageID: matchID, subject: "Your receipt \(token)",
                         from: "Robot <robot@e2e-wf.example>")
        try harness.seed(messageID: missID, subject: "Hello \(token)",
                         from: "A Human <human@vireo.test>")
        await harness.syncAndWait()

        // The tag action lands locally.
        try await harness.poll("the workflow's tag action") {
            await self.harness.count("id:\(matchID) and tag:e2e-wf-hit") == 1
        }

        // The move action files it server-side (folder auto-created); the op
        // rides the queue, so interleave syncs while polling.
        try await harness.poll("server-side move into Receipts", timeout: 60) {
            if (try? IMAPFixture.imapctl("uid-count", "Receipts", matchID)) == "1" { return true }
            await self.harness.syncAndWait()
            return (try? IMAPFixture.imapctl("uid-count", "Receipts", matchID)) == "1"
        }
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "INBOX", matchID), "0",
                       "the moved message must leave the server INBOX")

        // The non-matching message is untouched.
        XCTAssertEqual(try IMAPFixture.imapctl("uid-count", "INBOX", missID), "1")
        let missTagged = await harness.count("id:\(missID) and tag:e2e-wf-hit")
        XCTAssertEqual(missTagged, 0, "the workflow must not touch non-matching mail")

        // The firing wrote a receipt: right workflow, right message, no failures,
        // origin = live arrival.
        try await harness.poll("the workflow receipt") {
            self.harness.state.workflowActivity.entries.contains {
                $0.workflowID == workflow.id && $0.messageID == matchID
            }
        }
        let receipt = try XCTUnwrap(harness.state.workflowActivity.entries.first {
            $0.workflowID == workflow.id && $0.messageID == matchID
        })
        XCTAssertTrue(receipt.failures.isEmpty, "actions must not fail: \(receipt.failures)")
        XCTAssertEqual(receipt.origin, AppState.WorkflowRunOrigin.arrival.rawValue)
        XCTAssertFalse(receipt.actions.isEmpty, "the receipt must record what the actions did")

        // At-most-once: a quiet re-sync must not fire the workflow again.
        await harness.syncAndWait()
        try? await Task.sleep(for: .seconds(2))
        let receipts = harness.state.workflowActivity.entries.filter {
            $0.workflowID == workflow.id && $0.messageID == matchID
        }
        XCTAssertEqual(receipts.count, 1, "one arrival = one firing (durable seen-watermark)")
    }

    /// The `llm` action end to end: the workflow consults the (fake) model with
    /// the schema'd gate call; a TRUE gate lets the following tag action run, a
    /// FALSE gate skips the remaining actions (fail closed).
    @MainActor
    func test_llmGateAction_gatesFollowingActions() async throws {
        // `llmBudget` is the consent artifact — nil means the user never
        // approved model use and every llm action skips (fail closed).
        let workflow = Workflow(
            name: "E2E invoice gate", enabled: true,
            condition: "from:robot@e2e-llmwf.example",
            llmBudget: 50,
            actions: [.llm(prompt: "Decide whether this email is an invoice.\n\n{{body}}",
                           fields: [WorkflowLLMField(name: "isInvoice",
                                                     instruction: "true when the mail is an invoice")],
                           output: "out", gate: "isInvoice", model: "", scope: .message),
                      .tag(add: ["e2e-llm-invoice"], remove: [], freeform: false)])
        harness = try E2EHarness(chatHandler: { req in
            // The workflow's gate call is distinguishable by its schema'd system
            // prompt; answer from the message content, like a real model would.
            if req.system.contains("automation step") {
                let isInvoice = req.user.contains("INVOICE-MARKER")
                return #"{"isInvoice": \#(isInvoice)}"#
            }
            return FakeOllama.verdict(spam: false)   // the assistant's spam scan
        }, configure: { $0.workflows = [workflow] })

        await harness.syncAndWait()
        try await harness.poll("workflow watermark priming") {
            self.harness.state.workflowState.watermark(for: workflow.id) != nil
        }

        let token = IMAPFixture.uniqueID("e2e-llmwf")
        let invoiceID = "\(token)-inv@vireo.test"
        let otherID = "\(token)-other@vireo.test"
        try harness.seed(messageID: invoiceID, subject: "Bill \(token)",
                         body: "Your INVOICE-MARKER total is $12. \(token)",
                         from: "Robot <robot@e2e-llmwf.example>")
        try harness.seed(messageID: otherID, subject: "News \(token)",
                         body: "Nothing to pay here. \(token)",
                         from: "Robot <robot@e2e-llmwf.example>")
        await harness.syncAndWait()

        // Gate TRUE → the tag action ran.
        try await harness.poll("gated tag on the invoice message") {
            await self.harness.count("id:\(invoiceID) and tag:e2e-llm-invoice") == 1
        }
        // Gate FALSE → remaining actions skipped, but the run is receipted.
        try await harness.poll("receipt for the gated-out message") {
            self.harness.state.workflowActivity.entries.contains {
                $0.workflowID == workflow.id && $0.messageID == otherID
            }
        }
        let otherTagged = await harness.count("id:\(otherID) and tag:e2e-llm-invoice")
        XCTAssertEqual(otherTagged, 0, "a false gate must skip the remaining actions")

        // Both messages consulted the model exactly once through the gate call.
        let gateCalls = harness.ollama.requests.filter {
            $0.system.contains("automation step") && $0.user.contains(token)
        }
        XCTAssertEqual(gateCalls.count, 2)
    }
}
