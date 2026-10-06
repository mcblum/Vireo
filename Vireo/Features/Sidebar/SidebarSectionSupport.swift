import SwiftUI

/// What every sidebar section struct shares (#29): the AppState it marks
/// rows against, and the drop-container highlight its header/group rows
/// ring. The helpers below were `SidebarView` methods before the sections
/// became their own views; call sites stay verbatim.
@MainActor
protocol SidebarSectionView: View {
    var state: AppState { get }
    var dropContainerActive: DropContainer? { get }
}

extension SidebarSectionView {
    /// How a DESTINATION row (mailbox, folder, nest, nest group, flock, smart
    /// mailbox, Snoozed …) is marked: `.active` when it is the selection,
    /// `.scope` when it is a collapsed parent hiding the selection, else
    /// `.inactive` (dimmed) — across every section, since exactly one
    /// destination is active app-wide.
    func destinationMarking(route: SidebarRoute, holdsSelection: Bool = false) -> SidebarRowState {
        SidebarRowState.resolve(isSelected: state.sidebarSelection == route,
                                holdsSelection: holdsSelection,
                                hasSelection: state.sidebarSelection != nil)
    }

    /// A "drop into this container" ring (group header / ACCOUNTS header).
    @ViewBuilder func containerRing(_ container: DropContainer) -> some View {
        RoundedRectangle(cornerRadius: Theme.controlRadius)
            .strokeBorder(Theme.accent, lineWidth: 2)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Theme.accent.opacity(0.12)))
            .opacity(dropContainerActive == container ? 1 : 0)
            .allowsHitTesting(false)
    }
}
