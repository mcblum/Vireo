import SwiftUI

/// The update-ready pill's slot above the pinned Settings row (#29 split out
/// of `SidebarView`): the ONLY sidebar reader of `AppUpdater`, so an updater
/// publish re-renders this slot, not the whole column.
struct SidebarUpdateSlot: View {
    @EnvironmentObject var appUpdater: AppUpdater

    var body: some View {
            if let version = appUpdater.updateReady {
                UpdatePill(version: version,
                           isDownloaded: appUpdater.updateIsDownloaded,
                           install: appUpdater.installNow,
                           installOnQuit: appUpdater.installOnQuit,
                           dismiss: appUpdater.dismiss)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
    }
}

/// Sidebar update-ready pill (Claude-Desktop style): two lines — "Relaunch to
/// update" over "v. X" — with the static brand bird as its mark. The whole pill
/// is one hit target (HoverRow → hover background + hand cursor, Rule #0); click
/// installs and relaunches. A hover ✕ dismisses without relaunching. Sits
/// directly above the pinned Settings row; persists until the user acts.
private struct UpdatePill: View {
    let version: String
    /// Already downloaded and staged — the whole pill is one click that relaunches.
    /// When false the update still has to be fetched, so the pill must ASK rather
    /// than promise a relaunch it can't deliver instantly.
    let isDownloaded: Bool
    let install: () -> Void
    let installOnQuit: () -> Void
    let dismiss: () -> Void

    var body: some View {
        Group { if isDownloaded { stagedPill } else { foundPill } }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            // --smoke render probe: an update pill that never appears is THE historical
            // failure mode of the update UI (see App/Updater.swift + SmokeTest).
            .onAppear { SmokeTest.updatePillDidRender = true }
    }

    /// Downloaded: one hit target, one outcome — "Relaunch to update" is literally
    /// true here (the bits are on disk; the click just swaps and relaunches).
    private var stagedPill: some View {
        HoverRow(onTap: install) {
            HStack(spacing: 8) {
                mark
                VStack(alignment: .leading, spacing: 1) {
                    Text("Relaunch to update")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.accent)
                    Text("v. \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
        } trailing: {
            dismissButton
        }
    }

    /// Found but not downloaded: no whole-row tap (it would have to mean one of two
    /// things), so the actions are explicit pills under the title.
    private var foundPill: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                mark
                VStack(alignment: .leading, spacing: 1) {
                    Text("Update available")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.accent)
                    Text("v. \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                dismissButton
            }
            HStack(spacing: 6) {
                TextPillButton(title: "Install now", tint: Theme.accent, filled: true, action: install)
                TextPillButton(title: "On quit", tint: .secondary, action: installOnQuit)
                    .help("Download now and install the next time you quit Vireo")
            }
            .padding(.leading, 30)   // aligns under the title, past the bird mark
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var mark: some View {
        VireoBirdMark(color: Theme.accent, animated: false, perch: false)
            .frame(width: 22, height: 19)
    }

    private var dismissButton: some View {
        Button(action: dismiss) { Image(systemName: "xmark") }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss until the next update")
    }
}
