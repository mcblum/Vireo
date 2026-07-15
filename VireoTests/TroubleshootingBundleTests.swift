import XCTest
@testable import Vireo

/// The troubleshooting bundle's privacy boundary: model-call records ship
/// metadata only — the `request`/`response` fields carry full message text and
/// prompt content and MUST be stripped (TROUBLESHOOTING.md is the contract).
final class TroubleshootingBundleTests: XCTestCase {

    private let line = """
    {"date":"2026-07-15T18:28:18Z","model":"qwen2.5:7b-instruct","service":"ollama.example.com",\
    "verdict":"ham","latencyMs":1200,"from":"a@b.com","subject":"Hello",\
    "request":"FULL MESSAGE BODY HERE","response":"{\\"spam\\":false}"}
    """

    func test_stripsRequestAndResponse() throws {
        let out = try XCTUnwrap(TroubleshootingBundle.strippedCallLine(line))
        XCTAssertFalse(out.contains("FULL MESSAGE BODY"))
        XCTAssertFalse(out.contains("request"))
        XCTAssertFalse(out.contains("response"))
    }

    func test_keepsDiagnosticMetadata() throws {
        let out = try XCTUnwrap(TroubleshootingBundle.strippedCallLine(line))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        XCTAssertEqual(obj["verdict"] as? String, "ham")
        XCTAssertEqual(obj["model"] as? String, "qwen2.5:7b-instruct")
        XCTAssertEqual(obj["subject"] as? String, "Hello")
        XCTAssertEqual(obj["latencyMs"] as? Int, 1200)
    }

    func test_unparseableLineIsDroppedNotLeaked() {
        XCTAssertNil(TroubleshootingBundle.strippedCallLine("not json {{{ maybe secrets"))
        XCTAssertEqual(TroubleshootingBundle.strippedCallLog("garbage\n\(line)")
            .split(separator: "\n").count, 1)
    }

    func test_logStripsEveryLine() {
        let log = [line, line, line].joined(separator: "\n")
        let out = TroubleshootingBundle.strippedCallLog(log)
        XCTAssertEqual(out.split(separator: "\n").count, 3)
        XCTAssertFalse(out.contains("FULL MESSAGE BODY"))
    }

    /// End-to-end: a real (hermetic) AppState generates a real zip with the
    /// documented contents, and the packaged call log honors the privacy strip.
    @MainActor
    func test_generateProducesDocumentedBundle() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vireo-bundle-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
        defer { BundledTools.supportDirectoryOverride = nil }

        // Seed the support files the bundle packages.
        try line.write(to: tempRoot.appendingPathComponent("llm-calls.jsonl"),
                       atomically: true, encoding: .utf8)
        try "{}".write(to: tempRoot.appendingPathComponent("llm-verdicts.json"),
                       atomically: true, encoding: .utf8)

        let state = AppState()
        let dest = tempRoot.appendingPathComponent("bundle.zip")
        try await TroubleshootingBundle.generate(state: state, assistant: state.assistant,
                                                 destination: dest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))

        // Unpack and check the documented contents (TROUBLESHOOTING.md).
        let unpack = tempRoot.appendingPathComponent("unpacked", isDirectory: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", dest.path, unpack.path]
        try unzip.run(); unzip.waitUntilExit()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: unpack.path))
        for expected in ["manifest.json", "state.json", "llm-calls.metadata.jsonl",
                         "AGENT-GUIDE.md", "README.txt"] {
            XCTAssertTrue(names.contains(expected), "bundle missing \(expected)")
        }
        // The manifest stamps the format version the generating app was on.
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: unpack.appendingPathComponent("manifest.json"))) as? [String: Any])
        XCTAssertEqual(manifest["bundleFormat"] as? String,
                       String(TroubleshootingBundle.formatVersion))
        // The privacy boundary holds in the PACKAGED artifact, not just the helper.
        let packagedLog = try String(contentsOf: unpack.appendingPathComponent("llm-calls.metadata.jsonl"),
                                     encoding: .utf8)
        XCTAssertFalse(packagedLog.contains("FULL MESSAGE BODY"))
        XCTAssertTrue(packagedLog.contains("\"verdict\":\"ham\""))
        // state.json parses and carries the gate fields an agent reads first.
        let stateData = try Data(contentsOf: unpack.appendingPathComponent("state.json"))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: stateData) as? [String: Any])
        for key in ["system", "spamDetection", "classifyProbe", "inboxFolderClause",
                    "tagCounts", "verdictCounts"] {
            XCTAssertNotNil(obj[key], "state.json missing \(key)")
        }
        // The system section answers "where does the data live / what machine".
        let system = try XCTUnwrap(obj["system"] as? [String: Any])
        for key in ["supportDirectoryPath", "maildirRootPath", "physicalMemoryBytes",
                    "processorCount", "notmuchPath", "mbsyncPath"] {
            XCTAssertNotNil(system[key], "state.json system missing \(key)")
        }
        // The hermetic profile ran with an override — the bundle must say so.
        XCTAssertEqual(system["supportDirectoryPath"] as? String, tempRoot.path)
    }

    /// The keep-in-step contract: the agent guide shipped in the app resource
    /// states the SAME bundle format version the generator stamps. If this
    /// fails, someone changed the bundle without updating TROUBLESHOOTING.md
    /// (or vice versa).
    func test_shippedAgentGuideStatesCurrentFormatVersion() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "TROUBLESHOOTING", withExtension: "md"),
                                "TROUBLESHOOTING.md is not bundled as an app resource")
        let guide = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(guide.contains("Bundle format: \(TroubleshootingBundle.formatVersion)"),
                      "the shipped guide's 'Bundle format:' line must match formatVersion")
    }
}
