import XCTest
@testable import Vireo

/// The GlitchTip-proof crash detail (0.0.47): full thread list + image table are
/// mirrored into `extra` as compact JSON because GlitchTip's storage drops the
/// real `threads`/`debug_meta` interfaces. These cover the compaction.
final class TelemetryCrashDetailTests: XCTestCase {

    private func fakeThread(id: Int, frames: Int, crashed: Bool = false) -> [String: Any] {
        [
            "id": id,
            "name": "thread-\(id)",
            "crashed": crashed,
            "registers": ["x0": "0x1"],   // never forwarded
            "stacktrace": [
                "frames": (0..<frames).map { i -> [String: Any] in
                    ["instruction_addr": "0x\(i)", "image_addr": "0x1000",
                     "function": "fn\(i)", "in_app": true, "vars": ["secret": "no"]]
                },
            ],
        ]
    }

    func testThreadCompactionKeepsEssentialsDropsRest() throws {
        let json = try XCTUnwrap(Telemetry.compactJSON(threadDicts: [fakeThread(id: 0, frames: 3, crashed: true)]))
        XCTAssertTrue(json.contains("\"crashed\":true"))
        XCTAssertTrue(json.contains("\"instruction_addr\":\"0x2\""))
        XCTAssertTrue(json.contains("\"function\":\"fn0\""))
        XCTAssertFalse(json.contains("registers"), "register dump is not forwarded")
        XCTAssertFalse(json.contains("secret"), "frame vars are not forwarded")
        XCTAssertFalse(json.contains("in_app"), "non-essential frame keys dropped")
    }

    func testFrameCapKeepsTheCrashSiteEnd() throws {
        // Deep stacks are trimmed from the OUTER end — the crash site (end of the
        // frame list) is the diagnostic payload and must survive.
        let deep = fakeThread(id: 1, frames: Telemetry.maxFramesPerThread + 25)
        let json = try XCTUnwrap(Telemetry.compactJSON(threadDicts: [deep]))
        let lastIndex = Telemetry.maxFramesPerThread + 24
        XCTAssertTrue(json.contains("\"function\":\"fn\(lastIndex)\""), "newest frame survives")
        XCTAssertFalse(json.contains("\"function\":\"fn0\","), "oldest frames trimmed")
        XCTAssertEqual(json.components(separatedBy: "instruction_addr").count - 1,
                       Telemetry.maxFramesPerThread)
    }

    func testThreadCountCap() throws {
        let many = (0..<(Telemetry.maxThreads + 10)).map { fakeThread(id: $0, frames: 1) }
        let json = try XCTUnwrap(Telemetry.compactJSON(threadDicts: many))
        XCTAssertTrue(json.contains("\"name\":\"thread-\(Telemetry.maxThreads - 1)\""))
        XCTAssertFalse(json.contains("\"name\":\"thread-\(Telemetry.maxThreads)\""))
    }

    func testImageCompaction() throws {
        let img: [String: Any] = ["debug_id": "ABC-123", "image_addr": "0x102f54000",
                                  "image_size": 1_048_576, "code_file": "/x/libxapian.45.dylib",
                                  "type": "macho", "irrelevant": "dropped"]
        let json = try XCTUnwrap(Telemetry.compactJSON(imageDicts: [img]))
        XCTAssertTrue(json.contains("\"debug_id\":\"ABC-123\""))
        XCTAssertTrue(json.contains("\"image_addr\":\"0x102f54000\""))
        XCTAssertFalse(json.contains("irrelevant"))
    }

    func testEmptyInputsProduceNoPayload() {
        XCTAssertEqual(Telemetry.compactJSON(threadDicts: []), "[]")
        XCTAssertEqual(Telemetry.compactJSON(imageDicts: []), "[]")
    }
}
