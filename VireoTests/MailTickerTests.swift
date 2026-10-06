import Combine
import XCTest
@testable import Vireo

/// #13: the per-sync list signals (`inboxVersion`, `mailArrived`) live on
/// `MailTicker`, not on AppState, so a sync's bump re-renders the three views
/// that read them instead of every view holding AppState wholesale.
@MainActor
final class MailTickerTests: XCTestCase {

    func test_bumps_publishOnTheTicker_notOnAppState() {
        let state = AppState()
        var rootChanges = 0
        var tickerChanges = 0
        let root = state.objectWillChange.sink { rootChanges += 1 }
        let ticker = state.mailTicker.objectWillChange.sink { tickerChanges += 1 }
        defer { root.cancel(); ticker.cancel() }

        state.mailArrived += 1
        state.inboxVersion += 1

        XCTAssertEqual(rootChanges, 0, "a per-sync bump must not invalidate every AppState observer")
        XCTAssertEqual(tickerChanges, 2)
        XCTAssertEqual(state.mailTicker.inboxVersion, 1, "AppState forwards to the ticker")
        XCTAssertEqual(state.mailTicker.mailArrived, 1)
        XCTAssertTrue(state.reloadKey.hasSuffix("#1"), "the list's reload key still sees the bump")
    }

    /// A view reacting to the signals through AppState would now silently
    /// never fire (AppState no longer publishes them). Readers must observe
    /// the ticker — `@EnvironmentObject var mailTicker: MailTicker`.
    func test_noViewReactsToTheSignalsThroughAppState() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let pattern = try NSRegularExpression(
            pattern: #"(onChange\(of:|task\(id:|onReceive\()\s*state\.(\$)?(inboxVersion|mailArrived)\b"#)
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: root.appendingPathComponent("Vireo"),
                                                   includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty, "found no sources under \(root.path)/Vireo")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            if pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                offenders.append(file.lastPathComponent)
            }
        }
        XCTAssertEqual(offenders, [], "observe `mailTicker.inboxVersion`/`.mailArrived` instead")
    }
}
