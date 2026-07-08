import Foundation

/// A user-submitted issue report (Help ▸ Report an Issue…). Everything in it is
/// there because the user typed it or switched it on in the form — nothing is
/// collected behind their back.
struct IssueReport: Equatable {
    var description: String = ""
    /// Optional reply address. Empty = anonymous report.
    var email: String = ""
    /// The form's consent switch for attaching app/system facts (version, macOS,
    /// Mac model). Defaults on in the UI, but the payload honors whatever it says.
    var includeDiagnostics: Bool = true
}

/// Sends user issue reports to the self-hosted GlitchTip instance via the
/// Sentry store API — a single direct POST, deliberately NOT through the
/// crash-reporting SDK (`Telemetry`). The SDK only runs for users who opted
/// into Settings ▸ Diagnostics; a report form must work either way, and
/// clicking Send IS the explicit ask for this one payload to leave the Mac.
/// Same DSN (Info.plist `SentryDSN`), same privacy rule: nothing from the
/// user's mail is ever attached.
enum IssueReporter {

    struct Endpoint: Equatable {
        let storeURL: URL
        let envelopeURL: URL
        let authHeader: String
    }

    /// A note the user attaches to a specific crash on the launch after it
    /// happened (GlitchTip shows these on the issue's "User Reports" tab).
    /// Only reachable when diagnostics are opted in — the SDK has to have
    /// captured the crash for there to be an event to annotate.
    struct CrashFeedback: Equatable {
        var eventID: String
        var comments: String = ""
        /// Optional reply address, same rule as `IssueReport`: empty = anonymous.
        var email: String = ""
    }

    /// App/system facts attached only when the form's consent switch is on.
    struct Diagnostics: Equatable {
        let appVersion: String
        let build: String
        let osVersion: String
        let macModel: String
        let environment: String
    }

    enum SendError: LocalizedError {
        case notConfigured
        case serverRejected(Int)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "This build has no reporting server configured."
            case .serverRejected(let status): return "The server didn't accept the report (HTTP \(status))."
            }
        }
    }

    /// Whether this build can send reports at all (a DSN is baked in — dev builds
    /// and forks without one fall back to email in the form).
    static var isConfigured: Bool { configuredDSN != nil }

    /// DSN `scheme://publicKey@host[:port]/projectId` → the store endpoint
    /// (`scheme://host[:port]/api/projectId/store/`) plus its auth header.
    static func endpoint(fromDSN dsn: String) -> Endpoint? {
        guard let url = URL(string: dsn),
              let scheme = url.scheme, let host = url.host,
              let key = url.user, !key.isEmpty else { return nil }
        let projectID = url.lastPathComponent
        guard !projectID.isEmpty, projectID != "/" else { return nil }

        let port = url.port.map { ":\($0)" } ?? ""
        let base = "\(scheme)://\(host)\(port)/api/\(projectID)"
        guard let storeURL = URL(string: "\(base)/store/"),
              let envelopeURL = URL(string: "\(base)/envelope/") else { return nil }
        return Endpoint(
            storeURL: storeURL,
            envelopeURL: envelopeURL,
            authHeader: "Sentry sentry_version=7, sentry_client=vireo-issue-report/1.0, sentry_key=\(key)")
    }

    /// The event body. Pure so tests can pin the exact shape — see
    /// `IssueReporterTests.testPayloadNeverGrowsUnauditedKeys` before adding keys.
    static func payload(for report: IssueReport, diagnostics: Diagnostics,
                        eventID: String, timestamp: String) -> [String: Any] {
        var event: [String: Any] = [
            "event_id": eventID,
            "timestamp": timestamp,
            "platform": "cocoa",
            "level": "info",
            "logger": "user.report",
            "message": ["formatted": report.description],
            "tags": ["kind": "user-report"],
        ]

        if report.includeDiagnostics {
            event["release"] = "vireo@\(diagnostics.appVersion)"
            event["dist"] = diagnostics.build
            event["environment"] = diagnostics.environment
            event["contexts"] = [
                "os": ["name": "macOS", "version": diagnostics.osVersion],
                "device": ["model": diagnostics.macModel],
            ]
        }

        let email = report.email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty {
            event["user"] = ["email": email]
        }
        return event
    }

    /// The crash-feedback body, in the SDK's legacy `user_report` envelope format —
    /// the one GlitchTip renders on an issue's "User Reports" tab (the newer
    /// `SentryFeedback` event type is not supported there). Three newline-separated
    /// lines: envelope header, item header with exact byte length, item payload.
    /// Pure so tests can pin the shape.
    static func envelope(for feedback: CrashFeedback, sentAt: String) throws -> Data {
        let item: [String: String] = [
            "event_id": feedback.eventID,
            "email": feedback.email.trimmingCharacters(in: .whitespacesAndNewlines),
            "name": "",
            "comments": feedback.comments,
        ]
        let itemData = try JSONSerialization.data(withJSONObject: item)
        let headerData = try JSONSerialization.data(withJSONObject: [
            "event_id": feedback.eventID,
            "sent_at": sentAt,
        ])
        let itemHeaderData = try JSONSerialization.data(withJSONObject: [
            "type": "user_report",
            "length": itemData.count,
        ] as [String: Any])

        let newline = Data("\n".utf8)
        return headerData + newline + itemHeaderData + newline + itemData
    }

    /// POST the report. Throws with a user-presentable message on failure so the
    /// form can show it and offer the email fallback.
    static func send(_ report: IssueReport) async throws {
        guard let dsn = configuredDSN, let endpoint = endpoint(fromDSN: dsn) else {
            throw SendError.notConfigured
        }
        let event = payload(for: report, diagnostics: currentDiagnostics(),
                            eventID: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                            timestamp: ISO8601DateFormatter().string(from: Date()))
        try await post(try JSONSerialization.data(withJSONObject: event),
                       to: endpoint.storeURL, contentType: "application/json",
                       authHeader: endpoint.authHeader, what: "report")
    }

    /// POST crash feedback, attaching it to the crash event it annotates.
    static func sendCrashFeedback(_ feedback: CrashFeedback) async throws {
        guard let dsn = configuredDSN, let endpoint = endpoint(fromDSN: dsn) else {
            throw SendError.notConfigured
        }
        let body = try envelope(for: feedback, sentAt: ISO8601DateFormatter().string(from: Date()))
        try await post(body, to: endpoint.envelopeURL, contentType: "application/x-sentry-envelope",
                       authHeader: endpoint.authHeader, what: "crash feedback")
    }

    private static func post(_ body: Data, to url: URL, contentType: String,
                             authHeader: String, what: String) async throws {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(authHeader, forHTTPHeaderField: "X-Sentry-Auth")
        request.httpBody = body

        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            DebugLog.info("IssueReporter: \(what) failed with HTTP \(status)")
            throw SendError.serverRejected(status)
        }
        DebugLog.info("IssueReporter: \(what) sent")
    }

    private static var configuredDSN: String? {
        guard let dsn = Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String,
              !dsn.isEmpty else { return nil }
        return dsn
    }

    /// Internal (not private) so the form can show the user the exact values the
    /// consent switch would attach — consent to specifics, not to a category.
    static func currentDiagnostics() -> Diagnostics {
        let info = Bundle.main.infoDictionary
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if DEBUG
        let environment = "development"
        #else
        let environment = "production"
        #endif
        return Diagnostics(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "0",
            build: info?["CFBundleVersion"] as? String ?? "0",
            osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            macModel: hardwareModel(),
            environment: environment)
    }

    /// e.g. "Mac15,6" — the board identifier, not a serial; says which hardware,
    /// never whose.
    private static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var chars = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &chars, &size, nil, 0)
        return String(cString: chars)
    }
}
