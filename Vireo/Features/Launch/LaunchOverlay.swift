import SwiftUI

/// Full-window branded loading screen — the app icon come to life: its purple
/// gradient filling the window with the white line-art bird drawing itself on.
/// RootView overlays it from launch until `AppState.showLaunchOverlay` flips
/// (first message-list load landed, or the fallbacks in AppState fired) and
/// fades it out with an `.opacity` transition. Reusable over any full surface
/// that needs a branded wait.
struct LaunchOverlay: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ZStack {
            // The app's own surface, not the icon gradient — the splash used to
            // hard-cut from purple into the (dark or light) window, which read
            // as two different apps. Same background in, same background out.
            Color(nsColor: .windowBackgroundColor)
            VStack(spacing: 16) {
                VireoBirdMark(color: Theme.accent, weight: 0.55)
                    .frame(width: 96, height: 85)
                Text("Vireo")
                    .font(.system(size: 15, weight: .medium))
                    .tracking(4)
                    .foregroundStyle(.secondary)
            }
            // Optically centered: the wordmark below pulls the visual mass down.
            .offset(y: -8)
        }
        .ignoresSafeArea()
        // Anchor the splash's minimum on-screen time to when it's actually visible,
        // not to AppState.init — window creation eats a few hundred ms, and the
        // bird's cycle starts here, so this is what "one full draw" is measured from.
        .onAppear { state.noteLaunchOverlayVisible() }
    }
}
