import XCTest
@testable import Vireo

/// GitLab #14: MetricKit hang diagnostics → bounded telemetry bodies. Fed
/// plain structs through `HangDiagnosticInput`, so no real (daily) MetricKit
/// delivery is needed.
final class HangDiagnosticsTests: XCTestCase {

    private struct FakeHang: HangDiagnosticInput {
        var hangMilliseconds: Int
        var callStackTreeJSON: Data
        var diagnosticAppBuild = "86"
    }

    /// A tree in MetricKit's documented `jsonRepresentation()` shape.
    private func tree(attributedFrames: Int = 3, otherThreads: Int = 1, framesPerOther: Int = 3) -> Data {
        func frames(_ n: Int, binary: String) -> [[String: Any]] {
            (0..<n).map { i in
                ["binaryUUID": "5B3E6C2A-0000-4000-8000-0000000000\(String(format: "%02d", i % 100))",
                 "binaryName": binary, "offsetIntoBinaryTextSegment": 4096 + i,
                 "address": 0x1_0000_0000 + i, "sampleCount": 10]
            }
        }
        var stacks: [[String: Any]] = [["threadAttributed": true,
                                        "callStackRootFrames": frames(attributedFrames, binary: "Vireo")]]
        for _ in 0..<otherThreads {
            stacks.append(["threadAttributed": false,
                           "callStackRootFrames": frames(framesPerOther, binary: "AppKit")])
        }
        return try! JSONSerialization.data(withJSONObject: ["callStackPerThread": true, "callStacks": stacks])
    }

    func testSmallTreePassesThroughWhole() throws {
        let data = tree()
        let (json, treatment) = HangDiagnostics.boundedCallStack(data)
        XCTAssertEqual(treatment, .full)
        XCTAssertEqual(json, String(decoding: data, as: UTF8.self))
    }

    func testOversizeTreeKeepsOnlyTheHungThread() throws {
        let data = tree(attributedFrames: 20, otherThreads: 40, framesPerOther: 60)
        XCTAssertGreaterThan(data.count, HangDiagnostics.maxCallStackBytes, "precondition")
        let (json, treatment) = HangDiagnostics.boundedCallStack(data)
        XCTAssertEqual(treatment, .attributedThreadOnly)
        let out = try XCTUnwrap(json)
        XCTAssertLessThanOrEqual(out.utf8.count, HangDiagnostics.maxCallStackBytes)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        let stacks = try XCTUnwrap(parsed["callStacks"] as? [[String: Any]])
        XCTAssertEqual(stacks.count, 1)
        XCTAssertEqual(stacks.first?["threadAttributed"] as? Bool, true)
        XCTAssertEqual((stacks.first?["callStackRootFrames"] as? [Any])?.count, 20)
    }

    func testHungThreadOverTheCapIsOmittedNotTruncated() {
        let data = tree(attributedFrames: 2_000, otherThreads: 0)
        let (json, treatment) = HangDiagnostics.boundedCallStack(data)
        XCTAssertEqual(treatment, .omittedTooLarge)
        XCTAssertNil(json)
    }

    func testUnparseableTreeSendsNoTree() {
        let (json, treatment) = HangDiagnostics.boundedCallStack(Data("not json".utf8))
        XCTAssertEqual(treatment, .unparseable)
        XCTAssertNil(json)
    }

    func testBodiesKeepTheWorstHangsAndMapFields() {
        let hangs = [300, 4_100, 900, 2_000, 650].map {
            FakeHang(hangMilliseconds: $0, callStackTreeJSON: tree(), diagnosticAppBuild: "85")
        }
        let bodies = HangDiagnostics.eventBodies(from: hangs)
        XCTAssertEqual(bodies.map(\.durationMs), [4_100, 2_000, 900])
        XCTAssertEqual(bodies.map(\.bucket), [">=2s", ">=2s", "<2s"])
        XCTAssertEqual(Set(bodies.map(\.appBuild)), ["85"])
        XCTAssertEqual(Set(bodies.map(\.callStackTreatment)), ["full"])
        XCTAssertTrue(bodies.allSatisfy { $0.callStackTreeJSON != nil })
    }

    func testNoHangsNoBodies() {
        XCTAssertEqual(HangDiagnostics.eventBodies(from: []), [])
    }

    func testEveryBodyStaysWithinTheByteCap() {
        let hangs = (0..<5).map { i in
            FakeHang(hangMilliseconds: 1_000 + i,
                     callStackTreeJSON: tree(attributedFrames: 50 * (i + 1), otherThreads: 30, framesPerOther: 80))
        }
        for body in HangDiagnostics.eventBodies(from: hangs) {
            XCTAssertLessThanOrEqual(body.callStackTreeJSON?.utf8.count ?? 0, HangDiagnostics.maxCallStackBytes)
        }
    }
}
