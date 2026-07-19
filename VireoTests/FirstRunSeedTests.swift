import XCTest
@testable import Vireo

/// The "silent by default" fix: a TRUE first run (no config.json yet) seeds
/// the New Mail notification pipeline; everything else — relaunches, users who
/// deleted the rule, existing installs — is left strictly alone. The gate is
/// the config file's existence, so "once, ever" needs no extra bookkeeping.
///
/// Isolation (TESTING.md): every AppState here runs against a temp
/// `supportDirectoryOverride` — a bare AppState would read (and the seed save
/// would WRITE) the maintainer's real config. No banner can fire from these
/// tests: `ReminderStore.ensureAuthorized` answers false under XCTest before
/// ever touching UNUserNotificationCenter, and `workflowRunInFlight` is
/// pre-set so an addWorkflow-triggered engine pass hits the in-flight guard
/// instead of exec-ing notmuch.
@MainActor
final class FirstRunSeedTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("first-run-seed-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func newMailRules(in state: AppState) -> [NotificationPipeline] {
        state.pipelines.filter { $0.query == NotificationPipeline.newMail.query }
    }

    // MARK: - The pure seed rule

    func test_trueFirstRun_seedsExactlyOneNewMailPipeline() {
        let out = FirstRunSeed.seed(workflows: [], configExisted: false)
        XCTAssertTrue(out.changed)
        XCTAssertEqual(out.workflows.count, 1)
        let seeded = out.workflows[0]
        XCTAssertTrue(seeded.isPipelineShaped,
                      "the seed is a pipeline — Settings ▸ Notifications is its home")
        XCTAssertTrue(seeded.enabled)
        XCTAssertEqual(NotificationPipeline(workflow: seeded)?.query,
                       NotificationPipeline.newMail.query)
    }

    func test_existingConfig_neverSeeds() {
        // The deletion case IS this case: once config.json exists, a user who
        // deleted the rule must never see it come back.
        let out = FirstRunSeed.seed(workflows: [], configExisted: true)
        XCTAssertFalse(out.changed)
        XCTAssertTrue(out.workflows.isEmpty)
    }

    func test_existingInstallWithWorkflows_isUntouched() {
        let theirs = Workflow(name: "Mine", condition: "from:a@b.c",
                              actions: [.notify(priority: .standard, body: nil, sound: true)])
        let out = FirstRunSeed.seed(workflows: [theirs], configExisted: true)
        XCTAssertFalse(out.changed)
        XCTAssertEqual(out.workflows, [theirs])
    }

    func test_alreadyCovered_doesNotDuplicate() {
        // Belt and suspenders for a double call in one session.
        let existing = Workflow(pipeline: .newMail)
        let out = FirstRunSeed.seed(workflows: [existing], configExisted: false)
        XCTAssertFalse(out.changed)
        XCTAssertEqual(out.workflows, [existing])
    }

    // MARK: - Through AppState (loadConfig wiring)

    func test_freshInstall_endsUpSeeded_andConfigMaterialized() {
        let state = AppState()
        XCTAssertEqual(newMailRules(in: state).count, 1,
                       "a fresh install must notify on new mail out of the box")
        // The seed is persisted in the materialized config.json — the same
        // file whose existence blocks every future seed.
        XCTAssertTrue(FileManager.default.fileExists(atPath: ConfigFile.url.path))
        XCTAssertEqual(ConfigFile.load().workflows.filter(\.isPipelineShaped).count, 1)
    }

    func test_relaunch_neverDuplicates() {
        _ = AppState()          // first run seeds + writes config.json
        let second = AppState() // "relaunch" against the same support dir
        XCTAssertEqual(newMailRules(in: second).count, 1)
    }

    func test_deletion_isPermanentAcrossRelaunches() {
        let state = AppState()
        state.workflowRunInFlight = true   // keep engine passes at the guard
        state.removePipeline(newMailRules(in: state)[0].id)
        XCTAssertTrue(newMailRules(in: state).isEmpty)

        let relaunched = AppState()
        XCTAssertTrue(newMailRules(in: relaunched).isEmpty,
                      "config.json survived the deletion, so the seed must never return")
    }

    func test_existingInstall_getsNoSurpriseWorkflow() {
        // An existing install = config.json already on disk (here the minimal
        // shape; real ones carry accounts). The seed must not fire.
        try? Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
        let state = AppState()
        XCTAssertTrue(state.workflows.isEmpty)
    }

    // MARK: - The onboarding toggle (live-apply) + Continue

    func test_onboardingToggle_offRemoves_onRestores_bothIdempotent() {
        let state = AppState()                  // fresh → seeded, toggle reads ON
        state.workflowRunInFlight = true        // engine passes stop at the guard
        XCTAssertTrue(state.pipelineCovers(.newMail))

        state.setNewMailNotifications(false)    // the user says no
        XCTAssertTrue(newMailRules(in: state).isEmpty)
        state.setNewMailNotifications(false)    // idempotent off
        XCTAssertTrue(newMailRules(in: state).isEmpty)

        state.setNewMailNotifications(true)     // changed their mind
        XCTAssertEqual(newMailRules(in: state).count, 1)
        state.setNewMailNotifications(true)     // idempotent on — never a duplicate
        XCTAssertEqual(newMailRules(in: state).count, 1)
    }

    func test_presetAdd_isSharedAndIdempotent() {
        // The Settings starters and onboarding go through the same pair:
        // covered ⇒ the starter hides / the add no-ops.
        let state = AppState()
        state.workflowRunInFlight = true
        XCTAssertTrue(state.pipelineCovers(.newMail))
        state.addPipelinePreset(.newMail)
        XCTAssertEqual(newMailRules(in: state).count, 1)
        XCTAssertFalse(state.pipelineCovers(.humansOnly))
        state.addPipelinePreset(.humansOnly)
        XCTAssertTrue(state.pipelineCovers(.humansOnly))
    }

    func test_toggleOffThenContinue_requestsNothing_andStaysOff() {
        // Continue with the toggle off must be a strict no-op — no rule, and
        // confirmNewMailNotificationChoice's permission ask is gated on the
        // rule existing (under XCTest ensureAuthorized is inert regardless,
        // so no real banner permission dialog can ever fire from here).
        let state = AppState()
        state.workflowRunInFlight = true
        state.setNewMailNotifications(false)
        state.confirmNewMailNotificationChoice()
        XCTAssertTrue(newMailRules(in: state).isEmpty)
    }
}
