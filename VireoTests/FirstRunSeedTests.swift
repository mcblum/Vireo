import XCTest
@testable import Vireo

/// New-mail notifications are OFF by default: `FirstRunSeed` is a deliberate
/// no-op (see its doc — a first-time account add otherwise bannered years of
/// backfilled mail, field report 2026-08-06). A true first run creates NO
/// notification rule; the user opts in through onboarding or the Settings ▸
/// Notifications starter. config.json is still materialized on the first run as
/// the once-ever gate, so these tests also confirm the seam stays wired.
///
/// Isolation (TESTING.md): every AppState here runs against a temp
/// `supportDirectoryOverride` — a bare AppState would read (and a save would
/// WRITE) the maintainer's real config. No banner can fire from these tests:
/// `ReminderStore.ensureAuthorized` answers false under XCTest before ever
/// touching UNUserNotificationCenter, and `workflowRunInFlight` is pre-set so an
/// addWorkflow-triggered engine pass hits the in-flight guard instead of
/// exec-ing notmuch.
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

    // MARK: - The pure seed rule (now inert)

    func test_trueFirstRun_seedsNothing() {
        // The regression guard for the field report: a fresh install must NOT
        // create a new-mail notification rule, so no first sync can storm.
        let out = FirstRunSeed.seed(workflows: [], configExisted: false)
        XCTAssertFalse(out.changed)
        XCTAssertTrue(out.workflows.isEmpty)
    }

    func test_seed_isANoOp_regardlessOfInputs() {
        // Inert for every combination — a true first run, an existing install,
        // and one that already had the rule are all returned untouched.
        let theirs = Workflow(name: "Mine", condition: "from:a@b.c",
                              actions: [.notify(priority: .standard, body: nil, sound: true)])
        for existed in [true, false] {
            let out = FirstRunSeed.seed(workflows: [theirs], configExisted: existed)
            XCTAssertFalse(out.changed)
            XCTAssertEqual(out.workflows, [theirs])
        }
    }

    func test_existingConfig_neverSeeds() {
        let out = FirstRunSeed.seed(workflows: [], configExisted: true)
        XCTAssertFalse(out.changed)
        XCTAssertTrue(out.workflows.isEmpty)
    }

    // MARK: - Through AppState (loadConfig wiring)

    func test_freshInstall_hasNoNewMailRule_butConfigIsMaterialized() {
        let state = AppState()
        XCTAssertTrue(newMailRules(in: state).isEmpty,
                      "a fresh install must NOT notify on new mail — the user opts in")
        // The once-ever first-run gate still fires: config.json is written so a
        // later launch is an "existing install". (Config saves land on the
        // store writer's queue since #21 — let it drain before looking.)
        StoreWriter.shared.drainSynchronously()
        XCTAssertTrue(FileManager.default.fileExists(atPath: ConfigFile.url.path))
        XCTAssertEqual(ConfigFile.load().workflows.filter(\.isPipelineShaped).count, 0)
    }

    func test_relaunch_staysEmpty() {
        _ = AppState()          // first run writes config.json, seeds nothing
        let second = AppState() // "relaunch" against the same support dir
        XCTAssertTrue(newMailRules(in: second).isEmpty)
    }

    func test_existingInstall_getsNoSurpriseWorkflow() {
        // An existing install = config.json already on disk (here the minimal
        // shape; real ones carry accounts). Nothing is ever seeded.
        try? Data(#"{"servers": [], "accounts": []}"#.utf8)
            .write(to: tempRoot.appendingPathComponent("config.json"))
        let state = AppState()
        XCTAssertTrue(state.workflows.isEmpty)
    }

    // MARK: - The onboarding toggle (live-apply) + Continue

    func test_onboardingToggle_defaultsOff_onAdds_offRemoves_bothIdempotent() {
        let state = AppState()                  // fresh → NOT seeded, toggle reads OFF
        state.workflowRunInFlight = true        // engine passes stop at the guard
        XCTAssertFalse(state.pipelineCovers(.newMail),
                       "new-mail notifications are off until the user opts in")

        state.setNewMailNotifications(true)     // the user opts in
        XCTAssertEqual(newMailRules(in: state).count, 1)
        state.setNewMailNotifications(true)     // idempotent on — never a duplicate
        XCTAssertEqual(newMailRules(in: state).count, 1)

        state.setNewMailNotifications(false)    // and back off
        XCTAssertTrue(newMailRules(in: state).isEmpty)
        state.setNewMailNotifications(false)    // idempotent off
        XCTAssertTrue(newMailRules(in: state).isEmpty)
    }

    func test_presetAdd_isSharedAndIdempotent() {
        // The Settings starters and onboarding go through the same pair: not
        // covered ⇒ the starter shows / the add creates exactly one.
        let state = AppState()
        state.workflowRunInFlight = true
        XCTAssertFalse(state.pipelineCovers(.newMail))
        state.addPipelinePreset(.newMail)
        XCTAssertEqual(newMailRules(in: state).count, 1)
        state.addPipelinePreset(.newMail)       // idempotent — no duplicate
        XCTAssertEqual(newMailRules(in: state).count, 1)
    }

    func test_toggleLeftOffThenContinue_requestsNothing_andStaysOff() {
        // The default path: reach the Notifications step, leave it off, Continue.
        // A strict no-op — no rule, and confirmNewMailNotificationChoice's
        // permission ask is gated on the rule existing (under XCTest
        // ensureAuthorized is inert regardless).
        let state = AppState()
        state.workflowRunInFlight = true
        XCTAssertTrue(newMailRules(in: state).isEmpty)
        state.confirmNewMailNotificationChoice()
        XCTAssertTrue(newMailRules(in: state).isEmpty)
    }
}
