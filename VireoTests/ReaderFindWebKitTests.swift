import XCTest
import WebKit
@testable import Vireo

/// REAL-WebKit integration tests for ⌘F (owner escalation 2026-07-20: three
/// rounds of string-pin tests passed while the live app kept mixing and
/// accumulating paints — so these drive the ACTUAL pipeline and read back the
/// ACTUAL painted state). A real WKWebView loads the REAL wrapped document
/// (MailWebView.wrap: reader CSS + theme vars + ::highlight rules), registers
/// with a real ReaderFindModel, and every assertion reads CSS.highlights /
/// the stored ranges / the live selection back out of the page. THESE tests
/// define done for the find feature's painting behavior.
@MainActor
final class ReaderFindWebKitTests: XCTestCase {

    /// Known text: "Ramona" ×3 (one split across an inline <b> — the
    /// cross-node case), "Hello" ×2.
    private static let fixtureBody = """
    <p>Ramona says Hello to the room.</p>
    <p>Ra<b>mona</b> waves back.</p>
    <p>Hello again, dear Ramona.</p>
    """

    private var parked: [(view: WKWebView, index: Int)] = []
    /// Unshown NSWindows hosting the fixture views: searching prunes any
    /// instance with `view.window == nil` (the on-screen guarantee), so the
    /// harness views must genuinely be IN windows — never ordered front, so
    /// no focus theft.
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        try await super.setUp()
        parked = ReaderFindModel.parkRegistrationsForTesting()
    }

    override func tearDown() async throws {
        _ = ReaderFindModel.parkRegistrationsForTesting()   // drop test views
        for (view, index) in parked { ReaderFindModel.register(view, at: index) }
        parked = []
        windows = []
        try await super.tearDown()
    }

    // MARK: - Harness

    /// A real WKWebView, configured the way MailWebView configures pooled
    /// views (content JS disabled — find runs on the host-initiated channel),
    /// loaded with the REAL wrapped reader document and settled. Hosted in an
    /// unshown NSWindow (`hosted: false` = a deliberately off-screen twin,
    /// for the pruning gate).
    private func makeLoadedView(body: String = ReaderFindWebKitTests.fixtureBody,
                                hosted: Bool = true) async throws -> WKWebView {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        if hosted {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
                                  styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(view)
            windows.append(window)
        }
        let document = MailWebView(html: body,
                                   readerCSS: ReaderView.readerCSS,
                                   themeVars: Theme.cssVariables(for: .light)).wrap(body)
        view.loadHTMLString(document, baseURL: nil)
        // OBSERVED (instrumented run, 2026-07-20): `document.body` turns
        // truthy BEFORE WebKit attaches the parsed children — a scan at that
        // moment walks an empty body and honestly counts zero. Readiness =
        // fully parsed content, not just a body.
        let loaded = await waitUntil("document loaded") {
            await self.evaluateNumber(
                "(document.readyState === 'complete' && document.body && document.body.childElementCount > 0) ? 1 : 0",
                in: view) == 1
        }
        XCTAssertTrue(loaded, "fixture document never finished loading")
        return view
    }

    private struct PaintState {
        var wash: Int
        var active: Int
        var texts: [String]      // the stored ranges' actual text, lowercased
        var selection: String    // the document selection — must stay empty
    }

    /// Read the ACTUAL painted state back out of the page.
    private func paintState(in view: WKWebView) async -> PaintState {
        let script = """
        (function () {
          var reg = (window.CSS && CSS.highlights) ? CSS.highlights : null;
          var wash = reg ? reg.get('\(ReaderFindModel.highlightName)') : null;
          var active = reg ? reg.get('\(ReaderFindModel.activeHighlightName)') : null;
          var texts = [];
          var stored = window.__vireoFind || [];
          for (var i = 0; i < stored.length; i++) {
            try {
              var r = document.createRange();
              r.setStart(stored[i].startContainer, stored[i].startOffset);
              r.setEnd(stored[i].endContainer, stored[i].endOffset);
              texts.push(r.toString().toLowerCase());
            } catch (err) { texts.push('<invalid>'); }
          }
          return JSON.stringify({
            wash: wash ? wash.size : 0,
            active: active ? active.size : 0,
            texts: texts,
            selection: window.getSelection() ? window.getSelection().toString() : ''
          });
        })()
        """
        let raw: String? = await withCheckedContinuation { continuation in
            view.evaluateJavaScript(script) { result, error in
                if let error { print("paintState eval error: \(error)") }
                continuation.resume(returning: result as? String)
            }
        }
        guard let raw, let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("paint-state readback failed")
            return PaintState(wash: -99, active: -99, texts: [], selection: "")
        }
        return PaintState(wash: json["wash"] as? Int ?? -1,
                          active: json["active"] as? Int ?? -1,
                          texts: json["texts"] as? [String] ?? [],
                          selection: json["selection"] as? String ?? "")
    }

    private func evaluateNumber(_ script: String, in view: WKWebView) async -> Int {
        await withCheckedContinuation { continuation in
            view.evaluateJavaScript(script) { result, _ in
                continuation.resume(returning: (result as? NSNumber)?.intValue ?? -1)
            }
        }
    }

    /// Poll (main run loop keeps turning during the sleeps) until the async
    /// condition holds or the timeout passes.
    @discardableResult
    private func waitUntil(_ what: String, timeout: TimeInterval = 5,
                           _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    // MARK: - The behavior that defines done

    func testSearchPaintsExactlyTheQuery() async throws {
        let view = try await makeLoadedView()
        ReaderFindModel.register(view, at: 0)
        let model = ReaderFindModel()
        model.activate()
        model.query = "Ramona"
        let counted = await waitUntil("Ramona counted+selected") { model.currentMatch == 1 }
        XCTAssertTrue(counted, "search never settled: totalMatches=\(String(describing: model.totalMatches)) current=\(model.currentMatch)")
        XCTAssertEqual(model.totalMatches, 3, "fixture has exactly 3 Ramonas (one split across <b>)")
        let state = await paintState(in: view)
        XCTAssertEqual(state.wash, 3, "every match carries the wash paint")
        XCTAssertEqual(state.active, 1, "exactly one active paint")
        XCTAssertEqual(state.texts, ["ramona", "ramona", "ramona"],
                       "the painted ranges must cover exactly the query text")
        XCTAssertEqual(state.selection, "", "find must never touch the document selection")
    }

    func testNewQueryReplacesTheOldPaintsEntirely() async throws {
        let view = try await makeLoadedView()
        ReaderFindModel.register(view, at: 0)
        let model = ReaderFindModel()
        model.activate()
        model.query = "Ramona"
        await waitUntil("first query settled") { model.currentMatch == 1 }
        model.query = "Hello"
        let settled = await waitUntil("second query settled") {
            model.totalMatches == 2 && model.currentMatch == 1
        }
        XCTAssertTrue(settled, "second search never settled: totalMatches=\(String(describing: model.totalMatches)) current=\(model.currentMatch)")
        let state = await paintState(in: view)
        XCTAssertEqual(state.wash, 2, "ONLY the new query may be painted — the owner saw both at once")
        XCTAssertEqual(state.texts, ["hello", "hello"],
                       "no trace of the previous query's ranges may remain")
        XCTAssertEqual(state.active, 1)
        XCTAssertEqual(state.selection, "")
    }

    func testEmptyingTheQueryClearsEveryPaint() async throws {
        let view = try await makeLoadedView()
        ReaderFindModel.register(view, at: 0)
        let model = ReaderFindModel()
        model.activate()
        model.query = "Ramona"
        await waitUntil("query settled") { model.currentMatch == 1 }
        model.query = ""   // the ✕-in-field / select-all-delete path, bar still open
        let cleared = await waitUntil("paints cleared") {
            let s = await self.paintState(in: view)
            return s.wash == 0 && s.active == 0
        }
        let final = await paintState(in: view)
        XCTAssertTrue(cleared, "emptying the query must clear every paint: \(final)")
        XCTAssertNil(model.totalMatches)
        XCTAssertEqual(final.selection, "")
    }

    func testDismissClearsEveryPaint() async throws {
        let view = try await makeLoadedView()
        ReaderFindModel.register(view, at: 0)
        let model = ReaderFindModel()
        model.activate()
        model.query = "Hello"
        await waitUntil("query settled") { model.currentMatch == 1 }
        model.dismiss()   // Esc / Done / display change — the ONE close routine
        let cleared = await waitUntil("paints cleared") {
            let s = await self.paintState(in: view)
            return s.wash == 0 && s.active == 0
        }
        let final = await paintState(in: view)
        XCTAssertTrue(cleared, "dismiss must clear every paint: \(final)")
        XCTAssertFalse(model.isVisible)
        XCTAssertEqual(final.selection, "")
    }

    func testSteppingCrossesBlocksAndMovesTheActivePaint() async throws {
        let top = try await makeLoadedView(body: "<p>Ramona one. Ramona two.</p>")
        let bottom = try await makeLoadedView(body: "<p>Ramona three.</p>")
        ReaderFindModel.register(top, at: 0)
        ReaderFindModel.register(bottom, at: 1)
        let model = ReaderFindModel()
        model.activate()
        model.query = "Ramona"
        let settled = await waitUntil("thread-wide count") {
            model.totalMatches == 3 && model.currentMatch == 1
        }
        XCTAssertTrue(settled, "totalMatches=\(String(describing: model.totalMatches)) current=\(model.currentMatch)")
        model.findNext()
        await waitUntil("step 2") { model.currentMatch == 2 }
        model.findNext()   // past the top block's last match → into the bottom block
        let crossed = await waitUntil("step 3 crosses blocks") { model.currentMatch == 3 }
        XCTAssertTrue(crossed, "current=\(model.currentMatch)")
        let topState = await paintState(in: top)
        let bottomState = await paintState(in: bottom)
        XCTAssertEqual(topState.wash, 2, "the departed block KEEPS its washes")
        XCTAssertEqual(topState.active, 0, "the departed block must drop its active paint")
        XCTAssertEqual(bottomState.wash, 1)
        XCTAssertEqual(bottomState.active, 1, "the active paint lands in the entered block")
        XCTAssertEqual(topState.selection, "")
        XCTAssertEqual(bottomState.selection, "")
        model.findNext()   // wraps to the thread's first match
        await waitUntil("wrap") { model.currentMatch == 1 }
        XCTAssertEqual(model.currentMatch, 1)
    }

    // MARK: - Generation-token gates (owner repro 2026-07-20 16:08: stale
    // async JS repainted old queries; these force the out-of-order execution
    // the live race produces and assert the document drops it)

    func testOutOfOrderStaleScanCannotRepaint() async throws {
        // The live race, forced: the len-2 scan ("ve") EXECUTES AFTER the
        // final len-4 scan ("very") — exactly what happens when a slow
        // block's earlier keystroke lands late. The document must keep the
        // newer query's paints and drop the stale scan.
        let view = try await makeLoadedView(body: "<p>very verdant venue</p>")
        _ = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.scanScript(for: "very", generation: 2)) { r, _ in c.resume(returning: r) }
        }
        let staleReply = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.scanScript(for: "ve", generation: 1)) { r, _ in c.resume(returning: r) }
        }
        XCTAssertTrue(ReaderFindModel.isStaleReply(staleReply),
                      "the late gen-1 scan must reply the stale marker, got \(String(describing: staleReply))")
        let state = await paintState(in: view)
        XCTAssertEqual(state.texts, ["very"], "the stale 've' scan must not repaint its 3 prefix matches")
        XCTAssertEqual(state.wash, 1)
    }

    func testNewQueryInAnotherBlockUnpaintsTheOldActiveBlock() async throws {
        // The owner's screenshot: "Ramona" stayed SOLID in the block it was
        // active in while "Hello" searched elsewhere. After the new query,
        // the old block must hold NOTHING — no wash, no active.
        let blockA = try await makeLoadedView(body: "<p>Ramona waves.</p>")
        let blockB = try await makeLoadedView(body: "<p>Hello there.</p>")
        ReaderFindModel.register(blockA, at: 0)
        ReaderFindModel.register(blockB, at: 1)
        let model = ReaderFindModel()
        model.activate()
        model.query = "Ramona"
        await waitUntil("Ramona active in block A") { model.currentMatch == 1 }
        let aBefore = await paintState(in: blockA)
        XCTAssertEqual(aBefore.active, 1)
        model.query = "Hello"
        let settled = await waitUntil("Hello active in block B") {
            let b = await self.paintState(in: blockB)
            return model.totalMatches == 1 && b.active == 1
        }
        XCTAssertTrue(settled)
        let a = await paintState(in: blockA)
        XCTAssertEqual(a.active, 0, "the previous query's SOLID paint must leave the old block")
        XCTAssertEqual(a.wash, 0, "no stale wash may remain anywhere")
        XCTAssertEqual(a.texts, [], "block A's stored ranges must be gone")
        let b = await paintState(in: blockB)
        XCTAssertEqual(b.wash, 1)
        XCTAssertEqual(b.texts, ["hello"])
    }

    func testLateScanAfterClearCannotRepaint() async throws {
        // Esc/Done/empty bumps the generation and clears; a scan dispatched
        // before the clear but executing after must no-op — the residual
        // class behind "Esc leaves highlights" if any late scan raced it.
        let view = try await makeLoadedView(body: "<p>very verdant venue</p>")
        _ = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.clearScript(generation: 5)) { r, _ in c.resume(returning: r) }
        }
        let staleReply = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.scanScript(for: "very", generation: 3)) { r, _ in c.resume(returning: r) }
        }
        XCTAssertTrue(ReaderFindModel.isStaleReply(staleReply))
        let state = await paintState(in: view)
        XCTAssertEqual(state.wash, 0, "a stale post-clear scan must paint nothing")
        XCTAssertEqual(state.active, 0)
        XCTAssertEqual(state.texts, [], "and must not restore stored ranges")
    }

    // MARK: - PIXEL-truth gates (owner repro 2026-07-20 17:33: the registry
    // was proven clean and every scan swept every on-screen document — yet
    // stale amber boxes persisted on screen. Registry-state readbacks can't
    // see that; only pixels can. These gates snapshot the REAL rendered
    // output and sample it.)

    /// The match's on-page rect (CSS px, viewport coords), read from the
    /// stored range BEFORE any clear nulls it.
    private func matchRect(ofMatch index: Int, in view: WKWebView) async -> CGRect? {
        let script = """
        (function () {
          var rs = window.__vireoFind;
          if (!rs || rs.length <= \(index)) { return "none"; }
          var r = document.createRange();
          r.setStart(rs[\(index)].startContainer, rs[\(index)].startOffset);
          r.setEnd(rs[\(index)].endContainer, rs[\(index)].endOffset);
          var b = r.getBoundingClientRect();
          return JSON.stringify({ x: b.left, y: b.top, w: b.width, h: b.height });
        })()
        """
        let raw: String? = await withCheckedContinuation { c in
            view.evaluateJavaScript(script) { r, _ in c.resume(returning: r as? String) }
        }
        guard let raw, raw != "none", let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
              let x = json["x"], let y = json["y"], let w = json["w"], let h = json["h"]
        else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func snapshot(_ view: WKWebView) async -> NSImage? {
        await withCheckedContinuation { c in
            view.takeSnapshot(with: nil) { image, _ in c.resume(returning: image) }
        }
    }

    /// Count "amber-ish" pixels (warm: red well above blue) on a 2px grid
    /// inside the CSS rect. The wash over white blends to ≈(244,224,197) and
    /// the solid active is ≈(217,145,47) — both clear the r−b > 0.12
    /// threshold; white background and black glyphs are neutral (r≈b).
    private func amberCount(in image: NSImage, cssRect: CGRect, viewSize: CGSize) -> Int {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return -1 }
        let scaleX = CGFloat(rep.pixelsWide) / viewSize.width
        let scaleY = CGFloat(rep.pixelsHigh) / viewSize.height
        var count = 0
        var y = cssRect.minY
        while y < cssRect.maxY {
            var x = cssRect.minX
            while x < cssRect.maxX {
                let px = Int(x * scaleX), py = Int(y * scaleY)
                if px >= 0, px < rep.pixelsWide, py >= 0, py < rep.pixelsHigh,
                   let color = rep.colorAt(x: px, y: py),
                   color.numberOfComponents >= 3 {
                    let r = color.redComponent, b = color.blueComponent
                    if (r - b) > 0.12, r > 0.55 { count += 1 }
                }
                x += 2
            }
            y += 2
        }
        return count
    }

    /// Snapshot → amber count in the rect, retried briefly: compositing is
    /// asynchronous, so give WebKit a few frames to (in)validate before
    /// judging. Returns the LAST sampled count.
    private func settledAmberCount(in view: WKWebView, cssRect: CGRect,
                                   until predicate: (Int) -> Bool) async -> Int {
        var last = -1
        for _ in 0..<20 {
            if let image = await snapshot(view) {
                last = amberCount(in: image, cssRect: cssRect, viewSize: view.bounds.size)
                if predicate(last) { return last }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return last
    }

    /// THE bug (17:33 repro): removing a highlight left its pixels on
    /// screen. After a clear, the previously painted match rect must hold
    /// zero amber — sampled from a real snapshot, not registry state.
    func testClearedHighlightLeavesNoPixelsBehind() async throws {
        let view = try await makeLoadedView(body: "<p>very berry marks the spot</p>")
        _ = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.scanScript(for: "very", generation: 1)) { r, _ in c.resume(returning: r) }
        }
        guard let rect = await matchRect(ofMatch: 0, in: view) else {
            XCTFail("no stored range to measure"); return
        }
        let painted = await settledAmberCount(in: view, cssRect: rect) { $0 > 3 }
        XCTAssertGreaterThan(painted, 3, "the wash must actually reach the screen (rect \(rect))")
        _ = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.clearScript(generation: 2)) { r, _ in c.resume(returning: r) }
        }
        let residue = await settledAmberCount(in: view, cssRect: rect) { $0 <= 1 }
        XCTAssertLessThanOrEqual(residue, 1,
            "ORPHANED PIXELS: \(residue) amber samples remain in the cleared match rect — WebKit did not repaint the un-highlighted region")
    }

    /// The new-query shape of the same bug: after searching "berry", the
    /// old "very" rect must hold no amber while the "berry" rect does.
    func testNewQueryLeavesNoOldPixelsBehind() async throws {
        let view = try await makeLoadedView(body: "<p>very sweet</p><p>berry sweet</p>")
        _ = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.scanScript(for: "very", generation: 1)) { r, _ in c.resume(returning: r) }
        }
        guard let oldRect = await matchRect(ofMatch: 0, in: view) else {
            XCTFail("no stored range to measure"); return
        }
        _ = await settledAmberCount(in: view, cssRect: oldRect) { $0 > 3 }   // painted
        _ = await withCheckedContinuation { (c: CheckedContinuation<Any?, Never>) in
            view.evaluateJavaScript(ReaderFindModel.scanScript(for: "berry", generation: 2)) { r, _ in c.resume(returning: r) }
        }
        guard let newRect = await matchRect(ofMatch: 0, in: view) else {
            XCTFail("no stored range for the new query"); return
        }
        let newPainted = await settledAmberCount(in: view, cssRect: newRect) { $0 > 3 }
        XCTAssertGreaterThan(newPainted, 3, "the new query's wash must paint")
        let residue = await settledAmberCount(in: view, cssRect: oldRect) { $0 <= 1 }
        XCTAssertLessThanOrEqual(residue, 1,
            "ORPHANED PIXELS: \(residue) amber samples remain in the OLD query's rect after the new scan")
    }

    // MARK: - Registry/screen coherence gates (owner repro 2026-07-20 16:24:
    // scans hit a hidden twin instance while the displayed view kept its
    // stale paints — the registry had diverged from the screen)

    func testOffscreenInstanceIsNeverScannedOrCounted() async throws {
        // A window-less instance holding a slot must be pruned from the
        // search: not scanned, not painted, not counted.
        let onScreen = try await makeLoadedView(body: "<p>Ramona waves.</p>")
        let offScreen = try await makeLoadedView(body: "<p>Ramona hides. Ramona hides.</p>", hosted: false)
        ReaderFindModel.register(onScreen, at: 0)
        ReaderFindModel.register(offScreen, at: 1)
        let model = ReaderFindModel()
        model.activate()
        model.query = "Ramona"
        let settled = await waitUntil("search settled") { model.currentMatch == 1 }
        XCTAssertTrue(settled)
        XCTAssertEqual(model.totalMatches, 1,
                       "only the ON-SCREEN block's match may count — the off-screen twin's 2 must not")
        let hidden = await paintState(in: offScreen)
        XCTAssertEqual(hidden.wash, 0, "the off-screen twin must receive no paint at all")
        XCTAssertEqual(hidden.texts, [])
        let visible = await paintState(in: onScreen)
        XCTAssertEqual(visible.wash, 1)
        XCTAssertEqual(visible.active, 1)
    }

    func testLatestRegistrationAtAPositionEvictsTheOldInstance() async throws {
        // One position, one view: when a second instance claims a slot, the
        // first is evicted — clears/scans go ONLY to the latest claimant, so
        // duplicate-instance divergence is structurally impossible.
        let old = try await makeLoadedView(body: "<p>Ramona waves.</p>")
        let new = try await makeLoadedView(body: "<p>Ramona nods.</p>")
        ReaderFindModel.register(old, at: 0)
        ReaderFindModel.register(new, at: 0)   // evicts `old`
        let model = ReaderFindModel()
        model.activate()
        model.query = "Ramona"
        let settled = await waitUntil("search settled") { model.currentMatch == 1 }
        XCTAssertTrue(settled)
        XCTAssertEqual(model.totalMatches, 1, "exactly one view may hold the position")
        let evicted = await paintState(in: old)
        XCTAssertEqual(evicted.wash, 0, "the evicted instance must receive no scans")
        XCTAssertEqual(evicted.texts, [])
        let current = await paintState(in: new)
        XCTAssertEqual(current.wash, 1)
    }
}
