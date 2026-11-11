import Foundation
import AppKit

/// "Generate Troubleshooting Bundle" (Settings ▸ Diagnostics): one zip with
/// everything needed to diagnose assistant/spam/sync issues WITHOUT
/// back-and-forth on the user's machine — born from the 2026-07-15 "new mail
/// gets no badge" hunt, where every relevant gate had declined silently and
/// diagnosis needed four separate file reads plus a live model probe.
///
/// The bundle's contents (and what is deliberately EXCLUDED — message bodies,
/// attachments, passwords) are documented in TROUBLESHOOTING.md at the repo
/// root; the Diagnostics pane shows the same disclosure. Keep all three in step.
@MainActor
enum TroubleshootingBundle {

    /// The bundle format version — stamped into manifest.json and stated in the
    /// packaged agent guide, so whoever reads a bundle knows which schema the
    /// user's app was on when they generated it. Bump when contents change, and
    /// update TROUBLESHOOTING.md's "Bundle format" line to match (a test pins
    /// the two together).
    static let formatVersion = 3

    // MARK: - Call-log stripping (pure — tests pin it)

    /// One JSONL line of llm-calls.jsonl → the same record without the
    /// `request`/`response` fields, which carry full message text and prompt
    /// content. Timing/verdict/subject metadata stays (subjects are disclosed).
    /// Unparseable lines are dropped rather than leaked as-is.
    nonisolated static func strippedCallLine(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        obj.removeValue(forKey: "request")
        obj.removeValue(forKey: "response")
        guard let out = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return nil }
        return String(decoding: out, as: UTF8.self)
    }

    nonisolated static func strippedCallLog(_ jsonl: String) -> String {
        jsonl.split(separator: "\n").compactMap { strippedCallLine(String($0)) }.joined(separator: "\n")
    }

    // MARK: - The state report

    struct ModelProbe: Codable {
        let model: String
        let reachable: Bool
        let installedModelCount: Int?
        let error: String?
    }

    /// Machine + storage facts an agent needs before anything else: where the
    /// data actually lives on THIS machine (the support dir and the maildir are
    /// intentionally separate places, and ~/Library is hidden in Finder — both
    /// have burned live debugging sessions), whether a dev override relocated
    /// it, and whether the machine is starved for disk or memory.
    struct SystemReport: Codable {
        let macOS: String
        let hardwareModel: String?
        let architecture: String?
        let processorCount: Int
        let physicalMemoryBytes: UInt64
        let diskFreeBytes: Int64?
        let diskTotalBytes: Int?
        // Where the data lives (the answer to "her data folder isn't there").
        let supportDirectoryPath: String
        let maildirRootPath: String
        let dataDirOverride: String?     // VIREO_DATA_DIR, when set (dev/QA)
        let supportDirSizeKB: Int?
        let maildirSizeKB: Int?
        // Which helper binaries resolve (bundled vs Homebrew fallback — a dev
        // build without the bundled helpers behaves differently).
        let notmuchPath: String
        let mbsyncPath: String
    }

    struct StateReport: Codable {
        // Machine + storage facts (see SystemReport).
        let system: SystemReport
        // Assistant configuration (the gates that decide whether passes run).
        let llmEnabled: Bool
        let llmBackend: String
        let llmBaseURL: String
        let llmModel: String
        let llmSummaryModel: String
        let llmMode: String
        let spamDetection: Bool
        let summaries: Bool
        // Engine + pipeline state at generation time.
        let llmPreviewing: Bool
        let llmSummarizing: Bool
        let spamFilteringEnabled: Bool
        let syncIntervalMinutes: Int
        // Live connectivity probes — run at generation time.
        let classifyProbe: ModelProbe
        let summaryProbe: ModelProbe
        // Folder-role resolution (an empty inbox clause silently disables passes).
        let inboxFolderClause: String
        let junkFolderPaths: [String]
        let trashFolderPaths: [String]
        let sentFolderPaths: [String]
        let draftsFolderPaths: [String]
        // The exact query the catch-up pass runs, and what it currently matches.
        let catchUpWindowSelector: String?
        let catchUpWindowMatchCount: Int?      // capped at 500
        let catchUpWindowMatchesWithStoreEntry: Int?
        /// Cumulative per-clause counts of the catch-up window (format 3): each
        /// step ANDs one more clause, so a collapse to 0 names its clause.
        struct ClauseCount: Codable {
            let clause: String
            let count: Int
        }
        let catchUpWindowClauseCounts: [ClauseCount]?
        // Mailbox tag counts (numbers only).
        let tagCounts: [String: Int]
        // Verdict-store shape: total + per-verdict counts, overall and last 48h.
        let verdictStoreTotal: Int
        let verdictCounts: [String: Int]
        let verdictCountsLast48h: [String: Int]
        let newestVerdictDate: Date?
    }

    // MARK: - Generation

    /// Assemble the bundle into `destination` (a .zip path the user chose).
    /// The state report needs the app (main); every file step after it —
    /// copies, the call-log strip, the `ditto` zip and its wait — runs off
    /// main (#21): `waitUntilExit()` used to block the main thread for the
    /// whole zip.
    static func generate(state: AppState, assistant: AssistantEngine,
                         destination: URL) async throws {
        // State report (includes the live model probes — the slow part).
        let report = await buildStateReport(state: state, assistant: assistant)
        let support = BundledTools.supportDirectory
        let inputs = BundleInputs(
            formatVersion: formatVersion,
            files: [("config.json", ConfigFile.url),
                    ("vireo.log", DebugLog.url),
                    ("llm-verdicts.json", support.appendingPathComponent("llm-verdicts.json"))],
            callLog: support.appendingPathComponent("llm-calls.jsonl"))
        await StoreWriter.shared.flush()   // copy the config as last saved, not as last queued
        try await Task.detached(priority: .userInitiated) {
            try writeBundle(report: report, inputs: inputs, destination: destination)
        }.value
    }

    /// Paths and constants resolved on main for the off-main bundle writer.
    private struct BundleInputs: Sendable {
        let formatVersion: Int
        let files: [(name: String, url: URL)]
        let callLog: URL
    }

    nonisolated private static func writeBundle(report: StateReport, inputs: BundleInputs,
                                                destination: URL) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("vireo-bundle-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. Manifest.
        let bundleInfo = Bundle.main.infoDictionary ?? [:]
        let manifest: [String: String] = [
            "bundleFormat": String(inputs.formatVersion),
            "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "appVersion": bundleInfo["CFBundleShortVersionString"] as? String ?? "?",
            "appBuild": bundleInfo["CFBundleVersion"] as? String ?? "?",
            "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: work.appendingPathComponent("manifest.json"))

        // 2. State report.
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(report).write(to: work.appendingPathComponent("state.json"))

        // 3. File copies. config.json holds no secrets (passwords live in
        //    Keychain); the log and verdict store carry sender names, subject
        //    lines, and AI summaries — disclosed in the pane and the doc.
        for (name, url) in inputs.files where fm.fileExists(atPath: url.path) {
            try? fm.copyItem(at: url, to: work.appendingPathComponent(name))
        }
        // 4. Model-call log, stripped to metadata (bodies/prompts removed).
        if let raw = try? String(contentsOf: inputs.callLog, encoding: .utf8) {
            try strippedCallLog(raw).write(to: work.appendingPathComponent("llm-calls.metadata.jsonl"),
                                           atomically: true, encoding: .utf8)
        }
        // 5. The agent debugging guide travels IN the bundle (a copy of the
        //    repo's TROUBLESHOOTING.md, shipped as an app resource), so the
        //    instructions an agent reads are the ones matching the app version
        //    that generated the bundle — not whatever the repo says today.
        if let guide = Bundle.main.url(forResource: "TROUBLESHOOTING", withExtension: "md") {
            try? fm.copyItem(at: guide, to: work.appendingPathComponent("AGENT-GUIDE.md"))
        }
        let readme = """
        Vireo troubleshooting bundle (format \(inputs.formatVersion)). AGENT-GUIDE.md in this
        zip documents every file and how to debug from it — start with state.json
        (live gates + connectivity probes + system/data-location facts), then
        vireo.log (grep "assistant:" and "llm:").
        No message bodies, attachments, or passwords are included.
        """
        try readme.write(to: work.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)

        // 6. Zip via ditto (always present; preserves nothing we don't add).
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        zip.arguments = ["-c", "-k", work.path, destination.path]
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else {
            throw NSError(domain: "Vireo.TroubleshootingBundle", code: Int(zip.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't create the zip archive."])
        }
    }

    // MARK: - System facts

    nonisolated private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    /// `du -sk` — the C walk; a Swift enumerator over a multi-GB maildir is
    /// dramatically slower. nil when the path doesn't exist or du fails.
    nonisolated private static func directorySizeKB(_ path: String) async -> Int? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
                p.arguments = ["-sk", path]
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { cont.resume(returning: nil); return }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let first = String(decoding: data, as: UTF8.self)
                    .split(separator: "\t").first.map(String.init) ?? ""
                cont.resume(returning: Int(first.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
    }

    private static func buildSystemReport() async -> SystemReport {
        let support = BundledTools.supportDirectory
        let maildir = MbsyncConfig.maildirRoot
        var arch: String? = nil
        var un = utsname()
        if uname(&un) == 0 {
            arch = withUnsafeBytes(of: &un.machine) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
        }
        let volume = try? support.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        return SystemReport(
            macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            hardwareModel: sysctlString("hw.model"),
            architecture: arch,
            processorCount: ProcessInfo.processInfo.processorCount,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            diskFreeBytes: volume?.volumeAvailableCapacityForImportantUsage,
            diskTotalBytes: volume?.volumeTotalCapacity,
            supportDirectoryPath: support.path,
            maildirRootPath: maildir,
            dataDirOverride: ProcessInfo.processInfo.environment["VIREO_DATA_DIR"],
            supportDirSizeKB: await directorySizeKB(support.path),
            maildirSizeKB: await directorySizeKB(maildir),
            notmuchPath: BundledTools.path(for: "notmuch"),
            mbsyncPath: BundledTools.path(for: "mbsync")
        )
    }

    private static func buildStateReport(state: AppState, assistant: AssistantEngine) async -> StateReport {
        let llm = state.llm

        func probe(_ client: any LLMChatting, model: String) async -> ModelProbe {
            do {
                let count = try await client.test()
                return ModelProbe(model: model, reachable: true, installedModelCount: count, error: nil)
            } catch {
                return ModelProbe(model: model, reachable: false, installedModelCount: nil,
                                  error: String(describing: error))
            }
        }
        let classifyProbe = await probe(llm.makeClient(), model: llm.model)
        let summaryProbe = await probe(llm.makeSummaryClient(), model: llm.effectiveSummaryModel)

        // Tag counts — numbers only. Each named tag lifts its own exclusion.
        var tagCounts: [String: Int] = [:]
        for tag in ["inbox", "unread", "spam", "suspected-spam", ReplyRescue.serverSpamTag, "spam-checked", "spam-routing", SpamPipeline.rescueRoutingTag,
                    "llm-reviewed", "llm-error", "llm-spam", "llm-ham", "llm-user",
                    "screened", "snoozed", "deleted"] {
            tagCounts[tag] = (try? await state.notmuch.count(.freeText("tag:\(tag)"),
                                                             includeSnoozed: true, lane: .background)) ?? -1
        }

        // The catch-up window: what the pass would see right now, and how many
        // of those messages already have a verdict-store entry (a high overlap
        // with only summary-verdict entries = the sparkles-but-no-badge shape).
        let selector = assistant.catchUpWindowSelector()
        var windowCount: Int?
        var windowWithEntry: Int?
        if let selector {
            let ids = (try? await state.notmuch.messageIDs(matching: selector, limit: 500,
                                                           lane: .background)) ?? []
            windowCount = ids.count
            windowWithEntry = ids.filter { state.llmActivity.byMessage[$0] != nil }.count
        }
        // Per-clause counts: when the full window is 0 over a store that plainly
        // has unbadged inbox mail, these name the clause that zeroed it.
        var clauseCounts: [StateReport.ClauseCount]?
        if let steps = assistant.catchUpWindowClauses() {
            clauseCounts = []
            for (label, stepSelector) in steps {
                let n = (try? await state.notmuch.count(.freeText(stepSelector),
                                                        includeSnoozed: true, lane: .background)) ?? -1
                clauseCounts?.append(.init(clause: label, count: n))
            }
        }

        // Verdict-store shape.
        let entries = state.llmActivity.byMessage.values
        var counts: [String: Int] = [:]
        var counts48: [String: Int] = [:]
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        for e in entries {
            counts[e.verdict, default: 0] += 1
            if e.date > cutoff { counts48[e.verdict, default: 0] += 1 }
        }

        return StateReport(
            system: await buildSystemReport(),
            llmEnabled: llm.enabled,
            llmBackend: llm.backend.rawValue,
            llmBaseURL: llm.baseURL,
            llmModel: llm.model,
            llmSummaryModel: llm.effectiveSummaryModel,
            llmMode: llm.mode.rawValue,
            spamDetection: llm.spamDetection,
            summaries: llm.summaries,
            llmPreviewing: assistant.llmPreviewing,
            llmSummarizing: assistant.llmSummarizing,
            spamFilteringEnabled: state.spamFilteringEnabled,
            syncIntervalMinutes: SyncInterval.minutes(),
            classifyProbe: classifyProbe,
            summaryProbe: summaryProbe,
            inboxFolderClause: state.folderStore.inboxFolderClause(),
            junkFolderPaths: state.folderStore.junkFolderPaths(),
            trashFolderPaths: state.folderStore.trashFolderPaths(),
            sentFolderPaths: state.folderStore.sentFolderPaths(),
            draftsFolderPaths: state.folderStore.draftsFolderPaths(),
            catchUpWindowSelector: selector,
            catchUpWindowMatchCount: windowCount,
            catchUpWindowMatchesWithStoreEntry: windowWithEntry,
            catchUpWindowClauseCounts: clauseCounts,
            tagCounts: tagCounts,
            verdictStoreTotal: entries.count,
            verdictCounts: counts,
            verdictCountsLast48h: counts48,
            newestVerdictDate: entries.map(\.date).max()
        )
    }
}
