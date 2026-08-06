import Foundation

/// New-mail notifications are OFF until the user asks — the seed is inert.
///
/// This once seeded an ENABLED "New Mail" pipeline on a true first run, so a
/// fresh install notified like a stock mail client. That default is withdrawn:
/// a field report (2026-08-06) had a first-time account add fire **thousands**
/// of "new message" banners for the whole backfilled history (mail back to
/// 2021), because a new account's years of mail stream in as "arrivals" over
/// many sync ticks. The ruling is unambiguous — *never* enable new-message
/// notifications by default, even when the user has granted notification
/// permission. The user opts in explicitly: the onboarding Notifications step
/// (toggle now defaults OFF) and the Settings ▸ Notifications "Any New Mail"
/// starter are the two opt-in surfaces.
///
/// The type and its call site are kept as a deliberate, documented no-op rather
/// than deleted: `loadConfig` still uses config.json's prior existence as its
/// once-ever first-run gate (materializing the file, permanence of deletions),
/// and keeping the seam means re-introducing a *safe* seed later — should one
/// ever be wanted — is a one-line change with its tests already in place.
///
/// The backfill itself is now structurally prevented from ever bannering,
/// independent of this default: `runWorkflowsPass` adopts a backfill-sized
/// arrival window silently (WorkflowEngine, the `workflowArrivalCap` intent),
/// so even a user who deliberately enables New Mail is never stormed by an
/// account's initial download.
enum FirstRunSeed {

    /// Intentionally seeds nothing: returns the workflows unchanged. `changed`
    /// is always false, so `loadConfig` appends no rule — new-mail
    /// notifications begin OFF and stay off until the user turns them on.
    /// (Parameters retained for call-site/test stability; both are ignored.)
    static func seed(workflows: [Workflow],
                     configExisted: Bool) -> (workflows: [Workflow], changed: Bool) {
        (workflows, false)
    }
}
