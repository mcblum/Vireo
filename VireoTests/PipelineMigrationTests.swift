import XCTest
@testable import Vireo

/// §8: NotificationPipelines become notify-only workflows, one-time and
/// tolerantly. Covers the migration function, idempotency, active-stays-active,
/// and the lens bridge in both directions.
final class PipelineMigrationTests: XCTestCase {

    // MARK: - migrate()

    func test_noPipelines_isANoOp() {
        let workflows = [Workflow(name: "w", condition: "is:unread", actions: [.archive])]
        let out = PipelineWorkflowMigration.migrate(pipelines: [], into: workflows)
        XCTAssertFalse(out.changed)
        XCTAssertEqual(out.workflows, workflows)
    }

    func test_pipelineBecomesNotifyOnlyWorkflow_preservingIdentityAndStyle() {
        let p = NotificationPipeline(name: "People", query: "is:human is:unread",
                                     enabled: true, priority: .timeSensitive, sound: true)
        let out = PipelineWorkflowMigration.migrate(pipelines: [p], into: [])
        XCTAssertTrue(out.changed)
        XCTAssertEqual(out.workflows.count, 1)
        let wf = out.workflows[0]
        XCTAssertEqual(wf.id, p.id, "id preserved → stable watermark + lens round-trip")
        XCTAssertEqual(wf.name, "People")
        XCTAssertEqual(wf.condition, "is:human is:unread")
        XCTAssertEqual(wf.presentation, .pipeline)
        XCTAssertEqual(wf.trigger, .messageReceived)
        XCTAssertTrue(wf.isPipelineShaped)
        XCTAssertEqual(wf.actions, [.notify(priority: .timeSensitive, body: "{{subject}}", sound: true)])
    }

    func test_activePipeline_staysActive_andDisabledStaysDisabled() {
        let on = NotificationPipeline(name: "on", query: "a", enabled: true)
        let off = NotificationPipeline(name: "off", query: "b", enabled: false)
        let out = PipelineWorkflowMigration.migrate(pipelines: [on, off], into: [])
        XCTAssertEqual(out.workflows.first { $0.name == "on" }?.enabled, true,
                       "a migrated active pipeline must stay ACTIVE (the §8 contract)")
        XCTAssertEqual(out.workflows.first { $0.name == "off" }?.enabled, false)
    }

    func test_soundOffPipeline_carriesSoundThrough() {
        let p = NotificationPipeline(name: "News", query: "is:newsletter",
                                     priority: .standard, sound: false)
        let wf = PipelineWorkflowMigration.migrate(pipelines: [p], into: []).workflows[0]
        XCTAssertEqual(wf.actions, [.notify(priority: .standard, body: "{{subject}}", sound: false)])
    }

    func test_migration_isIdempotent_byID() {
        let p = NotificationPipeline(name: "People", query: "is:human")
        // First run folds it in.
        let once = PipelineWorkflowMigration.migrate(pipelines: [p], into: []).workflows
        XCTAssertEqual(once.count, 1)
        // Re-running against the SAME already-migrated workflow (a re-entry in
        // one session) must not duplicate.
        let twice = PipelineWorkflowMigration.migrate(pipelines: [p], into: once).workflows
        XCTAssertEqual(twice.count, 1, "an id already present is not re-added")
        XCTAssertEqual(twice, once)
    }

    func test_migration_appendsAfterExistingWorkflows() {
        let existing = Workflow(name: "real", condition: "is:unread", actions: [.archive])
        let p = NotificationPipeline(name: "People", query: "is:human")
        let out = PipelineWorkflowMigration.migrate(pipelines: [p], into: [existing]).workflows
        XCTAssertEqual(out.map(\.name), ["real", "People"])
    }

    // MARK: - Lens bridge

    func test_lensRoundTrips_pipelineToWorkflowAndBack() throws {
        let p = NotificationPipeline(name: "Strangers", query: "is:stranger is:unread",
                                     enabled: false, priority: .quiet, sound: false)
        let back = try XCTUnwrap(NotificationPipeline(workflow: Workflow(pipeline: p)))
        XCTAssertEqual(back, p, "the lens is lossless for the fields it owns")
    }

    func test_projection_isNilForNonPipelineWorkflows() {
        // A real automation (has a move) never leaks into the pipelines lens.
        let automation = Workflow(name: "School", condition: "from:*@school.org",
                                  actions: [.move(folder: "School"), .notify(priority: .standard, body: nil, sound: true)])
        XCTAssertNil(NotificationPipeline(workflow: automation))
        // A notify-only workflow the user built in the Workflows tab (presentation
        // .workflow) also stays out of the lens — the marker, not inference.
        let notifyOnly = Workflow(name: "Ping", condition: "is:unread",
                                  actions: [.notify(priority: .standard, body: nil, sound: true)])
        XCTAssertEqual(notifyOnly.presentation, .workflow)
        XCTAssertNil(NotificationPipeline(workflow: notifyOnly))
    }

    func test_pipelineWorkflowThatGrewActions_fallsBackToEditor() {
        // A hand-edited .pipeline workflow that gained a real action is no longer
        // pipeline-shaped, so it becomes visible in Settings ▸ Workflows rather
        // than vanishing (and the lens can't misrender it).
        var wf = Workflow(pipeline: NotificationPipeline(name: "x", query: "q"))
        wf.actions.append(.markRead)
        XCTAssertFalse(wf.isPipelineShaped)
        XCTAssertNil(NotificationPipeline(workflow: wf))
    }

    func test_applyingLensEdit_updatesFieldsPreservingIdentity() {
        let wf = Workflow(pipeline: NotificationPipeline(name: "People", query: "is:human"))
        let edited = wf.applying(pipeline: NotificationPipeline(
            id: wf.id, name: "VIPs", query: "from:boss@work.com",
            enabled: false, priority: .quiet, sound: false))
        XCTAssertEqual(edited.id, wf.id)
        XCTAssertEqual(edited.presentation, .pipeline)
        XCTAssertEqual(edited.name, "VIPs")
        XCTAssertEqual(edited.condition, "from:boss@work.com")
        XCTAssertEqual(edited.actions, [.notify(priority: .quiet, body: "{{subject}}", sound: false)])
    }

    // MARK: - Config-level tolerance

    func test_configWithPipelinesAndBadWorkflow_bothSurvive_thenMigrate() throws {
        // A config carrying legacy pipelines AND a future/unknown workflow action:
        // decode is tolerant (the bad one parks), and migration folds the
        // pipelines in without touching the parked workflow.
        let json = """
        {"servers": [], "accounts": [],
         "pipelines": [{"name": "People", "query": "is:human"}],
         "workflows": [{"name": "future", "condition": "is:unread", "actions": [{"type": "teleport"}]}]}
        """
        let cfg = try ConfigFile.parse(json)
        XCTAssertEqual(cfg.pipelines.count, 1)
        let out = PipelineWorkflowMigration.migrate(pipelines: cfg.pipelines, into: cfg.workflows)
        XCTAssertTrue(out.changed)
        XCTAssertEqual(out.workflows.count, 2)
        XCTAssertTrue(out.workflows.contains { $0.isPipelineShaped && $0.name == "People" })
        XCTAssertTrue(out.workflows.contains { $0.needsNewerVireo && $0.name == "future" })
    }

    // MARK: - Presentation + sound round-trip on the model

    func test_presentationAndSound_roundTripThroughJSON() throws {
        let wf = Workflow(name: "People", enabled: true, presentation: .pipeline,
                          condition: "is:human",
                          actions: [.notify(priority: .quiet, body: "{{subject}}", sound: false)])
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back, wf)
        // Defaults omitted from JSON decode back to the pre-§8 values.
        let legacy = try JSONDecoder().decode(Workflow.self, from: Data(
            #"{"name": "n", "condition": "q", "actions": [{"type": "notify"}]}"#.utf8))
        XCTAssertEqual(legacy.presentation, .workflow)
        XCTAssertEqual(legacy.actions, [.notify(priority: .standard, body: nil, sound: true)])
    }
}
