import Foundation
import os

/// `os_signpost` intervals around the paths stall telemetry keeps pointing at
/// (GitLab #14) — list reload / FULL rebuild, the post-sync cascade (and,
/// since #13, its index hygiene/publish and afterSync segments),
/// `ContactStore.republish`, the folder index, reader thread load, and the
/// workflow sweep. They show up in Instruments' Points of Interest track, so a
/// recorded hang lines up against the work that caused it.
///
/// Local only: signposts go to the unified log, never off the machine. Both
/// helpers are no-ops unless the log is enabled (Instruments attached), so the
/// production cost is one flag check. Names are static strings — never pass
/// anything derived from mail.
///
///     let signpost = Signposts.begin("list reload")
///     defer { Signposts.end(signpost) }
enum Signposts {
    static let log = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "io.nationalmachine.vireo",
                           category: .pointsOfInterest)
    private static let signposter = OSSignposter(logHandle: log)

    struct Interval {
        fileprivate let name: StaticString
        fileprivate let state: OSSignpostIntervalState?
    }

    static func begin(_ name: StaticString) -> Interval {
        guard signposter.isEnabled else { return Interval(name: name, state: nil) }
        return Interval(name: name, state: signposter.beginInterval(name))
    }

    static func end(_ interval: Interval) {
        guard let state = interval.state else { return }
        signposter.endInterval(interval.name, state)
    }
}
