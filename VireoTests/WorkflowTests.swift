import XCTest
@testable import Vireo

/// Workflow model: tolerant decode (the NotificationPipeline contract),
/// unknown-type parking, round-trips, and the plain-English summary.
final class WorkflowTests: XCTestCase {

    func test_minimalJSON_decodesWithDefaults() throws {
        let json = #"{"name": "School mail", "condition": "from:*@school.org"}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        XCTAssertEqual(wf.name, "School mail")
        XCTAssertEqual(wf.condition, "from:*@school.org")
        XCTAssertFalse(wf.enabled, "a missing enabled key must NEVER silently enable automation")
        XCTAssertEqual(wf.source, .user)
        XCTAssertFalse(wf.pendingReview)
        XCTAssertEqual(wf.trigger, .messageReceived)
        XCTAssertFalse(wf.stopProcessing)
        XCTAssertTrue(wf.actions.isEmpty)
        XCTAssertFalse(wf.needsNewerVireo)
    }

    func test_fullDefinition_roundTrips() throws {
        let wf = Workflow(name: "Kids' school mail", enabled: true, source: .mcp,
                          pendingReview: true, condition: "from:*@lakecountryschool.org",
                          stopProcessing: true,
                          actions: [
                              .move(folder: "School"),
                              .webhook(url: "https://hooks.slack.com/services/X",
                                       method: "POST", body: "School mail: {{subject}} — {{from}}",
                                       headers: ["X-Custom": "1"]),
                              .markRead,
                              .tag(add: ["school"], remove: ["inbox"], freeform: false),
                              .notify(priority: .timeSensitive, body: nil, sound: true),
                              .setReminder(after: "2h", at: nil),
                          ])
        let data = try JSONEncoder().encode(wf)
        let back = try JSONDecoder().decode(Workflow.self, from: data)
        XCTAssertEqual(back, wf)
    }

    func test_unknownActionType_decodesAsUnknown_andParksTheWorkflow() throws {
        let json = #"{"name": "Future", "condition": "is:unread", "actions": [{"type": "llmSummarize"}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        guard case let .unknown(type, raw) = wf.actions.first else {
            return XCTFail("expected an unknown action, got \(wf.actions)")
        }
        XCTAssertEqual(type, "llmSummarize")
        XCTAssertNotNil(raw, "the original object is kept so re-encoding is lossless")
        XCTAssertTrue(wf.needsNewerVireo, "unknown actions park the workflow, never fail the config")
    }

    /// The preservation mechanism used to destroy what it preserved: `.unknown`
    /// carried only `type`, so an older build re-encoding a NEWER config
    /// silently dropped every other key — degrading the config once per
    /// round-trip. 0.0.74's parameterised actions are the first to trip it in
    /// practice (addToFolder/removeFromFolder carry `label`), so it is fixed here.
    func test_unknownAction_reEncodesEveryParameter() throws {
        // A type from some hypothetical LATER Vireo, with parameters this
        // build has no concept of.
        let json = #"{"name": "Future", "condition": "is:unread", "actions": [{"type": "teleport", "destination": "mars", "warp": 9}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        let encoded = try JSONEncoder().encode(wf.actions)
        let back = try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]]
        XCTAssertEqual(back?.first?["type"] as? String, "teleport")
        XCTAssertEqual(back?.first?["destination"] as? String, "mars")
        XCTAssertEqual(back?.first?["warp"] as? Int, 9,
                       "a whole number must not come back as 9.0 either")
    }

    // MARK: - Label actions (0.0.74)

    func test_folderActions_roundTripThroughJSON() throws {
        let json = #"{"name": "Filing", "condition": "is:unread", "actions": [{"type": "addToFolder", "label": "Work/Clients"}, {"type": "removeFromFolder", "label": "Later"}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        XCTAssertEqual(wf.actions, [.addToFolder(label: "Work/Clients"), .removeFromFolder(label: "Later")])
        XCTAssertFalse(wf.needsNewerVireo)

        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back.actions, wf.actions)
    }

    func test_folderActions_summariesReadAsEnglish() {
        XCTAssertEqual(WorkflowAction.addToFolder(label: "School").summary, "add to School")
        XCTAssertEqual(WorkflowAction.removeFromFolder(label: "Later").summary, "remove from Later")
    }

    func test_folderActions_alwaysEncodeTheirTarget() throws {
        // `label` is required, like move's `folder` — the sparse-encode rule is
        // about OPTIONAL keys, and an action with no target is meaningless.
        let encoded = try JSONEncoder().encode([WorkflowAction.addToFolder(label: "")])
        let back = try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]]
        XCTAssertNotNil(back?.first?["label"])
    }

    /// Labels get the same model-routing rule as a move, with NO freeform
    /// escape hatch: a stray tag is recoverable, but a hallucinated label
    /// either conjures a folder server-side or resolves to a real one and
    /// expunges a copy of the message.
    func test_routingGuard_coversBothLabelActions() {
        let freeText = WorkflowAction.llm(prompt: "which?", fields: [], output: "llm",
                                          gate: nil, model: "", scope: .message)
        XCTAssertNotNil(WorkflowLLM.routingProblem(
            actions: [freeText, .addToFolder(label: "{{llm}}")]))
        XCTAssertNotNil(WorkflowLLM.routingProblem(
            actions: [freeText, .removeFromFolder(label: "{{llm}}")]))

        // A CHOICE field is allowed — the model picks from a fixed list.
        let choice = WorkflowAction.llm(
            prompt: "which?",
            fields: [WorkflowLLMField(name: "cat", instruction: "pick", oneOf: ["Work", "Home"])],
            output: "llm", gate: nil, model: "", scope: .message)
        XCTAssertNil(WorkflowLLM.routingProblem(
            actions: [choice, .addToFolder(label: "{{llm.cat}}")]))
    }

    /// Auto-create policy: a STATIC author-written name may create at any
    /// depth (the user typed it); a TEMPLATED one only at top level, so a
    /// hallucinated "Q3/Clients/Acme" can't conjure a folder tree.
    func test_autoCreatePolicy_truthTable() {
        XCTAssertTrue(WorkflowFolderPolicy.autoCreateAllowed(name: "Work", wasTemplated: false))
        XCTAssertTrue(WorkflowFolderPolicy.autoCreateAllowed(name: "Work/Clients", wasTemplated: false))
        XCTAssertTrue(WorkflowFolderPolicy.autoCreateAllowed(name: "Work", wasTemplated: true))
        XCTAssertFalse(WorkflowFolderPolicy.autoCreateAllowed(name: "Work/Clients", wasTemplated: true))
        XCTAssertFalse(WorkflowFolderPolicy.autoCreateAllowed(name: "", wasTemplated: false))
        XCTAssertFalse(WorkflowFolderPolicy.autoCreateAllowed(name: "../escape", wasTemplated: false))
    }

    /// Receipts have to say WHICH rule stopped it, or the author can't tell a
    /// typo from a policy refusal.
    func test_autoCreateRefusal_namesTheRule() {
        XCTAssertTrue(WorkflowFolderPolicy.refusal(verb: "move", name: "A/B", wasTemplated: true)
            .contains("won't create the nested folder"))
        XCTAssertTrue(WorkflowFolderPolicy.refusal(verb: "move", name: "//", wasTemplated: false)
            .contains("isn't a usable folder name"))
        XCTAssertTrue(WorkflowFolderPolicy.refusal(verb: "addToFolder", name: "Work", wasTemplated: false)
            .contains("couldn't find or create"))
    }

    func test_messageSentTrigger_decodes_roundTrips_andRuns() throws {
        let json = #"{"name": "Client follow-up", "trigger": "messageSent", "condition": "to:client@example.com", "actions": [{"type": "setReminder", "after": "4d"}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        XCTAssertEqual(wf.trigger, .messageSent)
        XCTAssertFalse(wf.needsNewerVireo, "messageSent is a KNOWN trigger now — never parked")
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back.trigger, .messageSent)
        XCTAssertEqual(back, wf)
    }

    func test_missingTrigger_tolerantlyDefaultsToMessageReceived() throws {
        // Old configs (pre-0.0.38) carry no trigger key at all.
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(
            #"{"name": "Legacy", "condition": "is:unread"}"#.utf8))
        XCTAssertEqual(wf.trigger, .messageReceived)
    }

    func test_unknownTrigger_parksTheWorkflow_andRoundTripsRaw() throws {
        let json = #"{"name": "Later", "trigger": "moonPhase", "condition": "is:newsletter", "actions": [{"type": "archive"}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        XCTAssertEqual(wf.trigger, .unknown("moonPhase"))
        XCTAssertTrue(wf.needsNewerVireo)
        // A newer Vireo's trigger survives an open/save cycle in this one.
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back.trigger, .unknown("moonPhase"))
    }

    func test_reminderFiredTrigger_decodes_roundTrips_andIsKnown() throws {
        let json = #"{"name": "Client escalation", "trigger": "reminderFired", "condition": "from:*@client.example.com", "actions": [{"type": "webhook", "url": "https://hooks.slack.com/services/X", "method": "POST"}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        XCTAssertEqual(wf.trigger, .reminderFired)
        XCTAssertFalse(wf.needsNewerVireo, "reminderFired is a KNOWN trigger now — never parked")
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back.trigger, .reminderFired)
        XCTAssertEqual(back, wf)
    }

    func test_scheduledTrigger_decodes_roundTrips_andIsKnown() throws {
        let json = #"{"name": "Nightly sweep", "trigger": "scheduled", "schedule": {"kind": "daily", "at": "02:30"}, "condition": "is:newsletter is:read date:..7d", "actions": [{"type": "archive"}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        XCTAssertEqual(wf.trigger, .scheduled)
        XCTAssertEqual(wf.schedule, .daily(at: "02:30"))
        XCTAssertFalse(wf.needsNewerVireo, "scheduled is a KNOWN trigger now — never parked")
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back, wf)
    }

    func test_scheduledTrigger_missingSchedule_fallsBackDeterministically() throws {
        // A hand-written config (or an LLM omitting the key) still behaves —
        // the fallback time, never a parked workflow, never a random one.
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(
            #"{"name": "Digest", "trigger": "scheduled", "condition": "is:unread is:newsletter", "actions": [{"type": "notify"}]}"#.utf8))
        XCTAssertNil(wf.schedule)
        XCTAssertEqual(wf.effectiveSchedule, WorkflowSchedule.fallback)
        XCTAssertFalse(wf.needsNewerVireo)
    }

    func test_schedule_missingKind_meansDaily() throws {
        // LLM-friendliness: {"at": "17:00"} does the obvious thing.
        let schedule = try JSONDecoder().decode(WorkflowSchedule.self, from: Data(
            #"{"at": "17:00"}"#.utf8))
        XCTAssertEqual(schedule, .daily(at: "17:00"))
    }

    func test_unknownScheduleShape_parksTheWorkflow_andRoundTripsKind() throws {
        // A newer Vireo's weekly/cron shape must park, not silently run daily.
        let json = #"{"name": "Weekly", "trigger": "scheduled", "schedule": {"kind": "weekly", "at": "09:00"}, "condition": "is:unread", "actions": [{"type": "archive"}]}"#
        let wf = try JSONDecoder().decode(Workflow.self, from: Data(json.utf8))
        XCTAssertEqual(wf.schedule, .unknown(kind: "weekly"))
        XCTAssertTrue(wf.needsNewerVireo)
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back.schedule, .unknown(kind: "weekly"), "the kind survives an open/save cycle")
    }

    func test_nonScheduledWorkflow_omitsScheduleKey() throws {
        let wf = Workflow(name: "w", condition: "is:unread", actions: [.archive])
        let text = String(decoding: try JSONEncoder().encode(wf), as: UTF8.self)
        XCTAssertFalse(text.contains("schedule"), "no stray key on arrival-triggered workflows")
    }

    func test_actionEncoding_usesHumanReadableTypeStrings() throws {
        let data = try JSONEncoder().encode([WorkflowAction.move(folder: "School")])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains(#""type":"move""#))
        XCTAssertTrue(text.contains(#""folder":"School""#), "human-readable folder names, not UUIDs")
    }

    func test_webhookHosts_collectsDistinctHosts() {
        let wf = Workflow(name: "w", condition: "is:unread", actions: [
            .webhook(url: "https://hooks.slack.com/a", method: "POST", body: nil, headers: nil),
            .webhook(url: "https://hooks.slack.com/b", method: "POST", body: nil, headers: nil),
            .webhook(url: "https://ha.example.net/api", method: "POST", body: nil, headers: nil),
        ])
        XCTAssertEqual(wf.webhookHosts, ["hooks.slack.com", "ha.example.net"])
    }

    func test_summary_isPlainEnglish() {
        let wf = Workflow(name: "School", condition: "from:*@school.org",
                          actions: [.move(folder: "School"), .markRead])
        XCTAssertEqual(wf.summary, "When mail matching “from:*@school.org” arrives → move to School, mark read")
    }

    func test_summary_messageSent_readsAsSending() {
        let wf = Workflow(name: "Follow up", trigger: .messageSent,
                          condition: "to:client@example.com",
                          actions: [.setReminder(after: "4d", at: nil)])
        XCTAssertEqual(wf.summary, "When you send mail matching “to:client@example.com” → remind after 4d")
    }

    func test_summary_scheduled_readsAsDailyTime() {
        let wf = Workflow(name: "Digest", trigger: .scheduled,
                          schedule: .daily(at: "17:00"),
                          condition: "is:unread is:newsletter",
                          actions: [.notify(priority: .standard, body: nil, sound: true)])
        XCTAssertEqual(wf.summary, "Every day at 17:00, for mail matching “is:unread is:newsletter” → notify")
    }

    func test_summary_reminderFired_readsAsWakeEscalation() {
        let wf = Workflow(name: "Client escalation", trigger: .reminderFired,
                          condition: "from:*@client.example.com",
                          actions: [.webhook(url: "https://hooks.slack.com/x", method: "POST",
                                             body: nil, headers: nil)])
        XCTAssertEqual(wf.summary,
                       "When a reminder or snooze wakes on mail matching “from:*@client.example.com” → webhook hooks.slack.com")
    }

    func test_structuredDefinition_roundTrips_andStaysOptional() throws {
        // Chips + text + groupOps ride along (the SavedSearch model) …
        let wf = Workflow(name: "School", condition: "from:*@school.org and tag:unread",
                          chips: [SearchChip(field: "from", value: "*@school.org")],
                          text: "is:unread", groupOps: ["from": "or"],
                          actions: [.archive])
        let back = try JSONDecoder().decode(Workflow.self, from: try JSONEncoder().encode(wf))
        XCTAssertEqual(back, wf)
        // … and their absence decodes to empty (raw-condition workflows from
        // MCP/JSON stay exactly as they were).
        let raw = try JSONDecoder().decode(Workflow.self, from: Data(
            #"{"name": "Raw", "condition": "is:unread"}"#.utf8))
        XCTAssertTrue(raw.chips.isEmpty)
        XCTAssertTrue(raw.text.isEmpty)
        XCTAssertTrue(raw.groupOps.isEmpty)
    }

    // MARK: - Config embedding

    func test_configWithoutWorkflowsKey_stillLoads() throws {
        let cfg = try ConfigFile.parse(#"{"servers": [], "accounts": []}"#)
        XCTAssertTrue(cfg.workflows.isEmpty)
        XCTAssertTrue(cfg.authorizedWebhookHosts.isEmpty)
    }

    func test_configRoundTrip_keepsWorkflowsAndWebhookHosts() throws {
        var cfg = MailConfig(servers: [], accounts: [])
        cfg.workflows = [Workflow(name: "w", condition: "is:unread", actions: [.archive])]
        cfg.authorizedWebhookHosts = ["hooks.slack.com"]
        let back = try ConfigFile.parse(ConfigFile.jsonString(cfg))
        XCTAssertEqual(back.workflows, cfg.workflows)
        XCTAssertEqual(back.authorizedWebhookHosts, ["hooks.slack.com"])
    }

    func test_configWithOneBadWorkflowAction_doesNotEatTheConfig() throws {
        let json = """
        {"servers": [], "accounts": [], "workflows": [
            {"name": "ok", "condition": "is:unread", "actions": [{"type": "archive"}]},
            {"name": "future", "condition": "is:unread", "actions": [{"type": "teleport"}]}
        ]}
        """
        let cfg = try ConfigFile.parse(json)
        XCTAssertEqual(cfg.workflows.count, 2)
        XCTAssertFalse(cfg.workflows[0].needsNewerVireo)
        XCTAssertTrue(cfg.workflows[1].needsNewerVireo)
    }

}

/// The trigger dispatch seam (pure): which slice of the store each trigger
/// sees. `messageSent` = the user's own sent copies (sent-role folders);
/// `messageReceived` = everything else. The scopes PARTITION arrivals — the
/// cross-trigger half of at-most-once (the per-workflow seen-watermark, tested
/// in WorkflowStoreTests, is the other half). RULED 2026-07-12: every
/// automatic trigger's slice also excludes DRAFTS (`and not tag:draft`) — a
/// draft autosave must never fire a workflow (templating `{{body}}` from a
/// half-written draft into a webhook was the hole); manual "Run Workflow ▸"
/// is exempt (the user's selection is the authority — see the exemption test).
final class WorkflowTriggerScopeTests: XCTestCase {
    private let sent = #"folder:"acct/Sent" or folder:"acct/[Gmail]/Sent Mail""#

    func test_messageSent_scopesToSentFolders_draftsExcluded() {
        let selector = AppState.workflowScopedSelector(compiledCondition: "to:client@example.com",
                                                       trigger: .messageSent, sentClause: sent)
        XCTAssertEqual(selector, "(to:client@example.com) and (\(sent)) and not tag:draft",
                       "belt and suspenders — sent-role folders shouldn't hold drafts, but the slice refuses them anyway")
    }

    func test_messageReceived_excludesSentFoldersAndDrafts() {
        let selector = AppState.workflowScopedSelector(compiledCondition: "from:kess@example.com",
                                                       trigger: .messageReceived, sentClause: sent)
        XCTAssertEqual(selector, "(from:kess@example.com) and not (\(sent)) and not tag:draft",
                       "a received workflow must never fire on the user's own sent copies or drafts")
    }

    func test_scopes_partitionTheStore() {
        // Same condition, both triggers: one selector demands the sent slice,
        // the other negates exactly that slice — no message satisfies both, so
        // a message can never double-fire across the two trigger kinds.
        let received = AppState.workflowScopedSelector(compiledCondition: "q",
                                                       trigger: .messageReceived, sentClause: sent)
        let sentSel = AppState.workflowScopedSelector(compiledCondition: "q",
                                                      trigger: .messageSent, sentClause: sent)
        XCTAssertEqual(received, "(q) and not (\(sent)) and not tag:draft")
        XCTAssertEqual(sentSel, "(q) and (\(sent)) and not tag:draft")
    }

    func test_noSentFolderYet_sentMatchesNothing_receivedUnscoped() {
        // Before any sent folder has synced, no sent copies exist: a sent
        // workflow must fire on NOTHING (never fall back to the whole store),
        // and a received workflow sees the store as before (minus drafts).
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: "q",
                                                       trigger: .messageSent, sentClause: ""),
                       AppState.workflowMatchNothing)
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: "q",
                                                       trigger: .messageReceived, sentClause: ""),
                       "(q) and not tag:draft")
    }

    func test_scheduled_seesTheFullStore_exceptDrafts() {
        // A scheduled evaluation re-asks the CONDITION over the whole store —
        // no arrival scoping (a retention sweep's whole point is matching mail
        // that arrived long ago); the condition carries its own constraints.
        // Drafts are still out: a sweep spamming/moving a draft is as wrong as
        // an arrival firing on one (ruled 2026-07-12).
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: "is:unread is:newsletter",
                                                       trigger: .scheduled, sentClause: sent),
                       "(is:unread is:newsletter) and not tag:draft")
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: "q",
                                                       trigger: .scheduled, sentClause: ""),
                       "(q) and not tag:draft",
                       "no sent folder yet changes nothing — the scope never involved it")
    }

    func test_unknownTrigger_matchesNothing() {
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: "q",
                                                       trigger: .unknown("moonPhase"), sentClause: sent),
                       AppState.workflowMatchNothing,
                       "parked upstream by needsNewerVireo; the selector fails closed too")
    }

    func test_reminderFired_seesTheFullStore_exceptDrafts() {
        // Like `scheduled`: no arrival scoping here — reminderFired's actual
        // selectivity comes from WHERE this selector is used
        // (WorkflowReminderTrigger.swift ANDs it with one fired message's id).
        // The preview pane / MCP test_workflow, with no single message to
        // scope to, evaluate this unscoped form as a store-wide sanity check.
        // Drafts are still out — a reminder wake on a draft's thread must not
        // let a workflow act on the draft (ruled 2026-07-12).
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: "from:*@client.example.com",
                                                       trigger: .reminderFired, sentClause: sent),
                       "(from:*@client.example.com) and not tag:draft")
        XCTAssertEqual(AppState.workflowScopedSelector(compiledCondition: "q",
                                                       trigger: .reminderFired, sentClause: ""),
                       "(q) and not tag:draft",
                       "no sent folder yet changes nothing — the scope never involved it")
    }

    func test_everyAutomaticTriggerSlice_excludesDrafts() {
        // The ruling as a table: every trigger that ever EVALUATES a selector
        // refuses drafts (unknown never evaluates one — it matches nothing).
        // A sixth trigger added to the enum must consciously join this table.
        let evaluating: [WorkflowTrigger] = [.messageReceived, .messageSent,
                                             .scheduled, .reminderFired]
        for trigger in evaluating {
            let selector = AppState.workflowScopedSelector(compiledCondition: "q",
                                                           trigger: trigger, sentClause: sent)
            XCTAssertTrue(selector.hasSuffix(" and not tag:draft"),
                          "\(trigger.rawValue): a draft autosave must never fire a workflow")
        }
    }

    func test_manualRunSelection_isExemptFromTheDraftExclusion() {
        // Manual "Run Workflow ▸" never rides workflowScopedSelector — the
        // selection IS the scope (WORKFLOWS.md §3 manual), and the user's
        // click is the authority, consistent with its condition-skip
        // semantics. So its selector carries NO draft clause (a lone-draft
        // selection already gets the collapsed menu upstream).
        XCTAssertEqual(AppState.manualRunSelector(threadIDs: ["t1", "t2"]),
                       "(thread:t1 or thread:t2)")
    }

    func test_isIndexDriven_marksTheArrivalTriggers() {
        XCTAssertTrue(WorkflowTrigger.messageReceived.isIndexDriven)
        XCTAssertTrue(WorkflowTrigger.messageSent.isIndexDriven)
        XCTAssertFalse(WorkflowTrigger.scheduled.isIndexDriven,
                       "scheduled wakes on the engine timer, never the index tick")
        XCTAssertFalse(WorkflowTrigger.reminderFired.isIndexDriven,
                       "reminderFired wakes on the reminder store, never the index tick")
        XCTAssertFalse(WorkflowTrigger.unknown("moonPhase").isIndexDriven,
                       "future triggers get their own wake sources, never the index tick")
    }
}

/// The trash/spam folder guard's pure decision seam (RULED 2026-08-01, after
/// a retroactive `from:*chewy*` apply resurrected never-read mail out of
/// Trash): workflows never act on mail LIVING in a trash-/junk-role folder
/// unless the condition explicitly opts in. Folder-level, because externally
/// deleted mail (moved by another client/server rule) carries no `deleted`
/// tag — the tag exclusions can never catch it.
final class WorkflowTrashSpamGuardTests: XCTestCase {
    private let trash = ["acct/Trash", "gmail/[Gmail]/Trash"]
    private let junk = ["acct/Spam"]

    func test_defaultCondition_getsTheFolderExclusion() {
        XCTAssertEqual(
            AppState.trashSpamExclusion(condition: "from:*chewy*", trashPaths: trash, junkPaths: junk),
            "not (folder:\"acct/Trash\" or folder:\"gmail/[Gmail]/Trash\" or folder:\"acct/Spam\")")
    }

    func test_sentPaths_areNotPartOfTheGuard() {
        // The guard takes ONLY trash+junk — messageSent's slice lives in
        // sent-role folders, which must stay matchable (unlike the nest
        // guard, which excludes sent too).
        let clause = AppState.trashSpamExclusion(condition: "q", trashPaths: trash, junkPaths: junk)
        XCTAssertFalse(clause?.contains("Sent") ?? true)
    }

    func test_conditionNamingAFolderOrPath_optsOut() {
        XCTAssertNil(AppState.trashSpamExclusion(condition: "folder:\"acct/Trash\"",
                                                 trashPaths: trash, junkPaths: junk))
        XCTAssertNil(AppState.trashSpamExclusion(condition: "path:acct/Archive/**",
                                                 trashPaths: trash, junkPaths: junk))
    }

    func test_inTrashInSpamInJunk_optOut() {
        for term in ["in:trash", "in:spam", "in:junk"] {
            XCTAssertNil(AppState.trashSpamExclusion(condition: "is:unread \(term)",
                                                     trashPaths: trash, junkPaths: junk),
                         "\(term) is the workflow specifically stating it wants that mail")
        }
    }

    func test_withTrashWithSpamWithJunk_optOut() {
        for term in ["with:trash", "with:spam", "with:junk"] {
            XCTAssertNil(AppState.trashSpamExclusion(condition: "from:boss@x.com \(term)",
                                                     trashPaths: trash, junkPaths: junk),
                         "the reveal-only terms are explicit opt-ins too")
        }
    }

    func test_optOutDetection_isCaseInsensitive() {
        XCTAssertNil(AppState.trashSpamExclusion(condition: "IN:TRASH",
                                                 trashPaths: trash, junkPaths: junk))
        XCTAssertNil(AppState.trashSpamExclusion(condition: "From:x With:Spam",
                                                 trashPaths: trash, junkPaths: junk))
    }

    func test_noTrashOrJunkFoldersKnown_noClause() {
        XCTAssertNil(AppState.trashSpamExclusion(condition: "q", trashPaths: [], junkPaths: []))
    }

    func test_taggyLookalikes_doNotOptOut() {
        // `in:snoozed` / `with:attachment` are ordinary tag sugar — they name
        // no trash/spam place, so the guard still applies.
        XCTAssertNotNil(AppState.trashSpamExclusion(condition: "in:snoozed with:attachment",
                                                    trashPaths: trash, junkPaths: junk))
    }
}

/// Template rendering + the reminder-time parser (pure helpers).
final class WorkflowTemplateTests: XCTestCase {

    func test_render_substitutesAllVariables() {
        let ctx = WorkflowTemplate.Context(subject: "Field trip", from: "Lake Country School",
                                           fromAddress: "news@school.org", to: "matt@mattblum.com",
                                           date: "2026-07-08",
                                           messageID: "abc@school", snippet: "Dear parents…")
        let out = WorkflowTemplate.render(
            "{{subject}} | {{from}} | {{fromAddress}} | {{to}} | {{date}} | {{messageID}} | {{snippet}}",
            context: ctx)
        XCTAssertEqual(out, "Field trip | Lake Country School | news@school.org | matt@mattblum.com | 2026-07-08 | abc@school | Dear parents…")
    }

    func test_render_acceptsAliases_doubleBracesOnly() {
        let ctx = WorkflowTemplate.Context(subject: "Groceries?", from: "Kess",
                                           to: "matt@mattblum.com")
        XCTAssertEqual(WorkflowTemplate.render("From Kess: {{subject}}", context: ctx),
                       "From Kess: Groceries?")
        XCTAssertEqual(WorkflowTemplate.render("New email from {{sender}} to {{recipient}}", context: ctx),
                       "New email from Kess to matt@mattblum.com")
        XCTAssertEqual(WorkflowTemplate.render("New email from {{from}} to {{to}}", context: ctx),
                       "New email from Kess to matt@mattblum.com")
        // Single braces stay LITERAL (ruled 2026-07-08): a JSON webhook body
        // like {"subject": "{{subject}}"} must keep its own braces untouched.
        XCTAssertEqual(WorkflowTemplate.render(#"{"s": "{{subject}}", "keep": "{subject}"}"#, context: ctx),
                       #"{"s": "Groceries?", "keep": "{subject}"}"#)
    }

    func test_render_fallbackChains_pickFirstNonEmpty() {
        let with = WorkflowTemplate.Context(subject: "Field trip", snippet: "Dear parents…",
                                            summary: "School field trip Friday; forms due Wed")
        let without = WorkflowTemplate.Context(subject: "Field trip", snippet: "Dear parents…")
        XCTAssertEqual(WorkflowTemplate.render("{{summary|subject}}", context: with),
                       "School field trip Friday; forms due Wed")
        XCTAssertEqual(WorkflowTemplate.render("{{summary|subject}}", context: without),
                       "Field trip", "empty summary falls through the chain")
        XCTAssertEqual(WorkflowTemplate.render("{{ summary | snippet }}", context: without),
                       "Dear parents…", "whitespace tolerated around chain parts")
        XCTAssertEqual(WorkflowTemplate.render("{{summary||subject}}", context: without),
                       "Field trip", "|| works too — reads as “or else”")
        XCTAssertEqual(WorkflowTemplate.render("{{summary||subject}}", context: with),
                       "School field trip Friday; forms due Wed")
        XCTAssertEqual(WorkflowTemplate.render("{{summary}}", context: without),
                       "", "bare summary with no value renders empty — chains are the explicit fallback")
        XCTAssertEqual(WorkflowTemplate.render("{{summary|nope}}", context: with),
                       "{{summary|nope}}", "an unknown name anywhere leaves the whole token literal")
    }

    func test_render_jsonEscaping_keepsPayloadValid() throws {
        let ctx = WorkflowTemplate.Context(
            subject: #"Re: "urgent" — line one"# + "\nline two\ttabbed \\ backslash",
            body: "Dear parents,\n\"Field trip\" forms…")
        let template = #"{"subject": "{{subject}}", "body": "{{body}}"}"#
        let rendered = WorkflowTemplate.render(template, context: ctx, escaping: .json)
        // The proof is parseability: the rendered payload must be valid JSON
        // and round-trip the original values exactly.
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: String])
        XCTAssertEqual(obj["subject"], ctx.subject)
        XCTAssertEqual(obj["body"], ctx.body)
        // No escaping mode leaves values raw (notify banners, text payloads).
        XCTAssertTrue(WorkflowTemplate.render("{{subject}}", context: ctx).contains("\"urgent\""))
    }

    func test_bodyText_stripsAndCaps_preservingNewlines() {
        let long = "line one\nline two\n" + String(repeating: "x", count: 9000)
        let out = WorkflowTemplate.bodyText(body: long, isHTML: false)
        XCTAssertTrue(out.hasPrefix("line one\nline two\n"), "newlines survive — LLM prompts want structure")
        XCTAssertTrue(out.hasSuffix("[… truncated]"))
        XCTAssertLessThan(out.count, 8100)
    }

    func test_references_seesNamesInsideChains() {
        XCTAssertTrue(WorkflowTemplate.references("x {{summary|snippet}} y", anyOf: ["summary"]))
        XCTAssertTrue(WorkflowTemplate.references("x {{summary|snippet}} y", anyOf: ["snippet"]))
        XCTAssertFalse(WorkflowTemplate.references("x {{subject}} y", anyOf: ["summary"]))
        XCTAssertFalse(WorkflowTemplate.references("x {summary} y", anyOf: ["summary"]),
                       "single braces are literal, not a reference")
    }

    func test_usesRecipient_detectsAliases() {
        func workflow(body: String) -> Workflow {
            Workflow(name: "w", condition: "q",
                     actions: [.notify(priority: .standard, body: body, sound: true)])
        }
        XCTAssertTrue(WorkflowTemplate.usesRecipient(workflow(body: "to {{to}}")))
        XCTAssertTrue(WorkflowTemplate.usesRecipient(workflow(body: "to {{ recipient }}")))
        XCTAssertFalse(WorkflowTemplate.usesRecipient(workflow(body: "just {{subject}} or {to}")))
    }

    func test_render_toleratesWhitespaceInBraces_andDollarSigns() {
        let ctx = WorkflowTemplate.Context(subject: "Refund: $50")
        XCTAssertEqual(WorkflowTemplate.render("Re: {{ subject }}", context: ctx), "Re: Refund: $50")
    }

    func test_render_leavesUnknownVariablesAlone() {
        let out = WorkflowTemplate.render("{{subject}} {{nope}}",
                                          context: .init(subject: "Hi"))
        XCTAssertEqual(out, "Hi {{nope}}")
    }

    func test_usesSnippet_detection() {
        let with = Workflow(name: "w", condition: "q", actions: [
            .webhook(url: "https://x.y/z", method: "POST", body: "{{ snippet }}", headers: nil)])
        let without = Workflow(name: "w", condition: "q", actions: [
            .notify(priority: .standard, body: "{{subject}}", sound: true)])
        XCTAssertTrue(WorkflowTemplate.usesSnippet(with))
        XCTAssertFalse(WorkflowTemplate.usesSnippet(without))
    }

    func test_snippet_collapsesWhitespace_andCaps() {
        let body = "Line one\n\n   Line   two\n" + String(repeating: "x", count: 400)
        let snip = WorkflowTemplate.snippet(body: body, isHTML: false)
        XCTAssertTrue(snip.hasPrefix("Line one Line two"))
        XCTAssertEqual(snip.count, 200)
    }

    // MARK: - Reminder times

    func test_fireDate_after_units() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(WorkflowReminderTime.fireDate(after: "30m", now: now),
                       now.addingTimeInterval(1800))
        XCTAssertEqual(WorkflowReminderTime.fireDate(after: "2h", now: now),
                       now.addingTimeInterval(7200))
        XCTAssertEqual(WorkflowReminderTime.fireDate(after: "1d", now: now),
                       now.addingTimeInterval(86400))
    }

    func test_fireDate_at_todayOrTomorrow() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Chicago")!
        // 09:00 → 18:00 same day.
        let morning = cal.date(from: DateComponents(year: 2026, month: 7, day: 8, hour: 9))!
        let evening = WorkflowReminderTime.fireDate(at: "18:00", now: morning, calendar: cal)!
        XCTAssertEqual(cal.component(.day, from: evening), 8)
        XCTAssertEqual(cal.component(.hour, from: evening), 18)
        // 20:00 → 18:00 TOMORROW.
        let night = cal.date(from: DateComponents(year: 2026, month: 7, day: 8, hour: 20))!
        let tomorrow = WorkflowReminderTime.fireDate(at: "18:00", now: night, calendar: cal)!
        XCTAssertEqual(cal.component(.day, from: tomorrow), 9)
    }

    func test_fireDate_invalidInputs_returnNil() {
        XCTAssertNil(WorkflowReminderTime.fireDate(after: "soon"))
        XCTAssertNil(WorkflowReminderTime.fireDate(after: "-2h"))
        XCTAssertNil(WorkflowReminderTime.fireDate(at: "25:00"))
        XCTAssertNil(WorkflowReminderTime.fireDate(at: "18"))
        XCTAssertNil(WorkflowReminderTime.fireDate())
    }
}

/// Webhook transport policy (pure parts).
final class WorkflowWebhookTests: XCTestCase {
    func test_backoff_isExponential() {
        XCTAssertEqual(WorkflowWebhook.backoff(beforeAttempt: 2), 2)
        XCTAssertEqual(WorkflowWebhook.backoff(beforeAttempt: 3), 4)
    }
}

/// The Settings editor's action drafts: every action round-trips through its
/// editable form unchanged, invalid drafts name their problem, and unknown
/// actions survive an edit session untouched.
final class WorkflowActionDraftTests: XCTestCase {

    func test_everyKnownAction_roundTripsThroughItsDraft() {
        let actions: [WorkflowAction] = [
            .move(folder: "School"),
            .archive, .trash, .markSpam, .markRead, .flag,
            .tag(add: ["school", "kids"], remove: ["inbox"], freeform: false),
            .notify(priority: .timeSensitive, body: "{{subject}}", sound: true),
            .setReminder(after: "2h", at: nil),
            .setReminder(after: nil, at: "18:00"),
            .webhook(url: "https://hooks.slack.com/x", method: "POST",
                     body: "{{from}}", headers: ["X-A": "1"]),
            .tag(add: ["{{llm.label}}"], remove: [], freeform: true),
            .llm(prompt: "From: {{from}}\n\n{{body}}",
                 fields: [WorkflowLLMField(name: "category", instruction: "kind of mail",
                                           oneOf: ["receipts", "other"]),
                          WorkflowLLMField(name: "needsReply", instruction: "reply expected?")],
                 output: "sorter", gate: "needsReply", model: "qwen2.5:7b", scope: .message),
            .llm(prompt: "Summarize:\n{{body}}", fields: [], output: "llm",
                 gate: nil, model: "", scope: .run),
        ]
        for action in actions {
            let draft = WorkflowActionDraft(action: action)
            XCTAssertNil(draft.problem, "\(action.summary) draft should be valid")
            XCTAssertEqual(draft.action, action, "\(action.summary) must round-trip")
        }
    }

    func test_llmDraft_problems_blockConversion() {
        var empty = WorkflowActionDraft(kind: .llm)
        empty.llmPrompt = "   "
        XCTAssertNotNil(empty.problem)
        XCTAssertNil(empty.action)

        var badGate = WorkflowActionDraft(kind: .llm)   // prompt prefilled by init
        badGate.llmFields = [.init(name: "supplier", instruction: "i")]
        badGate.llmGate = "vendor"   // a gate naming an undeclared field
        XCTAssertNotNil(badGate.problem, "gate must name a declared field")

        var shadow = WorkflowActionDraft(kind: .llm)
        shadow.llmOutput = "subject"
        XCTAssertNotNil(shadow.problem, "output can't shadow a built-in variable")

        var gateAtRunScope = WorkflowActionDraft(kind: .llm)
        gateAtRunScope.llmFields = [.init(name: "ok", instruction: "i")]
        gateAtRunScope.llmGate = "ok"
        gateAtRunScope.llmScope = .run
        XCTAssertNotNil(gateAtRunScope.problem)
    }

    func test_llmDraft_prefillsPromptForNewActions() {
        let draft = WorkflowActionDraft(kind: .llm)
        XCTAssertEqual(draft.llmPrompt, WorkflowActionDraft.llmPromptPrefill)
        XCTAssertNil(draft.problem, "the prefilled draft is immediately valid")
    }

    func test_llmFieldDraft_choicesParseFromCSV() {
        let field = WorkflowActionDraft.LLMFieldDraft(name: "category", instruction: "i",
                                                      choices: " receipts, travel ,, other ")
        XCTAssertEqual(field.field.oneOf, ["receipts", "travel", "other"])
        XCTAssertNil(WorkflowActionDraft.LLMFieldDraft(name: "x", instruction: "i").field.oneOf)
    }

    func test_unknownAction_passesThroughUneditable() {
        let raw = JSONValue.object(["type": .string("teleport"), "destination": .string("mars")])
        let draft = WorkflowActionDraft(action: .unknown(type: "teleport", raw: raw))
        XCTAssertEqual(draft.unknownType, "teleport")
        XCTAssertEqual(draft.action, .unknown(type: "teleport", raw: raw),
                       "the editor hands the original object back untouched")
    }

    func test_invalidDrafts_nameTheirProblem_andYieldNoAction() {
        var move = WorkflowActionDraft(kind: .move)
        move.folder = "  "
        XCTAssertNotNil(move.problem)
        XCTAssertNil(move.action)

        var tag = WorkflowActionDraft(kind: .tag)
        tag.tagAdd = ""; tag.tagRemove = " , "
        XCTAssertNotNil(tag.problem)

        var hook = WorkflowActionDraft(kind: .webhook)
        hook.url = "http://insecure.example.com"   // not HTTPS
        XCTAssertNotNil(hook.problem)

        var reminder = WorkflowActionDraft(kind: .setReminder)
        reminder.reminderMode = .after
        reminder.reminderValue = "whenever"
        XCTAssertNotNil(reminder.problem)
    }

    func test_tagDraft_splitsOnSpacesAndCommas() {
        var draft = WorkflowActionDraft(kind: .tag)
        draft.tagAdd = "school, kids important"
        XCTAssertEqual(draft.action, .tag(add: ["school", "kids", "important"], remove: [], freeform: false))
    }
}

/// Grouped undo: same-group same-kind ops merge; menu label comes from the group.
final class WorkflowUndoGroupingTests: XCTestCase {
    func test_merge_combinesIDsMovesAndUnread() {
        let gid = UUID()
        var a = UndoableOperation(id: UUID(), kind: .move,
                                  messageIDs: ["m1"],
                                  moves: [.init(accountMaildir: "acct", from: "School", to: "INBOX", messageIDs: ["m1"])],
                                  unreadMessageIDs: ["m1"], destinationName: "School",
                                  groupID: gid, groupLabel: "Workflow “School”")
        let b = UndoableOperation(id: UUID(), kind: .move,
                                  messageIDs: ["m2", "m1"],
                                  moves: [.init(accountMaildir: "acct", from: "School", to: "INBOX", messageIDs: ["m2"])],
                                  unreadMessageIDs: [], destinationName: "School",
                                  groupID: gid, groupLabel: "Workflow “School”")
        a.merge(b)
        XCTAssertEqual(a.messageIDs, ["m1", "m2"], "ids dedupe on merge")
        XCTAssertEqual(a.moves.count, 2)
        XCTAssertEqual(a.unreadMessageIDs, ["m1"])
    }

    func test_menuName_prefersGroupLabel() {
        let op = UndoableOperation(id: UUID(), kind: .trash, messageIDs: ["m"], moves: [],
                                   unreadMessageIDs: [], destinationName: nil,
                                   groupID: UUID(), groupLabel: "Workflow “School”")
        XCTAssertEqual(op.menuName, "Workflow “School”")
        let plain = UndoableOperation(id: UUID(), kind: .trash, messageIDs: ["m"], moves: [],
                                      unreadMessageIDs: [], destinationName: nil)
        XCTAssertEqual(plain.menuName, "Delete")
    }
}
