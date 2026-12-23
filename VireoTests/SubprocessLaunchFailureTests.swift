import XCTest
@testable import Vireo

/// A subprocess that fails to LAUNCH must not leak its pipe readers. Each
/// failed launch used to park two threads forever on `readDataToEndOfFile`
/// (the parent still held the pipes' write ends), and a few dozen of them
/// exhausted the shared background-thread pool — after which nothing queued
/// there ran again. Found 2026-12-23: on a Mac without notmuch the unit suite
/// hung instead of failing.
final class SubprocessLaunchFailureTests: XCTestCase {

    private static let missingBinary = "/nonexistent/vireo-test/no-such-tool"

    func testAMissingBinaryThrows() async {
        do {
            _ = try await Subprocess.run(Self.missingBinary, [], env: [:])
            XCTFail("launching a missing binary must throw")
        } catch {
            // Thrown is the point.
        }
    }

    /// Far more failed launches than the thread pool has threads, then a real
    /// one. With the readers leaked the real one never gets a thread and this
    /// times out; with them released it finishes at once. The timeout is the
    /// failure signal only — generous, so a loaded host can't trip it.
    func testManyFailedLaunches_leaveLaterSubprocessesAbleToRun() async {
        let finished = expectation(description: "a subprocess still runs after many failed launches")
        Task.detached {
            for _ in 0..<200 {
                _ = try? await Subprocess.run(Self.missingBinary, [], env: [:])
                _ = try? await Subprocess.runWithProgress(Self.missingBinary, [], env: [:]) { _ in }
            }
            let echo = try? await Subprocess.run("/bin/echo", ["still alive"], env: [:])
            XCTAssertEqual(echo?.status, 0)
            XCTAssertEqual(echo.map { String(decoding: $0.stdout, as: UTF8.self) }, "still alive\n")
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 120)
    }
}
