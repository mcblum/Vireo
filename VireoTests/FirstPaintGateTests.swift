import XCTest
@testable import Vireo

/// #24: launch work the first paint doesn't need (sync, IDLE, the MCP bind,
/// the contacts warm start, the label index) waits on `FirstPaintGate` until
/// the first list page is on screen. These pin the gate's contract and the
/// AppState call sites that use it — no timing: the gate is opened by hand.
@MainActor
final class FirstPaintGateTests: XCTestCase {

    func test_closedGate_holdsWork_thenRunsItInRegistrationOrder() {
        let gate = FirstPaintGate(isOpen: false)
        var ran: [String] = []
        gate.whenOpen { ran.append("mcp") }
        gate.whenOpen { ran.append("contacts") }
        gate.whenOpen { ran.append("sync") }

        XCTAssertEqual(ran, [])
        XCTAssertEqual(gate.pendingCount, 3)

        gate.open()
        XCTAssertEqual(ran, ["mcp", "contacts", "sync"])
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertTrue(gate.isOpen)
    }

    func test_openGate_runsWorkAtOnce() {
        let gate = FirstPaintGate(isOpen: true)
        var ran = false
        gate.whenOpen { ran = true }
        XCTAssertTrue(ran)
        XCTAssertEqual(gate.pendingCount, 0)
    }

    func test_open_isIdempotent_andReportsTheHeldCountOnce() {
        let gate = FirstPaintGate(isOpen: false)
        var reports: [Int] = []
        var runs = 0
        gate.onOpen = { reports.append($0) }
        gate.whenOpen { runs += 1 }
        gate.whenOpen { runs += 1 }

        gate.open()
        gate.open()

        XCTAssertEqual(runs, 2)
        XCTAssertEqual(reports, [2])
    }

    func test_workRegisteredByHeldWork_runsInTheSameOpen() {
        let gate = FirstPaintGate(isOpen: false)
        var ran: [String] = []
        gate.whenOpen {
            ran.append("outer")
            gate.whenOpen { ran.append("inner") }   // the gate is open by now: runs at once
        }
        gate.open()
        XCTAssertEqual(ran, ["outer", "inner"])
    }

    /// The test host has no first paint to protect: its gate starts open, so
    /// every existing `AppState()` test behaves exactly as before #24.
    func test_testHostGate_startsOpen() {
        XCTAssertFalse(LaunchPlan.current.defersLaunchWork)
        XCTAssertTrue(FirstPaintGate.forCurrentLaunch().isOpen)
    }

    // MARK: - AppState's launch path

    private func writeConfig(accounts: Int) {
        let list = (0..<accounts).map { i in
            Account(displayName: "Account \(i)", address: "me\(i)@example.com",
                    username: "me\(i)@example.com", server: "S",
                    maildir: "acct\(i)", keychainService: "k")
        }
        var cfg = MailConfig(servers: [MailServer(name: "S", imapHost: "imap.example.com", imapPort: 993,
                                                  smtpHost: "smtp.example.com", smtpPort: 465)],
                             accounts: list)
        cfg.mcp = MCPConfig(enabled: false, port: 58_766)
        ConfigFile.save(cfg)
    }

    /// An owner-shaped AppState (gate closed) holds the contacts warm start
    /// and the label index for the first paint instead of starting them in
    /// init — and still loads its config, in one read, before returning.
    func test_appState_withClosedGate_holdsContactsAndLabelIndex() {
        writeConfig(accounts: 3)
        let gate = FirstPaintGate(isOpen: false)

        let state = AppState(firstPaintGate: gate)

        XCTAssertEqual(state.accounts.count, 3, "config is first-paint work: loaded in init")
        XCTAssertEqual(gate.pendingCount, 2, "contacts warm start + label index wait for the first paint")
        gate.open()
        XCTAssertEqual(gate.pendingCount, 0)
    }

    /// With no accounts there is no label index to build — only the contacts
    /// warm start waits.
    func test_appState_withClosedGate_noAccounts_holdsOnlyContacts() {
        writeConfig(accounts: 0)
        let gate = FirstPaintGate(isOpen: false)

        _ = AppState(firstPaintGate: gate)

        XCTAssertEqual(gate.pendingCount, 1)
        gate.open()   // run it inside this test's scratch profile, not after teardown
    }

    /// The three settings that used to read config.json in their own property
    /// initializers now come from the launch's single read — same values.
    func test_appState_seedsPublishedSettingsFromTheLaunchConfig() {
        var cfg = MailConfig(servers: [], accounts: [])
        cfg.mcp = MCPConfig(enabled: true, port: 58_767)
        cfg.diagnostics = DiagnosticsConfig(enabled: false, invasive: true)
        ConfigFile.save(cfg)

        let state = AppState()
        defer { state.mcpServer.stop() }

        XCTAssertEqual(state.mcpConfig.port, 58_767)
        XCTAssertTrue(state.mcpConfig.enabled)
        XCTAssertEqual(state.diagnostics.invasive, true)
        XCTAssertEqual(state.llm, .default)
    }
}
