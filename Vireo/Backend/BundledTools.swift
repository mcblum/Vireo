import Foundation

/// Resolves the helper binaries (mbsync, notmuch) that ship INSIDE the app
/// bundle, so end users never `brew install` anything — they just drag
/// Vireo into /Applications.
///
/// Helpers live at Vireo.app/Contents/Helpers/, with their dylibs vendored
/// into Contents/libs/ (see Packaging/README.md). During development — running
/// from Xcode without a packaged bundle — we fall back to Homebrew paths.
enum BundledTools {
    /// Absolute path to a bundled tool, with a dev-time Homebrew fallback.
    static func path(for tool: String) -> String {
        let fm = FileManager.default
        // Bundled helper lives at Vireo.app/Contents/Helpers/<tool>. Resolve it directly
        // from the bundle URL — NOT `Bundle.main.url(subdirectory:"Helpers")`, which looks
        // under Contents/Resources/Helpers and so silently missed the real location,
        // falling back to Homebrew (present on the dev's Mac, absent on end users' — the
        // "file mbsync not found" every clean install hit).
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(tool)").path
        if fm.isExecutableFile(atPath: bundled) { return bundled }
        // Dev fallback (running from Xcode without a packaged bundle): Homebrew, then PATH.
        for p in ["/opt/homebrew/bin/\(tool)", "/usr/local/bin/\(tool)"]
        where fm.isExecutableFile(atPath: p) {
            return p
        }
        return tool   // last resort: rely on PATH (dev only)
    }

    // MARK: - App-managed config (never touches the user's ~/.mbsyncrc or
    //         global notmuch config).

    /// Test seam: the runtime sibling of the VIREO_DATA_DIR env override below,
    /// settable per-test by the integration suite (env is fixed at process
    /// launch; each test needs its own fresh root). Relocates everything under
    /// `supportDirectory` — mbsyncrc, notmuch config, tokens, CA bundle. nil in
    /// production.
    nonisolated(unsafe) static var supportDirectoryOverride: URL?

    static var supportDirectory: URL {
        if let supportDirectoryOverride {
            try? FileManager.default.createDirectory(at: supportDirectoryOverride,
                                                     withIntermediateDirectories: true)
            return supportDirectoryOverride
        }
        // Dev/QA override: relocate ALL app data (config, maildir, notmuch DB, logs,
        // verdicts) to simulate a fresh install — or run parallel test profiles —
        // without touching the real store. A $HOME override does NOT work for this:
        // .applicationSupportDirectory resolves via the user record, not the env.
        //   VIREO_DATA_DIR=~/vireo-fresh Vireo.app/Contents/MacOS/Vireo
        if let override = ProcessInfo.processInfo.environment["VIREO_DATA_DIR"],
           !override.isEmpty {
            let dir = URL(fileURLWithPath: (override as NSString).expandingTildeInPath,
                          isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        // XCTest host: the process-wide scratch profile (TestHostIsolation) —
        // what a test that cleared its override, and the host's own AppState,
        // resolve to instead of the developer's real support directory.
        if let floor = TestHostIsolation.profile?.root {
            try? FileManager.default.createDirectory(at: floor, withIntermediateDirectories: true)
            return floor
        }
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Vireo", isDirectory: true)
        // Rebrand migration (PureMail → Vireo): if the new dir doesn't exist yet but the
        // old one does, move it in place so existing installs keep their mail index,
        // config, verdict store, and cached tokens instead of starting empty. One-time —
        // once "Vireo" exists we never look at the legacy path again.
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            let legacy = base.appendingPathComponent("PureMail", isDirectory: true)
            if fm.fileExists(atPath: legacy.path) {
                try? fm.moveItem(at: legacy, to: dir)
            }
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var maildir: URL       { supportDirectory.appendingPathComponent("Mail", isDirectory: true) }
    static var mbsyncrc: URL      { supportDirectory.appendingPathComponent("mbsyncrc") }
    static var notmuchConfig: URL { supportDirectory.appendingPathComponent("notmuch-config") }
    /// CA bundle exported from the macOS trust store, for the bundled OpenSSL (mbsync).
    static var caBundle: URL      { supportDirectory.appendingPathComponent("cacert.pem") }

    /// (Re)export the system trust store to `caBundle` when it's missing or over a week
    /// old. The bundled OpenSSL's compiled-in cert path points at Homebrew (absent on
    /// end users' Macs), so without a CA file it can't verify ANY server cert — every
    /// clean install hit "unable to get local issuer certificate". Includes the standard
    /// public roots plus any admin-installed roots (private CAs) in the System keychain.
    /// Cheap to call before a sync; the freshness check short-circuits.
    static func ensureCABundle() {
        let fm = FileManager.default
        if let a = try? fm.attributesOfItem(atPath: caBundle.path),
           (a[.size] as? Int ?? 0) > 1000,
           let d = a[.modificationDate] as? Date, Date().timeIntervalSince(d) < 7 * 24 * 3600 {
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-certificate", "-a", "-p",
                       "/System/Library/Keychains/SystemRootCertificates.keychain",
                       "/Library/Keychains/System.keychain"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        let data = out.fileHandleForReading.readDataToEndOfFile()   // drains as it runs → no deadlock
        p.waitUntilExit()
        if data.count > 1000 { try? data.write(to: caBundle) }      // a real bundle is large
    }

    /// Environment to hand child processes so they read OUR config, not the
    /// user's global one.
    /// Write the config the bundled `notmuch` reads (via NOTMUCH_CONFIG in
    /// childEnvironment) if it's missing. Without it a clean install has NO notmuch
    /// config, so `notmuch new` never builds an index — mbsync downloads mail into
    /// ~/Mail but the mailbox stays empty forever ("perpetual initial sync"). Matched
    /// the dev spike's config: index root = the mbsync maildir root; new mail is tagged
    /// unread+inbox; spam/deleted are excluded from search; flags sync back.
    static func ensureNotmuchConfig() {
        let url = notmuchConfig
        guard !FileManager.default.fileExists(atPath: url.path) else {
            migrateNotmuchConfigFreshTag(at: url)
            return
        }
        let mailRoot = MbsyncConfig.maildirRoot
        try? FileManager.default.createDirectory(atPath: mailRoot, withIntermediateDirectories: true)
        let content = """
        [database]
        path=\(mailRoot)

        [new]
        tags=unread;inbox;\(NotmuchClient.freshTag);
        ignore=

        [search]
        exclude_tags=deleted;spam;

        [maildir]
        synchronize_flags=true
        """
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }

    /// 0.0.58 migration: `vireo::fresh` joins `new.tags` so genuinely-new
    /// messages are distinguishable from retagged old ones — "message
    /// received" used to mean "lastmod moved", and the v4 re-screen heal's
    /// 90k retags fired notify pipelines/nests over weeks-old mail (field
    /// find 2026-08-04). Idempotent string surgery on our own generated file.
    static func migrateNotmuchConfigFreshTag(at url: URL) {
        guard let content = try? String(contentsOf: url, encoding: .utf8),
              !content.contains(NotmuchClient.freshTag),
              content.contains("tags=unread;inbox;") else { return }
        let migrated = content.replacingOccurrences(
            of: "tags=unread;inbox;",
            with: "tags=unread;inbox;\(NotmuchClient.freshTag);")
        try? migrated.write(to: url, atomically: true, encoding: .utf8)
    }

    static var childEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["NOTMUCH_CONFIG"] = notmuchConfig.path
        // Point the bundled OpenSSL (mbsync) at our exported CA bundle so TLS cert
        // verification works on a clean Mac with no Homebrew cert store.
        if FileManager.default.fileExists(atPath: caBundle.path) {
            env["SSL_CERT_FILE"] = caBundle.path
        }
        // Our XOAUTH2 SASL plugin, so mbsync can do Gmail OAuth. The system
        // libsasl2's own plugin dir is SIP-protected, but it honors SASL_PATH.
        // Safe to set unconditionally for password accounts too: AuthMechs LOGIN
        // uses mbsync's built-in IMAP LOGIN, which never touches SASL.
        if let sasl = saslPluginDirectory {
            env["SASL_PATH"] = sasl
        }
        return env
    }

    /// Directory holding the bundled cyrus-sasl XOAUTH2 plugin (libxoauth2.2.so):
    /// inside the packaged app at Contents/libs/sasl2, or — running from Xcode —
    /// next to the app, where the post-build script compiles it (see
    /// Packaging/sasl-xoauth2/). nil when neither exists (OAuth sync unavailable).
    static var saslPluginDirectory: String? {
        let fm = FileManager.default
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/libs/sasl2").path
        if fm.fileExists(atPath: "\(bundled)/libxoauth2.2.so") { return bundled }
        let dev = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("sasl2").path
        if fm.fileExists(atPath: "\(dev)/libxoauth2.2.so") { return dev }
        return nil
    }
}
