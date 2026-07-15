import AppKit

/// LaunchServices' mailto: ownership — shared by Settings ▸ Appearance ▸
/// "Default app" and the onboarding Default-client step. Identity compares
/// bundle IDs, not bundle URLs: a dev build and the installed copy are the
/// same app, and the old URL comparison reported "not default" from any copy
/// that wasn't the exact registered path.
enum DefaultMailClient {
    /// The app currently registered for mailto: links (display name + bundle
    /// id); nil when LaunchServices resolves nothing.
    static var currentHandler: (name: String, bundleID: String?)? {
        guard let mailto = URL(string: "mailto:"),
              let url = NSWorkspace.shared.urlForApplication(toOpen: mailto) else { return nil }
        let bundle = Bundle(url: url)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        return (name, bundle?.bundleIdentifier)
    }

    static var isDefault: Bool {
        currentHandler?.bundleID == Bundle.main.bundleIdentifier
    }

    /// Ask macOS to make Vireo the mailto: handler. The system shows its own
    /// confirmation dialog; a decline surfaces as the thrown error.
    static func makeDefault() async throws {
        try await NSWorkspace.shared.setDefaultApplication(
            at: Bundle.main.bundleURL, toOpenURLsWithScheme: "mailto")
    }
}
