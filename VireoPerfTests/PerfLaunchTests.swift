import XCTest
@testable import Vireo

/// Launch (#24): what runs on main before the first list page, at the
/// maintainer's scale — 24 accounts, 40 nests, 30 workflows with full seen
/// rings, 5k sender rulings, 10k Flock rulings, a 30k-contact warm-start
/// cache — all synthetic, in the per-test scratch profile.
///
/// AppState holds a concrete `NotmuchClient` (no index seam until #22), so
/// these build the REAL AppState over an empty scratch maildir: its notmuch
/// calls fail fast off main, and what is measured is AppState's own launch
/// work. The first-paint gate is injected CLOSED, the shape the owner app
/// launches in — the work it holds is measured separately, as the gate opens.
@MainActor
final class PerfLaunchTests: XCTestCase {

    /// `AppState(...)` with launch work held, main thread. Measured under load on 2026-10-06
    /// (Debug, load avg 7–10: other agents building): longest block 36–43 ms, wall 37–45 ms —
    /// most of it the synchronous store reads `test_launchStoreLoads_atScale` breaks down.
    /// Budget ≈ 3×. Re-baseline on a quiet machine.
    static let initBudget = PerfBudget(mainThreadMs: 120, wallMs: 140)

    /// Opening the gate: the contacts warm start decodes the 30k cache off main and publishes
    /// it, the label index kicks off. Measured under load on 2026-10-06 (Debug, load avg 7–10):
    /// longest block 6–8 ms, wall 256–270 ms. Main at the 50 ms floor, wall ≈ 3×.
    static let releaseBudget = PerfBudget(mainThreadMs: 50, wallMs: 800)

    /// The launch store reads still done synchronously on main, summed (config.json, workflow
    /// state, sender rules, Flock rulings). Measured under load on 2026-10-06 (Debug, load avg
    /// 7–10): 33–35 ms (medians: config 0, workflow state 11–12, sender rules 8–9, Flocks
    /// 12–13). Budget ≈ 3×. Re-baseline on a quiet machine.
    static let storeLoadsBudgetMs = 100

    static let nests = 40
    static let workflows = 30
    static let senderRules = 5_000
    static let flockRulings = 10_000

    // MARK: - Synthetic profile

    private func seedProfile() async {
        let workflowList = (0..<Self.workflows).map { i in
            Workflow(name: "Workflow \(i)", condition: "from:shop\(i).example",
                     actions: [.notify(priority: .standard, body: nil, sound: true)])
        }
        var cfg = MailConfig(
            servers: [MailServer(name: "S", imapHost: "imap.example.com", imapPort: 993,
                                 smtpHost: "smtp.example.com", smtpPort: 465)],
            accounts: PerfFixtures.accounts,
            groups: [MailGroup(name: "Work", accounts: PerfFixtures.accounts.prefix(6).map(\.id))],
            savedSearches: (0..<Self.nests).map { SavedSearch(name: "Nest \($0)", query: "from:list\($0).example") },
            workflows: workflowList)
        cfg.mcp = MCPConfig(enabled: false, port: 58_768)
        ConfigFile.save(cfg)

        let state = WorkflowStateStore()
        for (i, workflow) in workflowList.enumerated() {
            state.prime(workflow.id, revision: 1_000 + i, dbUUID: "perf-db")
            state.markSeen((0..<WorkflowStateStore.seenRingLimit).map { "seen-\(i)-\($0)@perf.example" },
                           workflow: workflow.id)
        }

        let ruled = Date(timeIntervalSince1970: 1_780_000_000)
        let rules = Dictionary(uniqueKeysWithValues: (0..<Self.senderRules).map {
            (PerfFixtures.person($0).address.lowercased(), SenderRule(isSpam: $0 % 7 == 0, reason: nil, date: ruled))
        })
        StoreWriter.shared.write(SenderRulesFile(rules: rules, blocked: []), to: SenderRuleStore.defaultURL)
        let kinds = MailKind.allCases.filter(\.nestable)
        let flocks = Dictionary(uniqueKeysWithValues: (0..<Self.flockRulings).map {
            ("sender\($0)@perf.example", kinds[$0 % kinds.count].rawValue)
        })
        StoreWriter.shared.write(flocks, to: SenderKindStore.defaultURL)

        let cache = (0..<PerfScale.contacts).map { i in
            Contact(address: PerfFixtures.person(i).address, name: PerfFixtures.person(i).name,
                    seenCount: i % 3 == 0 ? 100 : 1 + i % 40, lastSeen: ruled)
        }
        let writer = ContactCacheWriter()
        writer.save(cache, to: BundledTools.supportDirectory.appendingPathComponent("contacts-cache.json"))
        await writer.flush()
        StoreWriter.shared.drainSynchronously()
    }

    /// Mirrors SenderRuleStore's on-disk shape (`rules` + `blocked`).
    private struct SenderRulesFile: Codable, Sendable {
        var rules: [String: SenderRule]
        var blocked: [String]
    }

    // MARK: - Tests

    /// `AppState` construction as the owner app does it before the first frame.
    func test_appStateInit_24Accounts_launchWorkHeld() async {
        await seedProfile()
        let gate = FirstPaintGate(isOpen: false)
        var state: AppState?

        let report = await MainThreadBudget.measure { state = AppState(firstPaintGate: gate) }

        XCTAssertEqual(state?.accounts.count, PerfScale.accounts)
        XCTAssertEqual(state?.savedSearches.count, Self.nests)
        XCTAssertEqual(gate.pendingCount, 2, "contacts warm start + label index held for the first paint")
        assertWithinBudget(report, "AppState init (24 accounts, launch work held)", Self.initBudget)
        gate.open()   // run the held work inside this test's scratch profile
        await settle(state)
    }

    /// The held work, released as the first page lands: until the 30k-contact
    /// warm start has published.
    func test_firstPaintRelease_contactsWarmStart_30k() async {
        await seedProfile()
        let gate = FirstPaintGate(isOpen: false)
        let state = AppState(firstPaintGate: gate)

        let report = await MainThreadBudget.measure {
            gate.open()
            await waitForContacts(state)
        }

        XCTAssertGreaterThanOrEqual(state.contactStore.contacts.count, PerfScale.contacts)
        assertWithinBudget(report, "first-paint release (contacts warm start 30k)", Self.releaseBudget)
        await settle(state)
    }

    /// The store reads AppState still does synchronously on main at launch.
    func test_launchStoreLoads_atScale() async {
        await seedProfile()

        let config = medianMs { _ = ConfigFile.load() }
        let workflowState = medianMs { _ = WorkflowStateStore() }
        let senderRules = medianMs { _ = SenderRuleStore() }
        let flocks = medianMs { _ = SenderKindStore() }
        let total = config + workflowState + senderRules + flocks

        XCTAssertEqual(ConfigFile.load().accounts.count, PerfScale.accounts)
        XCTAssertEqual(SenderRuleStore().rules.count, Self.senderRules, "seed format drifted from SenderRuleStore")
        XCTAssertEqual(SenderKindStore().rules.count, Self.flockRulings, "seed format drifted from SenderKindStore")
        print("[perf] launch store loads (medians, main): config \(config) ms, workflow state \(workflowState) ms, "
              + "sender rules \(senderRules) ms, Flocks \(flocks) ms — total \(total) ms, budget \(Self.storeLoadsBudgetMs) ms")
        XCTAssertLessThanOrEqual(total, Self.storeLoadsBudgetMs)
    }

    // MARK: - Helpers

    /// Let the released launch work run to its end inside this test, so its
    /// tail (the contacts scan chain) can't land in the next test's clock.
    private func settle(_ state: AppState?) async {
        await waitForContacts(state)
        await state?.contactStore.scanAfterSync()   // queued behind the launch pass: returns once the chain is idle
    }

    /// Bounded wait for the warm start's publish — a condition, not a guess.
    private func waitForContacts(_ state: AppState?, timeout: Duration = .seconds(20)) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while (state?.contactStore.contacts.count ?? 0) < PerfScale.contacts, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
