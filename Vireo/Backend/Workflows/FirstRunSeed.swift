import Foundation

/// The "silent by default" fix: a fresh Vireo install never posted a banner —
/// notifications only existed once the user discovered pipelines, so new-mail
/// silence read as a broken app. A TRUE first run now seeds the New Mail
/// pipeline (`NotificationPipeline.newMail`), and the onboarding Notifications
/// step is where the user gets to say no.
///
/// The gate is `configExisted` — whether config.json was on disk before this
/// load. That's the one-time flag with no extra bookkeeping: the very first
/// load writes config.json, so every later launch is an "existing install" and
/// never re-seeds. Two properties fall out for free:
///
/// - **Deleting the seeded rule is permanent.** The config file survives the
///   deletion, so no later launch can resurrect it.
/// - **Existing installs never get a surprise workflow.** Anyone with
///   accounts/workflows has a config.json by definition.
///
/// Pure (nonisolated static with test pins) — `AppState.loadConfig` applies
/// the result and its existing `!existed` save materializes it.
enum FirstRunSeed {

    /// The workflows with the New Mail pipeline appended — or unchanged when
    /// this isn't a true first run, or something already covers the preset's
    /// query (belt and suspenders for a double call in one session).
    static func seed(workflows: [Workflow],
                     configExisted: Bool) -> (workflows: [Workflow], changed: Bool) {
        guard !configExisted,
              !workflows.contains(where: {
                  NotificationPipeline(workflow: $0)?.query == NotificationPipeline.newMail.query
              })
        else { return (workflows, false) }
        // Appended like any user-created pipeline: enabled, `.pipeline`-marked
        // (so it renders in the Settings ▸ Notifications lens), and it primes
        // its watermark silently on the first engine pass — the initial
        // mailbox download never banner-storms.
        return (workflows + [Workflow(pipeline: .newMail)], true)
    }
}
