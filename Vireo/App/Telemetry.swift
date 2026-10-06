import Foundation
#if canImport(Sentry)
import Sentry
#endif

/// Diagnostics (crash / error reporting) settings — persisted in config.json's
/// `diagnostics` section (nil = off). OPT-IN by design: Vireo reads people's
/// mail, and the whole product promise is "nothing leaves your Mac unless you
/// asked it to." So this ships default-OFF; the user turns it on in
/// Settings ▸ Diagnostics, and even then only crash/error metadata (never mail
/// content) goes to the self-hosted, no-third-party instance.
struct DiagnosticsConfig: Codable, Equatable {
    var enabled: Bool = false
    /// "Invasive diagnostics" (Settings ▸ Advanced): stall/error reports also
    /// carry the recent activity log and current view — which can reveal
    /// subjects and sender names. For debugging volunteers only; optional so
    /// configs written before the field existed still decode.
    var invasive: Bool? = nil

    static let `default` = DiagnosticsConfig()
}

/// Crash + error reporting via the self-hosted GlitchTip instance
/// (Sentry-API-compatible), gated behind the user's opt-in.
///
/// Two invariants:
///  1. **Opt-in.** The SDK is only ever *started* when the user has enabled
///     diagnostics (`DiagnosticsConfig.enabled`). Default-off means the SDK never
///     initializes, so there is zero possibility of egress for the silent majority.
///  2. **No PII.** Even when on, `sendDefaultPii = false` plus a `beforeSend` scrub
///     strip user/request. Never attach a subject, address, or body anywhere.
///
/// `SentryDSN` (Info.plist, set from project.yml) points at the instance — DEBUG
/// builds use `SentryDSNDev` instead (the alert-less macos-app-dev project, so dev
/// QA noise never emails). An empty/missing DSN makes it a no-op so forks without
/// an instance run untouched.
enum Telemetry {
    private static var started = false

    /// Set (on the main thread) when the SDK detects the previous run crashed —
    /// the crash event's id, which the crash-feedback prompt (RootView) attaches
    /// the user's "what I was doing" note to. The SDK fires the callback when it
    /// prepares the stored crash for sending, async after start, so RootView both
    /// checks this and listens for `crashedLastRunNotification`.
    static private(set) var crashedLastRunEventID: String?
    static let crashedLastRunNotification = Notification.Name("VireoCrashedLastRun")

    /// Called once at launch, first thing in `VireoApp.init()` — before AppState is
    /// constructed, so a crash during app-state init is captured too (for opted-in
    /// users). No-op unless opted in AND a DSN is configured.
    static func startIfEnabled() {
        // The user's stored opt-in, read from disk because AppState doesn't
        // exist yet — once, not twice (#24): this runs on main before the app.
        guard let diagnostics = ConfigFile.load().diagnostics, diagnostics.enabled else { return }
        invasiveEnabled = diagnostics.invasive ?? false
        start()
    }

    /// "Invasive diagnostics" (Settings ▸ Advanced, default off): stall reports
    /// carry the last moments of the activity log + the current view. Set live
    /// by AppState's diagnostics didSet.
    static var invasiveEnabled = false
    /// Supplies the "what was happening" snapshot (view, query, sync state) —
    /// installed by AppState; called on the main actor from reportStall.
    static var invasiveContextProvider: (() -> [String: String])?

    /// Reflect a live toggle from Settings. Turning it on mid-session can't retro-catch
    /// an earlier crash, but everything from here on flows; turning it off closes the
    /// SDK so nothing more leaves the machine.
    static func setEnabled(_ on: Bool) {
        if on { start() } else { stop() }
    }

    private static func start() {
        #if canImport(Sentry)
        guard !started else { return }
        // DSN from Info.plist (set in project.yml). Empty = no instance configured →
        // stay a no-op even for an opted-in user (forks). DEBUG builds use the
        // dev project's DSN (SentryDSNDev): same instance, but that project has no
        // alert rules, so dev QA stalls never email like production incidents.
        #if DEBUG
        let dsnKey = "SentryDSNDev"
        #else
        let dsnKey = "SentryDSN"
        #endif
        guard let dsn = Bundle.main.object(forInfoDictionaryKey: dsnKey) as? String,
              !dsn.isEmpty else { return }

        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let build        = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"

        SentrySDK.start { options in
            options.dsn = dsn
            // GlitchTip parses "name@version"; `dist` (build number) aids symbolication.
            options.releaseName = "vireo@\(shortVersion)"
            options.dist = build

            #if DEBUG
            options.environment = "development"
            #else
            options.environment = "production"
            #endif

            // --- Privacy: Vireo is an email client. Do NOT leak PII. ---
            options.sendDefaultPii = false          // no IP / username auto-attached

            // --- GlitchTip capability tuning ---
            // GlitchTip is error/crash-first; performance tracing + release-health
            // sessions are partial/unsupported, so keep them off (no noise, no wasted
            // payload). Enable later only if the instance grows support.
            options.tracesSampleRate = 0.0
            options.enableAutoSessionTracking = false
            options.attachStacktrace = true

            // --- macOS false-positive killers (field find, 2026-07-14) ---
            // Both heuristics are iOS-tuned and misfire on macOS: watchdog-
            // termination infers a crash from any teardown that doesn't match
            // iOS's shape — a normal ⌘Q trips it, so every relaunch showed
            // "we crashed last time" — and app-hang tracking reads the
            // sleep/wake gap as a >2s main-thread hang (the "App Hanging"
            // GlitchTip noise). Real crashes still report via the signal/mach
            // handlers; our own MainThreadWatchdog covers stall telemetry.
            options.enableWatchdogTerminationTracking = false
            options.enableAppHangTracking = false

            // Belt-and-suspenders scrub: drop anything that could carry mail content
            // or addresses before an event leaves the machine. If breadcrumbs/extra
            // context are ever added, audit that none can contain a subject/address/body.
            options.beforeSend = { event in
                event.user = nil                    // never identify the person
                event.request = nil                 // no URLs / query strings
                attachRawCrashDetail(to: event)
                return event
            }

            // Fires (once) when the previous run's crash is being sent, so the UI
            // can offer to attach the user's own account of what happened.
            options.onCrashedLastRun = { event in
                DispatchQueue.main.async {
                    crashedLastRunEventID = event.eventId.sentryIdString
                    NotificationCenter.default.post(name: crashedLastRunNotification, object: nil)
                    DebugLog.info("Telemetry: previous run crashed (event \(event.eventId.sentryIdString))")
                }
            }
        }
        started = true
        #if canImport(MetricKit)
        HangDiagnosticsSubscriber.shared.subscribe()   // hang stacks, same opt-in (reportHangs)
        #endif
        DebugLog.info("Telemetry: crash reporting enabled (opted in)")
        #endif
    }

    /// A main-thread stall worth telling the server about (fed by
    /// MainThreadWatchdog). Only for opted-in users (SDK running), only for
    /// SERIOUS stalls, and rate-limited hard — this is a beta-fleet signal
    /// ("where does the UI hang for people?"), not a firehose. Carries the
    /// duration and the `last_operation` category (StallAttribution — an
    /// allow-listed code literal such as `sync` or `list`) and nothing else:
    /// no mail content, no context that could identify what the user was reading.
    static func reportStall(milliseconds: Int, lastOperation: String) {
        #if canImport(Sentry)
        // Invasive volunteers report lower and more often — they asked for it.
        let threshold = invasiveEnabled ? 500 : 700
        let minInterval: TimeInterval = invasiveEnabled ? 60 : 300
        guard started, milliseconds >= threshold else { return }
        let now = Date()
        guard lastStallReport.map({ now.timeIntervalSince($0) > minInterval }) ?? true else { return }
        lastStallReport = now
        SentrySDK.capture(message: "main thread stalled") { scope in
            scope.setLevel(.warning)
            scope.setExtra(value: milliseconds, key: "duration_ms")
            // Coarse bucket tag so GlitchTip can slice frequency by severity.
            scope.setTag(value: milliseconds >= 2000 ? ">=2s" : ">=700ms", key: "stall_bucket")
            // What was running: a log CATEGORY, never a subject/sender/path.
            scope.setTag(value: lastOperation, key: "last_operation")
            // The invasive payload: what the app was doing when it hung. CAN
            // contain subjects/senders (the activity log logs them) — which is
            // exactly why this ships default-OFF behind its own explicit toggle.
            if invasiveEnabled {
                scope.setTag(value: "on", key: "invasive")
                scope.setExtra(value: DebugLog.tail(25, maxChars: 2400), key: "activity_log_tail")
                for (k, v) in invasiveContextProvider?() ?? [:] {
                    scope.setExtra(value: v, key: k)
                }
            }
        }
        #endif
    }
    private static var lastStallReport: Date?

    /// MetricKit hang diagnostics (HangDiagnosticsSubscriber → HangDiagnostics):
    /// the hung thread's real call-stack tree, which the watchdog's after-the-
    /// fact hop cannot see. Same tier as crash reports — unsymbolicated binary
    /// names + offsets, no mail content — so it needs only the main opt-in.
    /// Bounded by HangDiagnostics (≤3 per daily delivery, ≤64 KB tree each).
    static func reportHangs(_ bodies: [HangEventBody]) {
        #if canImport(Sentry)
        guard started else { return }
        for body in bodies {
            SentrySDK.capture(message: "main thread hang (MetricKit)") { scope in
                scope.setLevel(.warning)
                scope.setTag(value: "metrickit", key: "source")
                scope.setTag(value: body.bucket, key: "hang_bucket")
                scope.setExtra(value: body.durationMs, key: "duration_ms")
                scope.setExtra(value: body.appBuild, key: "diagnostic_app_build")
                scope.setExtra(value: body.callStackTreatment, key: "call_stack_treatment")
                if let tree = body.callStackTreeJSON {
                    scope.setExtra(value: tree, key: "call_stack_tree_json")
                }
            }
        }
        #endif
    }

    private static func stop() {
        #if canImport(Sentry)
        guard started else { return }
        #if canImport(MetricKit)
        HangDiagnosticsSubscriber.shared.unsubscribe()
        #endif
        SentrySDK.close()
        started = false
        DebugLog.info("Telemetry: crash reporting disabled")
        #endif
    }

    #if canImport(Sentry)
    /// GlitchTip's event storage DROPS the `threads` and `debug_meta` interfaces —
    /// verified 2026-07-17 against a real crash event: the stored payload has
    /// neither, which is why every macOS crash on the server shows only the
    /// crashed thread and left us reconstructing the rest from local .ips files
    /// during the July-16 crash storm. Scope extras, by contrast, demonstrably
    /// survive (the stall reports' fields all display). Until GlitchTip keeps the
    /// real interfaces, mirror a compact JSON form of both into `extra` so every
    /// crash arrives with the full thread list + image table for offline
    /// symbolication. Addresses and symbol names only — no mail content.
    private static func attachRawCrashDetail(to event: Event) {
        let threads = (event.threads ?? []).map { $0.serialize() }
        let images = (event.debugMeta ?? []).map { $0.serialize() }
        guard !threads.isEmpty || !images.isEmpty else { return }
        var extra = event.extra ?? [:]
        if !threads.isEmpty, let json = Self.compactJSON(threadDicts: threads) {
            extra["all_threads_json"] = json
        }
        if !images.isEmpty, let json = Self.compactJSON(imageDicts: images) {
            extra["debug_images_json"] = json
        }
        event.extra = extra
    }
    #endif

    /// Trim serialized SentryThread dicts to the symbolication essentials and
    /// bound the payload: per-thread frame cap keeps a pathological stack from
    /// bloating the event past ingest limits. Internal for tests.
    static let maxThreads = 48
    static let maxFramesPerThread = 80

    static func compactJSON(threadDicts: [[String: Any]]) -> String? {
        let slim: [[String: Any]] = threadDicts.prefix(maxThreads).map { t in
            var out: [String: Any] = [:]
            for k in ["id", "name", "crashed", "current"] where t[k] != nil { out[k] = t[k] }
            if let st = t["stacktrace"] as? [String: Any],
               let frames = st["frames"] as? [[String: Any]] {
                out["frames"] = frames.suffix(maxFramesPerThread).map { f -> [String: Any] in
                    var slimFrame: [String: Any] = [:]
                    for k in ["instruction_addr", "image_addr", "symbol_addr", "function", "package"]
                    where f[k] != nil { slimFrame[k] = f[k] }
                    return slimFrame
                }
            }
            return out
        }
        return jsonString(slim)
    }

    static func compactJSON(imageDicts: [[String: Any]]) -> String? {
        let slim: [[String: Any]] = imageDicts.map { img in
            var out: [String: Any] = [:]
            for k in ["debug_id", "uuid", "image_addr", "image_size", "code_file", "name", "type"]
            where img[k] != nil { out[k] = img[k] }
            return out
        }
        return jsonString(slim)
    }

    private static func jsonString(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
