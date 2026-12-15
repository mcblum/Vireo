import SwiftUI

/// "What's New in Vireo" — shown once per version on launch (see RootView's gate)
/// and on demand from the Help menu. Leads with the running build's release, with
/// earlier releases listed below for context.
struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss

    /// Releases to show, newest first. The first entry is featured; the rest are
    /// listed compactly below under "Earlier releases".
    private var notes: [ReleaseNote] { ReleaseNotes.all }

    /// Feature the running build's release if we have notes for it; otherwise the
    /// newest release (e.g. a dev build whose version isn't in the list yet).
    private var featured: ReleaseNote? { ReleaseNotes.current ?? notes.first }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if let featured {
                        releaseBlock(featured, featured: true)
                    }
                    let earlier = notes.filter { $0.id != featured?.id }
                    if !earlier.isEmpty {
                        Text("Earlier releases")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(earlier) { releaseBlock($0, featured: false) }
                    }
                }
                .padding(.horizontal, 30)
                .padding(.vertical, 26)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(width: 480, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        VStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 30))
                .foregroundStyle(Theme.accent)
            Text("What's New in Vireo")
                .font(.system(size: 22, weight: .semibold))
            if let featured {
                Text("Version \(featured.version) · \(featured.date)")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 30).padding(.top, 28).padding(.bottom, 20)
        .frame(maxWidth: .infinity)
    }

    private func releaseBlock(_ note: ReleaseNote, featured: Bool) -> some View {
        VStack(alignment: .leading, spacing: featured ? 14 : 8) {
            if featured {
                Text(note.headline).font(.title3.weight(.semibold))
            } else {
                Text("\(note.version) — \(note.headline)")
                    .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            }
            if let repositoryURL = note.repositoryURL {
                Link("View Vireo on GitHub", destination: repositoryURL)
                    .font(featured ? .body : .callout)
            }
            VStack(alignment: .leading, spacing: featured ? 12 : 8) {
                ForEach(note.changes, id: \.self) { change in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 5))
                            .foregroundStyle(Theme.accent)
                            .padding(.top, featured ? 6 : 5)
                        Text(change)
                            .font(featured ? .body : .callout)
                            .foregroundStyle(featured ? .primary : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Continue") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
    }
}
