import SwiftUI

/// Custom About window: app icon, name, version, and developer credit. Opened from the
/// "About Vireo" app-menu item (which replaces the system default panel).
struct AboutView: View {
    private var versionLine: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)

            VStack(spacing: 4) {
                Text("Vireo").font(.system(size: 26, weight: .semibold))
                Text(versionLine).font(.callout).foregroundStyle(.secondary)
                // Debug builds share the installed release's bundle id and look
                // identical — this is the one glanceable "which Vireo is this?"
                // tell when a dev copy and the real install are both running.
                #if DEBUG
                Text("Development build")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.accent)
                #endif
            }

            Text("A minimalist macOS email client.")
                .font(.callout).foregroundStyle(.secondary)

            Divider().frame(width: 160)

            VStack(spacing: 3) {
                Text("Designed & built by Matt Blum").font(.callout)
                Text("© 2026 Matt Blum").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(34)
        .frame(width: 360)
        .fixedSize()
    }
}
