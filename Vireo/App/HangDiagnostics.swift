import Foundation
#if canImport(MetricKit)
import MetricKit
#endif

/// The content-free fields of one MetricKit hang diagnostic. `MXHangDiagnostic`
/// conforms below; tests feed plain structs, so the mapping is unit-tested
/// without waiting on a real (once-a-day) MetricKit delivery.
protocol HangDiagnosticInput {
    var hangMilliseconds: Int { get }
    /// `MXCallStackTree.jsonRepresentation()`: binary names, binary UUIDs,
    /// addresses, offsets and sample counts. Unsymbolicated — no symbol names
    /// and nothing from the user's mail.
    var callStackTreeJSON: Data { get }
    /// The build that hung — MetricKit delivers yesterday's diagnostics, so
    /// this can be an older build than the one sending.
    var diagnosticAppBuild: String { get }
}

/// What one hang becomes on the wire (see `Telemetry.reportHangs`).
struct HangEventBody: Equatable {
    let durationMs: Int
    /// `>=2s` / `<2s` — the same severity split as the stall bucket.
    let bucket: String
    let appBuild: String
    /// Nil when the tree could not be parsed or bounded.
    let callStackTreeJSON: String?
    /// How the tree was bounded — see `CallStackTreatment`.
    let callStackTreatment: String
}

/// Turns MetricKit hang diagnostics (GitLab #14) into bounded, content-free
/// telemetry bodies. The real thread snapshot of a hang — what the main thread
/// was actually doing — which our own watchdog cannot capture: it notices a
/// stall only after the blocker has let go.
enum HangDiagnostics {
    /// The worst hangs per delivery; the rest are dropped. Deliveries arrive
    /// at most about daily, so this bounds the event volume too.
    static let maxHangsPerDelivery = 3
    /// Per-event cap on the call-stack JSON, well under ingest limits.
    static let maxCallStackBytes = 64 * 1024

    enum CallStackTreatment: String {
        case full                       // the whole tree, under the cap
        case attributedThreadOnly = "attributed_thread_only" // other threads dropped to fit
        case omittedTooLarge = "omitted_too_large"           // even the hung thread was over the cap
        case unparseable                // not the JSON shape MetricKit documents
    }

    static func eventBodies(from inputs: [HangDiagnosticInput]) -> [HangEventBody] {
        inputs
            .sorted { $0.hangMilliseconds > $1.hangMilliseconds }
            .prefix(maxHangsPerDelivery)
            .map { input in
                let (json, treatment) = boundedCallStack(input.callStackTreeJSON)
                return HangEventBody(durationMs: input.hangMilliseconds,
                                     bucket: input.hangMilliseconds >= 2000 ? ">=2s" : "<2s",
                                     appBuild: input.diagnosticAppBuild,
                                     callStackTreeJSON: json,
                                     callStackTreatment: treatment.rawValue)
            }
    }

    /// The tree as-is when it fits; else only the thread(s) MetricKit
    /// attributes the hang to; else nothing. Never truncates mid-JSON.
    static func boundedCallStack(_ data: Data) -> (String?, CallStackTreatment) {
        guard let tree = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (nil, .unparseable)
        }
        if data.count <= maxCallStackBytes {
            return (String(decoding: data, as: UTF8.self), .full)
        }
        let stacks = tree["callStacks"] as? [[String: Any]] ?? []
        var slim = tree
        slim["callStacks"] = stacks.filter { ($0["threadAttributed"] as? Bool) == true }
        guard let slimData = try? JSONSerialization.data(withJSONObject: slim, options: [.sortedKeys]),
              slimData.count <= maxCallStackBytes else {
            return (nil, .omittedTooLarge)
        }
        return (String(decoding: slimData, as: UTF8.self), .attributedThreadOnly)
    }
}

#if canImport(MetricKit)
extension MXHangDiagnostic: HangDiagnosticInput {
    var hangMilliseconds: Int {
        let ms = hangDuration.converted(to: .milliseconds).value
        return ms.isFinite ? Int(min(max(ms, 0), Double(Int32.max))) : 0   // never trap on OS data
    }
    var callStackTreeJSON: Data { callStackTree.jsonRepresentation() }
    var diagnosticAppBuild: String { metaData.applicationBuildVersion }
}

/// Receives MetricKit's diagnostic payloads while crash reporting is on.
/// Subscribed in `Telemetry.start()` and removed in `stop()`, and
/// `Telemetry.reportHangs` re-checks the opt-in — nothing leaves for a user
/// who has not enabled diagnostics.
final class HangDiagnosticsSubscriber: NSObject, MXMetricManagerSubscriber {
    static let shared = HangDiagnosticsSubscriber()

    func subscribe() { MXMetricManager.shared.add(self) }
    func unsubscribe() { MXMetricManager.shared.remove(self) }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let hangs: [HangDiagnosticInput] = payloads.flatMap { $0.hangDiagnostics ?? [] }
        let bodies = HangDiagnostics.eventBodies(from: hangs)
        guard !bodies.isEmpty else { return }
        DispatchQueue.main.async { Telemetry.reportHangs(bodies) }
    }
}
#endif
