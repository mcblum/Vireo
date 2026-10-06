import Foundation
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// The MCP tool surface — what an agent can do to Vireo, defined over the same
/// seams the UI uses:
///   • search speaks the FRIENDLY search syntax (SearchQueryTranslator), never
///     raw notmuch — the agent gets `is:human` / `from:*acme.com` for free;
///   • triage verbs call AppState's own methods, so every action publishes on
///     the mailEvents bus (undo works, bogofilter trains, the assistant logs);
///   • compose only ever OPENS A DRAFT for the user to review — no tool sends.
@MainActor
enum MCPTools {

    // MARK: - Definitions (tools/list)

    /// Shared by `test_workflow` and `apply_workflow` (WORKFLOWS.md §MCP):
    /// composes with the workflow's condition via AND, so it can only narrow
    /// what a real firing would see, never widen it — the same `scope`
    /// object either tool takes, so Claude can dry-run exactly what it's
    /// about to apply.
    private static let workflowScopeSchema: [String: Any] = [
        "type": "object",
        "description": """
        Narrows the workflow's condition × trigger slice — composes AND with \
        the condition, never widens it. At least one of the three.
        """,
        "properties": [
            "max_messages": ["type": "integer",
                             "description": "cap how many matches run/are shown, newest first (hard-capped at 2000)"],
            "newer_than_days": ["type": "integer", "description": "only messages from the last N days"],
            "message_ids": ["type": "array", "items": ["type": "string"],
                            "description": "an explicit list (e.g. from test_workflow's sample) — still ANDed with the condition, so an id that no longer matches is dropped"],
        ],
    ]

    static let definitions: [[String: Any]] = [
        [
            "name": "search_mail",
            "description": """
            Search the user's mail. Uses Vireo's friendly syntax (translated to notmuch): \
            bare words prefix-match; `from:`/`to:`/`subject:`/`tag:`/`folder:` fields; \
            `*` wildcards anywhere (from:*acme.com); `-` negates; `is:unread`, `is:flagged`, \
            `is:human` (a sender the user actually corresponds with), `is:stranger` \
            (human-shaped but unknown — cold mail and junk), `is:automated`, `is:newsletter`, \
            `has:attachment`; \
            `after:`/`before:` dates (2026-01-31 or 7d); `from:(a OR b)` groups; raw notmuch \
            syntax passes through. Returns matching conversations, newest first. \
            Mail in Trash or Spam is HIDDEN from results by default — a plain query returns \
            zero of it, so don't report "no such mail" on cleanup tasks without checking. \
            `in:trash` / `in:spam` scopes to ONLY that place (the accounts' trash/junk \
            folders plus tagged mail); `with:trash` / `with:spam` keeps the normal scope \
            but INCLUDES the normally-hidden mail ("find everything from X wherever it is" \
            = `from:X with:spam with:trash`). Both also work in save_nest queries.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "the search query"],
                    "limit": ["type": "integer", "description": "max conversations to return (default 30)"],
                    "offset": ["type": "integer", "description": "pagination offset (default 0)"],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "read_thread",
            "description": "Read a full conversation. Pass a message_id from search_mail; returns every message in its thread (oldest first) with headers and plain-text bodies.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "message_id": ["type": "string", "description": "a message id from search_mail results"],
                ],
                "required": ["message_id"],
            ],
        ],
        [
            "name": "triage",
            "description": """
            File mail the way the user would: archive, trash, flag/unflag, mark read/unread, \
            mark spam/not spam, move to a folder, or apply/remove a LABEL. Acts on whole \
            conversations by default (scope "thread"); pass scope "message" to touch only the \
            given messages. All actions are undoable in Vireo (⌘Z) and train its filters, same \
            as manual triage.

            move vs add_to_folder: a move RELOCATES the mail; add_to_folder leaves it exactly \
            where it is and gives it an ADDITIONAL home, so one message can be in several \
            folders at once (this is what Gmail calls a label — over IMAP they are the same \
            thing, and Vireo treats them as folders everywhere). remove_from_folder takes it \
            out of one folder and leaves the others, and never deletes mail: if that folder \
            holds the message's only copy, the message is MOVED to the account's archive \
            instead of being expunged. Use trash if you actually mean to delete.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": ["type": "string",
                               "enum": ["archive", "trash", "flag", "unflag", "mark_read",
                                        "mark_unread", "spam", "not_spam", "move",
                                        "add_to_folder", "remove_from_folder"]],
                    "message_ids": ["type": "array", "items": ["type": "string"],
                                    "description": "message ids from search_mail/read_thread"],
                    "scope": ["type": "string", "enum": ["thread", "message"],
                              "description": "act on the whole conversation (default) or just these messages"],
                    "folder": ["type": "string",
                               "description": "for move/add_to_folder/remove_from_folder: a folder path from list_mailboxes (e.g. matt_example_com/Receipts, or a nested matt_example_com/Work/Clients)"],
                ],
                "required": ["action", "message_ids"],
            ],
        ],
        [
            "name": "list_mailboxes",
            "description": "The user's accounts (with folders and unread counts), account groups, Nests (saved searches — each with its sidebar `group` when grouped), and `nest_groups` (the sidebar Nest groups, in display order). Folder `path` values are what triage's move, add_to_folder and remove_from_folder actions take. Folders are listed FLAT in sidebar order, depth-first; `parent` names the enclosing folder and `depth` its nesting level, so \"Work/Clients\" is a sub-folder of \"Work\". A folder with `hidden: true` is unsubscribed and not shown in the sidebar. A folder with a `role` (inbox/archive/sent/drafts/trash/junk) is where mail LIVES, not a label — only role-less folders can be used with add_to_folder/remove_from_folder.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "save_nest",
            "description": """
            Pin a search to Vireo's sidebar as a Nest (saved search). Takes the same friendly \
            syntax as search_mail — including `with:spam`/`with:trash` (a nest like \
            "from:boss@x.com with:spam" surfaces an important sender's mail even when the spam \
            filter keeps eating it). Refuses an existing name unless replace=true, which updates \
            that Nest in place — same sidebar position and identity; omitted params keep their \
            current values, provided ones update (the response echoes the old query). \
            rename_to (replace only) gives the Nest a new label; icon/color/inbox_only/notify \
            set its presentation. `group` files the Nest under a sidebar Nest group (visual \
            only — the query and identity are untouched; a new name creates the group, "" moves \
            it back to the top level, omitted preserves); group_icon/group_color style that group.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "sidebar label (the handle for replace)"],
                    "query": ["type": "string", "description": "the search to save (friendly syntax)"],
                    "replace": ["type": "boolean",
                                "description": "update an existing Nest with this name in place (default false)"],
                    "rename_to": ["type": "string",
                                  "description": "with replace: the Nest's new sidebar label (refused if taken)"],
                    "icon": ["type": "string",
                             "description": "SF Symbol from Vireo's Nest icon set; \"\" clears to the default bird"],
                    "color": ["type": "string",
                              "enum": ["violet", "raspberry", "amber", "teal", "blue", "green", "orange", ""],
                              "description": "Nest palette key; \"\" clears to the default grey"],
                    "inbox_only": ["type": "boolean",
                                   "description": "narrow the Nest (list + badge) to the inbox"],
                    "notify": ["type": "boolean",
                               "description": "system banner when new mail matches"],
                    "group": ["type": "string",
                              "description": "sidebar Nest group to file this Nest under (visual only; creates the group if new; \"\" = top level; omitted preserves on replace)"],
                    "group_icon": ["type": "string",
                                   "description": "SF Symbol from Vireo's Nest icon set for the group; \"\" clears to the default"],
                    "group_color": ["type": "string",
                                    "enum": ["violet", "raspberry", "amber", "teal", "blue", "green", "orange", ""],
                                    "description": "palette key for the group; \"\" clears to the default grey"],
                ],
                "required": ["name", "query"],
            ],
        ],
        [
            "name": "delete_nest",
            "description": "Remove a Nest (saved search) from Vireo's sidebar. The mail is untouched — only the pinned search goes. Not undoable — ask the user first; requires confirm=true. The response echoes the deleted definition.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "the Nest's sidebar label (from list_mailboxes)"],
                    "confirm": ["type": "boolean"],
                ],
                "required": ["name", "confirm"],
            ],
        ],
        [
            "name": "compose_draft",
            "description": """
            Open a draft in Vireo's composer, prefilled, for the USER to review and send. This \
            tool never sends mail — sending is always a human action in the app. Pass `template` \
            (a name or id from list_templates) to insert that template through the composer's own \
            insertion path: {{embed:…}} partials expand, auto-variables (to.first/to.name/\
            my.first/my.name/date) resolve, and the template's subject/To/Cc prefill only the \
            fields left empty here. Custom {{blanks}} stay LITERAL — the user fills them in the \
            composer's footer fill bar; this tool never fills blanks and never sends.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "to": ["type": "array", "items": ["type": "string"],
                           "description": "required unless `template` is passed (a template's own To prefill fills an empty field)"],
                    "cc": ["type": "array", "items": ["type": "string"]],
                    "bcc": ["type": "array", "items": ["type": "string"]],
                    "subject": ["type": "string"],
                    "body": ["type": "string", "description": "plain-text body (not with `template` — the template is the body)"],
                    "template": ["type": "string",
                                 "description": "a template name or id (from list_templates) to insert into the fresh draft"],
                ],
            ],
        ],
        [
            "name": "list_templates",
            "description": """
            The user's compose templates (Settings ▸ Templates): id, name, folder, trigger \
            (slash-menu alias), subject, To/Cc prefill, `body` as plain text with {{embed:Name}} \
            partials already spliced in, and `fields` — the fill-in blanks exactly as the \
            composer's fill flow derives them. Token grammar (double braces): {{Name}} free \
            text, {{Name:multiline}}, {{Name:choice:A|B}}, {{Name:date:short}}, \
            {{embed:Other Template}}; an unknown type keyword is BY DESIGN just a phrase name \
            ("{{Re: the thing}}" is legal). Auto-variables — to.first, to.name, my.first, \
            my.name, date — resolve automatically at insertion and are never fill fields. \
            Also returns the template folder list.
            """,
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "upsert_template",
            "description": """
            Create or update a compose template. Create: name + body (plain text; may carry \
            {{tokens}} and {{embed:Name}} partials — list_templates documents the grammar). \
            Refuses an existing name unless replace=true (updates in place, same id), or `id` \
            targets the template directly; on update, omitted params keep their current values \
            (body included). rename_to (with replace or id) renames, refusing a taken name. \
            to/cc are address arrays that prefill EMPTY recipient fields at insertion; subject \
            fills an empty subject line (may carry {{tokens}}); folder files the template \
            (created if new, \"\" moves to top level); trigger is the slash alias. The response \
            echoes the derived fill `fields` — CHECK THEM: a typo like {{Name:choise:A|B}} \
            silently parses as a phrase name. Blanks are always filled by the USER in the \
            composer — this tool never fills anything and never sends.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "the template's name (the handle for replace)"],
                    "body": ["type": "string",
                             "description": "plain-text body; {{tokens}} and {{embed:Name}} allowed. Required when creating; omitted on update = keep"],
                    "subject": ["type": "string", "description": "subject prefill (may carry {{tokens}}); \"\" clears"],
                    "folder": ["type": "string", "description": "one-level folder (created if new); \"\" moves to top level"],
                    "trigger": ["type": "string", "description": "slash-menu alias (\"intro\" → /intro); \"\" clears"],
                    "to": ["type": "array", "items": ["type": "string"], "description": "To prefill addresses; [] clears"],
                    "cc": ["type": "array", "items": ["type": "string"], "description": "Cc prefill addresses; [] clears"],
                    "id": ["type": "string", "description": "an existing template's id (from list_templates) to update directly"],
                    "replace": ["type": "boolean",
                                "description": "update the existing template with this name in place (default false)"],
                    "rename_to": ["type": "string",
                                  "description": "with replace or id: the template's new name (refused if taken)"],
                ],
                "required": ["name"],
            ],
        ],
        [
            "name": "delete_template",
            "description": "Delete a compose template from the user's library — its stored body file goes too. Not undoable — ask the user first; requires confirm=true. The response echoes the deleted metadata and plain body text (the transcript is the undo). Pass id or name from list_templates.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the template's id (from list_templates)"],
                    "name": ["type": "string", "description": "or its name"],
                    "confirm": ["type": "boolean"],
                ],
                "required": ["confirm"],
            ],
        ],
        [
            "name": "list_workflows",
            "description": """
            The user's mail workflows (trigger → condition → actions): full definitions, \
            enabled/pending-review state, and recent firing counts. The flow: upsert_workflow \
            proposes → test_workflow previews the impact ("23 messages over the last 4 days") → \
            the user reviews and enables it (Settings ▸ Workflows, or their explicit yes in chat \
            via enable_workflow) → apply_workflow runs it retroactively over a scoped slice of \
            the existing matches, again with their go-ahead.
            """,
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "upsert_workflow",
            "description": """
            Create or update a mail workflow. `workflow` is the full definition: \
            {name, condition, actions, trigger?, schedule?, stopProcessing?, id? (update)}. The trigger is \
            "messageReceived" (default — new incoming mail), "messageSent" (the user's own sent \
            copy lands: auto-file by recipient, or setReminder for follow-up tracking), "scheduled" \
            (re-evaluate the condition daily at schedule: {"kind": "daily", "at": "17:00"} — 24-hour local \
            time; retention sweeps like "archive read newsletters older than 7d" or digests, where notify \
            posts ONE batched banner for all matches; put the constraints in the condition, e.g. \
            is:unread date:..7d — a scheduled run sees the whole store), or "reminderFired" (a reminder \
            or snooze the user already set wakes on a message matching the condition — an escalation, \
            e.g. "a reminder on mail from the client fires → also hit the webhook that pages me"; scope \
            is that one message, never a schedule or the whole store, and it can fire again if the same \
            reminder is re-snoozed and wakes again later). The condition is \
            search_mail's friendly syntax. Conditions NEVER match mail living in Trash or \
            Spam/Junk folders unless the condition explicitly opts in — by naming a folder \
            (`folder:`/`path:`), scoping with `in:trash`/`in:spam` (only that place), or \
            revealing with `with:trash`/`with:spam` (normal scope plus the normally-hidden \
            mail) — so a broad condition can never resurrect deleted or spam-filed messages. \
            Actions run in order, each \
            {"type": "move"|"archive"|"trash"|"markSpam"|"markRead"|"flag"|"tag"|"notify"|"setReminder"|"webhook"|"llm", …} \
            (move: folder; tag: add/remove arrays; notify: priority timeSensitive/standard/quiet + \
            templated body; setReminder: after "2h" or at "18:00"/"2026-07-20" (a date fires 09:00 local) \
            /ISO datetime; webhook: HTTPS url/method/body/headers, \
            templated with {{subject}} {{from}} {{fromAddress}} {{to}} {{date}} {{messageID}} {{snippet}} \
            {{summary}} (the assistant's one-liner; notify/webhook wait up to 45s for it on live arrivals) \
            and {{body}} (full plain text, capped ~8,000 chars) — {{sender}}/{{recipient}} are aliases, \
            {{summary|snippet}} chains fall back to the first non-empty value; double braces only, single \
            braces stay literal. Webhook bodies with a JSON content type (the default) get substituted \
            values JSON-escaped automatically. \
            llm: ONE call to the user's own assistant server — {"type": "llm", "prompt": templated user \
            content, "fields"?: {name: instruction | {instruction, oneOf: [allowed values]}}, "output"?: \
            binding namespace (default "llm"), "gate"?: one field name answered true/false (false/failed \
            skips the workflow's REMAINING actions — fail closed), "model"?: an installed model (same \
            server only), "scope"?: "message" (per match) or "run" (ONE digest call per scheduled run, \
            binding into the batched notify body)}. Later actions read {{llm}} / {{llm.field}} — so \
            move folders, tag names, notify/webhook bodies, and setReminder times can be model-directed. \
            HARD RULE: a move folder templated from an llm output must use a field with oneOf (the model \
            cannot invent folders); same for tag names unless that tag action sets "freeform": true. \
            Batched/scheduled runs also provide {{count}} (matches this run) and {{matches}} (their \
            subjects, capped 10). \
            The workflow is saved DISABLED and pending review — the user can enable it in Vireo's \
            Settings ▸ Workflows, or tell YOU in chat to enable it, in which case call enable_workflow \
            (confirm required) — unless it needs webhook or model consent, which only Settings can \
            grant: webhook hosts are authorized there, and llm actions run only after the user grants \
            a per-workflow daily model-call budget at enable (any upsert that adds or changes llm \
            actions clears an existing grant). Use test_workflow first to check the condition and see \
            its impact; once the workflow is enabled, apply_workflow can run it retroactively over a \
            scoped slice of the existing matches — propose → test → user enables → apply.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "workflow": ["type": "object", "description": "the full workflow definition"],
                ],
                "required": ["workflow"],
            ],
        ],
        [
            "name": "delete_workflow",
            "description": "Delete a workflow this server created (source \"mcp\"). User-created workflows refuse — the user deletes those in Settings ▸ Workflows. Not undoable, and the user may have edited the workflow since it was created — ask them first; requires confirm=true.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the workflow's id (from list_workflows)"],
                    "confirm": ["type": "boolean"],
                ],
                "required": ["id", "confirm"],
            ],
        ],
        [
            "name": "test_workflow",
            "description": """
            Dry-run a workflow — Claude's self-check loop, and the "what would be affected" step \
            of the flow (propose with upsert_workflow → test_workflow to see the impact → the user \
            enables it in Settings ▸ Workflows → apply_workflow to run it retroactively). Evaluates \
            the SAME condition × trigger slice a real firing would (workflowMatchSelector) and \
            returns: the true total match count; a compact daily histogram (count per day for the \
            last 7 days, plus everything older) so you can phrase it as "23 messages over the last 4 \
            days"; a small sample of matches (date, from, subject — no bodies); and the workflow's \
            action plan (static summary lines, e.g. "move to {{llm.folder}}" — a templated value \
            stays a literal template here; llm outputs are NEVER simulated, same as the Settings \
            preview pane). Pass either an existing workflow's id, or an inline {condition, actions, \
            name?} definition to check a condition before upsert_workflow. Optionally narrow with a \
            `scope` — the same object apply_workflow takes — to dry-run exactly the slice you're \
            about to apply. Zero side effects: no tags, no seen-ring, no llm calls, no receipts. \
            Works on enabled AND disabled workflows — it's read-only.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "an existing workflow's id"],
                    "workflow": ["type": "object", "description": "or an inline definition to test"],
                    "limit": ["type": "integer", "description": "sample size (default 10, max 50)"],
                    "scope": workflowScopeSchema,
                ],
            ],
        ],
        [
            "name": "apply_workflow",
            "description": """
            Retroactively run an ALREADY-ENABLED workflow over a scoped slice of its matches — the \
            last step of the flow (propose → test_workflow → the user enables → apply_workflow). \
            Requires the user's explicit go-ahead IN CONVERSATION: relay what would run (test_workflow \
            with the same scope is the dry run), get their yes, then pass "confirm": true — naming a \
            scope is NOT the confirmation by itself. Requires `scope`: at least one of max_messages \
            (hard-capped at 2,000), newer_than_days, or message_ids (e.g. straight from a \
            test_workflow sample) — scope composes with the workflow's condition via AND and can only \
            narrow it, never widen it; an apply never silently means "everything that matches, \
            forever". Refuses a workflow the user hasn't enabled with a structured refusal — \
            enable_workflow (with the user's relayed yes) or Settings ▸ Workflows is how it gets \
            enabled; Settings is also where webhook-host and model-call consent are granted, and \
            there is no path around that alert from here. Runs through the SAME engine path a live \
            arrival does (logged, undoable as one group with ⌘Z, seen-set marked so a later arrival \
            never double-fires). The response reports: the true matched count in scope, how many \
            actually ran (capped at 2,000 per apply — disclosed explicitly as "matched N, acting on \
            the newest 2000" if it truncated, never silent), per-action tallies, and skipped counts \
            with reasons (webhook/llm caps, unauthorized host, budget exhausted) — the same numbers \
            the activity log records.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the workflow's id (from list_workflows)"],
                    "scope": workflowScopeSchema,
                    "confirm": ["type": "boolean",
                                "description": "must be true — and only after the user's explicit yes in conversation"],
                ],
                "required": ["id", "scope", "confirm"],
            ],
        ],
        [
            "name": "enable_workflow",
            "description": """
            Turn ON a workflow the user has already said yes to — in conversation, right now. The \
            contract: show the user the workflow's plain-English `summary` (from list_workflows or \
            upsert_workflow's response), get their explicit yes, and only then call this with \
            "confirm": true — never preemptively. Enabling starts standing automation on NEW \
            matching mail from this moment forward; it never acts on existing mail (that's \
            apply_workflow, which separately requires the user's go-ahead). Only a workflow that \
            needs NO new grant can be enabled here: one that still needs a webhook-host \
            authorization or a model-call budget gets a structured refusal — those grants are made \
            only in Vireo's Settings ▸ Workflows at enable time, where the app shows the user \
            exactly what would leave the machine.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the workflow's id (from list_workflows)"],
                    "confirm": ["type": "boolean",
                                "description": "must be true — and only after the user's explicit yes in conversation"],
                ],
                "required": ["id", "confirm"],
            ],
        ],
        [
            "name": "disable_workflow",
            "description": """
            Turn OFF a workflow — it stops firing immediately. Turning standing automation off is \
            the conservative direction, so no confirm handshake is needed. Works on user- and \
            MCP-created workflows alike; re-enabling later never fires retroactively over the \
            disabled stretch.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the workflow's id (from list_workflows)"],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "raw_message",
            "description": "The raw RFC822 source of a message (headers + MIME structure + body) — what View Raw Source shows in the app. Truncated past 200 KB.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "message_id": ["type": "string", "description": "a message id from search_mail/read_thread"],
                ],
                "required": ["message_id"],
            ],
        ],
        [
            "name": "manage_folder",
            "description": "Create, rename, empty, or delete a mail folder (a Gmail-style label) — the same server-side + on-disk lockstep operations as the app's sidebar. Use a slash for a SUB-LABEL: create with name \"Work/Clients\" nests it under \"Work\". `empty` and `delete` are NOT undoable and require confirm=true (ask the user first); note that delete takes the folder's subfolders and all their mail with it, while empty affects only the folder itself. System folders (Inbox/Sent/Trash/…) can't be renamed or deleted. Folder paths come from list_mailboxes.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["create", "rename", "empty", "delete"]],
                    "account": ["type": "string", "description": "the account's email address (from list_mailboxes)"],
                    "folder": ["type": "string", "description": "the folder's relative path (rename/empty/delete)"],
                    "name": ["type": "string", "description": "create: the new folder's name, slash-separated for a subfolder (\"Work/Clients\"). rename: a bare leaf name keeps the current parent, while a slash-separated full path RE-PARENTS the folder (and moves its subfolders with it)."],
                    "confirm": ["type": "boolean", "description": "must be true for empty/delete — they are not undoable"],
                ],
                "required": ["action", "account"],
            ],
        ],
        [
            "name": "list_reminders",
            "description": "The user's pending snoozes and reminders: what fires when, for which conversation.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "set_reminder",
            "description": "Snooze a conversation (it leaves the Inbox and returns at the fire time) or set a reminder on it (it stays put; a banner fires). Takes an ISO8601 time or in_minutes.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "message_id": ["type": "string", "description": "a message id from search_mail"],
                    "kind": ["type": "string", "enum": ["snooze", "reminder"]],
                    "at": ["type": "string", "description": "ISO8601 fire time (e.g. 2026-07-14T09:00:00Z)"],
                    "in_minutes": ["type": "integer", "description": "alternative to `at`: minutes from now"],
                ],
                "required": ["message_id", "kind"],
            ],
        ],
        [
            "name": "cancel_reminder",
            "description": "Cancel a pending snooze/reminder by its id (from list_reminders). A cancelled snooze returns the conversation to the Inbox immediately.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "reminder_id": ["type": "string", "description": "the reminder's id from list_reminders"],
                ],
                "required": ["reminder_id"],
            ],
        ],
        [
            "name": "list_drafts",
            "description": """
            The user's open/minimized/saved local drafts: id, subject, recipients, attachment \
            filenames — including scheduled sends (kind "scheduled", `scheduled_for` = the \
            booked fire time) and parked scheduled-send failures (kind "parked", `send_failure` \
            = why; never auto-retried). Cancel/reschedule stays in the composer: open_draft \
            brings a scheduled draft back with its schedule intact. Draft ids feed \
            open_draft/discard_draft.
            """,
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
        [
            "name": "open_draft",
            "description": "Bring a saved/minimized draft back into Vireo's composer for the USER to continue. Never sends.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "draft_id": ["type": "string", "description": "a draft id from list_drafts"],
                ],
                "required": ["draft_id"],
            ],
        ],
        [
            "name": "discard_draft",
            "description": "Discard a draft everywhere (composer, local store, and its server Drafts copy). Not undoable — confirm with the user first; requires confirm=true.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "draft_id": ["type": "string", "description": "a draft id from list_drafts"],
                    "confirm": ["type": "boolean"],
                ],
                "required": ["draft_id", "confirm"],
            ],
        ],
        [
            "name": "run_workflow",
            "description": "Run an enabled workflow on an explicit set of messages — the app's 'Run on selection' (workflows as macros). Repeatable by design: manual runs never mark the seen-set, so running twice acts twice. Undoable in Vireo as one group (⌘Z).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "the workflow's id (from list_workflows)"],
                    "message_ids": ["type": "array", "items": ["type": "string"],
                                    "description": "message ids from search_mail/read_thread"],
                ],
                "required": ["id", "message_ids"],
            ],
        ],
        [
            "name": "sync_now",
            "description": """
            Fetch and index new mail NOW, returning when the full pass over every account has \
            finished — the ↻ button as an awaitable tool, for "I'm expecting an email, check \
            for it". May take tens of seconds with many accounts or a slow server: budget the \
            client timeout accordingly; there is no progress stream and no cancellation. A \
            sync already running is JOINED, not duplicated. `new_mail` is a boolean — did \
            indexing actually surface anything new — with no per-message counts. If mail \
            you're expecting hasn't landed yet (new_mail false), wait and call again — poll \
            every minute or two, don't hammer.
            """,
            "inputSchema": ["type": "object", "properties": [String: Any]()],
        ],
    ]

    // MARK: - Execution (tools/call)

    static func call(_ name: String, arguments args: [String: Any], state: AppState) async throws -> String {
        switch name {
        case "search_mail":    return try await searchMail(args, state: state)
        case "read_thread":    return try await readThread(args, state: state)
        case "triage":         return try await triage(args, state: state)
        case "list_mailboxes": return try listMailboxes(state: state)
        case "save_nest":      return try saveNest(args, state: state)
        case "delete_nest":    return try deleteNest(args, state: state)
        case "compose_draft":  return try composeDraft(args, state: state)
        case "list_templates":  return try listTemplates(state: state)
        case "upsert_template": return try upsertTemplate(args, state: state)
        case "delete_template": return try deleteTemplate(args, state: state)
        case "list_workflows":  return try listWorkflows(state: state)
        case "upsert_workflow": return try await upsertWorkflow(args, state: state)
        case "delete_workflow": return try deleteWorkflow(args, state: state)
        case "test_workflow":   return try await testWorkflow(args, state: state)
        case "apply_workflow":  return try await applyWorkflow(args, state: state)
        case "enable_workflow":  return try enableWorkflow(args, state: state)
        case "disable_workflow": return try disableWorkflow(args, state: state)
        case "raw_message":     return try await rawMessage(args, state: state)
        case "manage_folder":   return try await manageFolder(args, state: state)
        case "list_reminders":  return try listReminders(state: state)
        case "set_reminder":    return try await setReminder(args, state: state)
        case "cancel_reminder": return try cancelReminder(args, state: state)
        case "list_drafts":     return try listDrafts(state: state)
        case "open_draft":      return try openDraft(args, state: state)
        case "discard_draft":   return try discardDraft(args, state: state)
        case "run_workflow":    return try await runWorkflow(args, state: state)
        case "sync_now":        return await syncNow(state: state)
        default: throw MCPToolError("unknown tool: \(name)")
        }
    }

    /// "Jane Doe <jane@x.com>" — agents need the address, not just the name.
    private static func rfc(_ a: EmailAddress) -> String {
        if let name = a.name, !name.isEmpty { return "\(name) <\(a.address)>" }
        return a.address
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func searchMail(_ args: [String: Any], state: AppState) async throws -> String {
        guard let query = args["query"] as? String, !query.isEmpty else {
            throw MCPToolError("query is required")
        }
        let limit = min(args["limit"] as? Int ?? 30, 200)
        let offset = args["offset"] as? Int ?? 0
        let translated = SearchQueryTranslator.translate(query, newsletterSenders: state.newsletterSenders,
                                                         trashFolderPaths: state.trashFolderPaths(),
                                                         junkFolderPaths: state.junkFolderPaths())
        let threads = try await state.notmuch.search(.freeText(translated), limit: limit, offset: offset, includeSnoozed: true)
        let rows: [[String: Any]] = threads.map { t in
            [
                "message_id": t.topMessageID,
                "thread_id": t.threadID,
                "date": iso.string(from: t.date),
                "authors": t.authors,
                "subject": t.subject,
                "tags": t.tags,
                "messages_in_thread": t.total,
            ]
        }
        return json(["query_translated": translated, "count": rows.count, "conversations": rows])
    }

    private static func readThread(_ args: [String: Any], state: AppState) async throws -> String {
        guard let id = args["message_id"] as? String, !id.isEmpty else {
            throw MCPToolError("message_id is required")
        }
        let messages = try await state.notmuch.showThread(messageID: id)
        guard !messages.isEmpty else { throw MCPToolError("no thread found for message id \(id)") }
        let rows: [[String: Any]] = messages.map { m in
            [
                "message_id": m.id,
                "from": rfc(m.from),
                "to": m.to.map(rfc),
                "cc": m.cc.map(rfc),
                "date": iso.string(from: m.date),
                "subject": m.subject,
                "tags": m.tags,
                "body": plainText(of: m),
            ]
        }
        return json(["messages": rows])
    }

    /// The display body as agent-readable plain text, capped — an agent never
    /// needs 200KB of styled newsletter markup.
    private static func plainText(of m: ParsedMessage) -> String {
        var text = m.body
        #if canImport(SwiftSoup)
        if m.isHTML, let t = HTMLGate.locked({ try? SwiftSoup.parse(m.body).text() }) {
            text = t
        }
        #endif
        if text.count > 8000 {
            text = String(text.prefix(8000)) + "\n[… truncated]"
        }
        return text
    }

    private static func triage(_ args: [String: Any], state: AppState) async throws -> String {
        guard let action = args["action"] as? String else { throw MCPToolError("action is required") }
        guard let ids = args["message_ids"] as? [String], !ids.isEmpty else {
            throw MCPToolError("message_ids is required")
        }
        let wholeThread = (args["scope"] as? String ?? "thread") == "thread"

        var folder: MailFolder?
        let needsFolder = ["move", "add_to_folder", "remove_from_folder"].contains(action)
        if needsFolder {
            guard let path = args["folder"] as? String, !path.isEmpty else {
                throw MCPToolError("\(action) needs a folder (a path from list_mailboxes)")
            }
            let all = state.accounts.flatMap { state.folders(forAccountID: $0.id) }
            folder = all.first { $0.notmuchPath == path }
                ?? all.first { $0.display.caseInsensitiveCompare(path) == .orderedSame }
            guard let resolved = folder else {
                throw MCPToolError("no folder matches \"\(path)\" — use a path from list_mailboxes")
            }
            // A role folder is where mail LIVES, not a label. Labelling mail
            // "Trash" or "Sent" would corrupt the state those folders encode,
            // and "removing" the Inbox label would be a disguised archive.
            if action != "move", resolved.common != nil {
                throw MCPToolError("“\(resolved.display)” is a system folder (\(resolved.common!.rawValue)), "
                                   + "not a label — use action \"move\", \"archive\" or \"trash\" instead")
            }
        }

        for id in ids {
            switch action {
            case "archive":     if wholeThread { state.archiveThread(messageID: id) } else { state.archive(messageID: id) }
            case "trash":       if wholeThread { state.trashThread(messageID: id) } else { state.trash(messageID: id) }
            case "move":        if wholeThread { state.moveThread(messageID: id, to: folder!) }
                                else { state.move(messageID: id, to: folder!) }
            // Labels are additive — the mail does not leave where it is.
            case "add_to_folder":   if wholeThread { state.addToFolderForThread(messageID: id, folder: folder!) }
                                else { state.addToFolder(messageID: id, folder: folder!) }
            // TriageEngine refuses this per message when the label holds the
            // only copy, and says so in the log — the agent gets a normal
            // success line because the rest of the batch DID apply.
            case "remove_from_folder": if wholeThread { state.removeFromFolderForThread(messageID: id, folder: folder!) }
                                 else { state.removeFromFolder(messageID: id, folder: folder!) }
            case "flag":        state.setFlag(true, messageID: id)
            case "unflag":      state.setFlag(false, messageID: id)
            case "mark_read":   state.setUnread(false, messageID: id)
            case "mark_unread": state.setUnread(true, messageID: id)
            case "spam":        state.markSpam(messageID: id)
            case "not_spam":    state.markNotSpam(messageID: id)
            default: throw MCPToolError("unknown action: \(action)")
            }
        }
        let unit = wholeThread && ["archive", "trash", "move", "add_to_folder", "remove_from_folder"].contains(action)
            ? "conversation(s)" : "message(s)"
        if action == "remove_from_folder" {
            return "\(action): \(ids.count) \(unit) done — any message whose ONLY copy was in "
                 + "“\(folder?.display ?? "")” was moved to the account's archive instead of "
                 + "being deleted. The user can undo with ⌘Z in Vireo."
        }
        return "\(action): \(ids.count) \(unit) done. The user can undo with ⌘Z in Vireo."
    }

    private static func listMailboxes(state: AppState) throws -> String {
        let accounts: [[String: Any]] = state.accounts.map { account in
            [
                "id": account.id,
                "address": account.address,
                "unread_inbox": state.unreadCounter.accountUnread[account.id] ?? 0,
                // Flat and depth-first (0.0.74) — a nested shape would break
                // every existing consumer, so hierarchy rides along as
                // `parent`/`depth` instead. `hidden` is honest about folders
                // the sidebar isn't showing, which agents previously couldn't see.
                "folders": state.folders(forAccountID: account.id).map { f -> [String: Any] in
                    var row: [String: Any] = ["path": f.notmuchPath, "name": f.display,
                                              "depth": f.depth]
                    if let role = f.common?.rawValue { row["role"] = role }
                    if let parent = f.parentPath { row["parent"] = "\(f.accountMaildir)/\(parent)" }
                    if state.isFolderHidden(accountID: account.id, relativePath: f.relativePath) {
                        row["hidden"] = true
                    }
                    return row
                },
            ]
        }
        let groups: [[String: Any]] = state.groups.map {
            ["name": $0.name, "accounts": $0.accounts, "unread_inbox": state.unreadCounter.groupUnread[$0.name] ?? 0]
        }
        // Both arrays emit in the sidebar's REAL sequence — the unified
        // top-level order (loose nests and group headers interleaved), a
        // group's members following their header — so agents see exactly
        // what the user sees.
        let mergedOrder = state.nestSidebarDisplayOrder
        let orderedNests: [SavedSearch] = {
            var out: [SavedSearch] = []
            for id in mergedOrder {
                if let name = SidebarRoute(rawString: id)?.nestGroupName {
                    out += state.savedSearches.filter { $0.group == name }
                } else if let nest = state.savedSearches.first(where: { $0.id == id }) {
                    out.append(nest)
                }
            }
            // Defensive: anything the merge somehow missed still lists.
            out += state.savedSearches.filter { nest in !out.contains(where: { $0.uuid == nest.uuid }) }
            return out
        }()
        let nests: [[String: Any]] = orderedNests.map { nest in
            var row: [String: Any] = ["name": nest.name, "query": nest.query,
                                      "inbox_only": nest.inboxOnly, "notify": nest.notify,
                                      "unread": state.unreadCounter.savedSearchUnread[nest.name] ?? 0]
            if let icon = nest.icon { row["icon"] = icon }
            if let color = nest.color { row["color"] = color }
            if let group = nest.group { row["group"] = group }
            return row
        }
        // Sidebar Nest groups, in the same merged display order (an empty
        // group still lists — first-class, like the sidebar renders it).
        let nestGroups: [[String: Any]] = mergedOrder
            .compactMap { id in state.nestGroups.first(where: { $0.id == id }) }
            .map { group in
                var row: [String: Any] = ["name": group.name]
                if let icon = group.icon { row["icon"] = icon }
                if let color = group.color { row["color"] = color }
                return row
            }
        return json(["accounts": accounts, "groups": groups, "nests": nests,
                     "nest_groups": nestGroups])
    }

    /// save_nest's `icon`/`color` args, validated LOUDLY (the UI silently
    /// degrades an unknown key to grey — an agent must be told, not degraded).
    /// Outer nil = not provided (preserve); `.some(nil)` = "" (clear to default).
    private static func nestIconArg(_ args: [String: Any], key: String = "icon") throws -> String?? {
        guard let raw = args[key] as? String else { return nil }
        let symbol = raw.trimmingCharacters(in: .whitespaces)
        if symbol.isEmpty { return .some(nil) }
        guard NestStyle.symbols.contains(symbol) else {
            throw MCPToolError("\"\(symbol)\" is not a recognized symbol name — use a symbol from Vireo's Nest icon set, or \"\" to clear")
        }
        return .some(symbol)
    }

    private static func nestColorArg(_ args: [String: Any], key: String = "color") throws -> String?? {
        guard let raw = args[key] as? String else { return nil }
        let colorKey = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if colorKey.isEmpty { return .some(nil) }
        guard NestStyle.palette.contains(where: { $0.key == colorKey }) else {
            throw MCPToolError("\"\(raw)\" is not a Nest color — valid keys: \(NestStyle.palette.map(\.key).joined(separator: ", ")), or \"\" to clear")
        }
        return .some(colorKey)
    }

    /// save_nest's `group` arg. Outer nil = not provided (preserve on replace,
    /// top level on create); `.some(nil)` = "" (move to the top level);
    /// `.some(name)` = file under that group (created when new — the
    /// established param contract, validated for a non-blank name).
    private static func nestGroupArg(_ args: [String: Any]) throws -> String?? {
        guard let raw = args["group"] as? String else { return nil }
        let name = raw.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? .some(nil) : .some(name)
    }

    /// Apply pre-validated `group_icon`/`group_color` to the effective group of
    /// this save (omitted halves preserve the group's current value — the same
    /// preserve-unless-passed contract the nest params follow).
    private static func applyNestGroupStyle(icon: String??, color: String??,
                                            groupName: String?, state: AppState) {
        guard icon != nil || color != nil, let groupName,
              let existing = state.nestGroups.first(where: {
                  $0.name.caseInsensitiveCompare(groupName) == .orderedSame   // the move path canonicalizes case
              }) else { return }
        // `?? ` on the OUTER optional: not-provided → preserve; `.some(nil)`
        // ("") → clear to the default — the nestIconArg contract.
        state.setNestGroupStyle(existing.name,
                                icon: icon ?? existing.icon,
                                color: color ?? existing.color)
    }

    private static func saveNest(_ args: [String: Any], state: AppState) throws -> String {
        guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty
        else { throw MCPToolError("name is required") }
        guard let query = args["query"] as? String, !query.isEmpty else {
            throw MCPToolError("query is required")
        }
        let icon = try nestIconArg(args)
        let color = try nestColorArg(args)
        let inboxOnly = args["inbox_only"] as? Bool
        let notify = args["notify"] as? Bool
        let renameTo = (args["rename_to"] as? String)?.trimmingCharacters(in: .whitespaces)
        // Group params, validated UP FRONT (a refusal must not half-apply).
        let group = try nestGroupArg(args)
        let groupIcon = try nestIconArg(args, key: "group_icon")
        let groupColor = try nestColorArg(args, key: "group_color")
        let compiled = SearchQueryTranslator.translate(query, newsletterSenders: state.newsletterSenders,
                                                       trashFolderPaths: state.trashFolderPaths(),
                                                       junkFolderPaths: state.junkFolderPaths())
        if let i = state.savedSearches.firstIndex(where: { $0.name == name }) {
            guard args["replace"] as? Bool == true else {
                throw MCPToolError("a Nest named \"\(name)\" already exists — pass \"replace\": true to update it, or delete_nest to remove it")
            }
            // rename_to rides the same dup-guard rule as the sidebar's Rename.
            if let renameTo, !renameTo.isEmpty, renameTo != name,
               state.savedSearches.contains(where: { $0.name == renameTo }) {
                throw MCPToolError("can't rename to \"\(renameTo)\" — a Nest with that name already exists")
            }
            // The group the style params land on: the provided `group`, else
            // (preserved-unless-passed) the nest's current one. Styling with
            // no group anywhere to land on is refused BEFORE any mutation.
            let effectiveGroup = group ?? state.savedSearches[i].group
            if (groupIcon != nil || groupColor != nil) && effectiveGroup == nil {
                throw MCPToolError("group_icon/group_color style a Nest group — pass `group` too (or use them on a replace of a Nest that's already grouped)")
            }
            // In-place: sidebar position and identity (uuid) are stable; omitted
            // presentation params PRESERVE current values, provided ones update.
            // Structured chips described the OLD query; clear them so the entry
            // reads as a text definition (the save-new shape below).
            let previous = state.savedSearches[i].text.isEmpty
                ? state.savedSearches[i].query : state.savedSearches[i].text
            state.savedSearches[i].query = compiled
            state.savedSearches[i].text = query
            state.savedSearches[i].chips = []
            state.savedSearches[i].groupOps = [:]
            if let icon { state.savedSearches[i].icon = icon }
            if let color { state.savedSearches[i].color = color }
            if let inboxOnly { state.savedSearches[i].inboxOnly = inboxOnly }
            if let notify {
                state.savedSearches[i].notify = notify
                if notify { Task { _ = await ReminderStore.ensureAuthorized() } }   // same kick as the sidebar toggle
            }
            state.saveConfig()
            // Membership: provided moves ("" = top level; a new name creates
            // the group — moveSavedSearch adopts + persists); omitted preserves.
            if let group { state.moveSavedSearch(named: name, toGroup: group) }
            applyNestGroupStyle(icon: groupIcon, color: groupColor,
                                groupName: effectiveGroup, state: state)
            var response = "Updated Nest \"\(name)\" to \(compiled) (was: \(previous))."
            if let renameTo, !renameTo.isEmpty, renameTo != name {
                state.renameSavedSearch(name, to: renameTo)   // the sidebar's own rulebook
                response = "Updated Nest \"\(name)\" (renamed to \"\(renameTo)\") to \(compiled) (was: \(previous))."
            }
            state.refreshUnreadCounts()
            return response
        }
        if let renameTo, !renameTo.isEmpty {
            throw MCPToolError("rename_to needs an existing Nest and \"replace\": true — to create one under a new name, just pass it as name")
        }
        // On create the style params can only land on the `group` arg.
        let createGroup = group ?? nil
        if (groupIcon != nil || groupColor != nil) && createGroup == nil {
            throw MCPToolError("group_icon/group_color style a Nest group — pass `group` too")
        }
        // Stored with the friendly text as the editable definition (like a
        // legacy/raw entry): selecting the nest puts the query in the bar.
        var nest = SavedSearch(name: name, query: compiled, text: query)
        nest.icon = icon ?? nil
        nest.color = color ?? nil
        nest.inboxOnly = inboxOnly ?? false
        nest.notify = notify ?? false
        state.savedSearches.append(nest)
        if nest.notify { Task { _ = await ReminderStore.ensureAuthorized() } }   // same kick as the sidebar toggle
        state.saveConfig()
        if let createGroup {
            // Visual filing only (creates the group when new; adopt + persist).
            state.moveSavedSearch(named: name, toGroup: createGroup)
            applyNestGroupStyle(icon: groupIcon, color: groupColor,
                                groupName: createGroup, state: state)
        }
        state.refreshUnreadCounts()
        return "Saved Nest \"\(name)\" (\(compiled)). It's now in Vireo's sidebar."
    }

    private static func deleteNest(_ args: [String: Any], state: AppState) throws -> String {
        guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty
        else { throw MCPToolError("name is required") }
        guard let nest = state.savedSearches.first(where: { $0.name == name }) else {
            throw MCPToolError("no Nest named \"\(name)\" — see list_mailboxes")
        }
        guard args["confirm"] as? Bool == true else {
            throw MCPToolError("deleting a Nest is not undoable — ask the user, then pass \"confirm\": true")
        }
        state.deleteSavedSearch(name)   // the sidebar's own path: selection cleanup + save
        state.refreshUnreadCounts()
        // Echo the definition — the transcript is the undo.
        return json([
            "deleted": name,
            "definition": nest.text.isEmpty ? nest.query : nest.text,
            "compiled": nest.query,
        ])
    }

    private static func composeDraft(_ args: [String: Any], state: AppState) throws -> String {
        // Template path: a DIRECT ComposeDraft (the newDraft() construction),
        // never the mailto flattening below — the insertion itself runs in
        // ComposeView through the composer's own insertTemplate path.
        if let ref = (args["template"] as? String)?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            return try composeDraftWithTemplate(ref, args, state: state)
        }
        guard let to = args["to"] as? [String], !to.isEmpty else { throw MCPToolError("to is required") }
        guard !state.accounts.isEmpty else { throw MCPToolError("Vireo has no accounts configured") }
        // Reuses the mailto: path (same prefill rules as clicking a mail link).
        var comps = URLComponents()
        comps.scheme = "mailto"
        comps.path = to.joined(separator: ",")
        var items: [URLQueryItem] = []
        if let cc = args["cc"] as? [String], !cc.isEmpty {
            items.append(URLQueryItem(name: "cc", value: cc.joined(separator: ",")))
        }
        if let bcc = args["bcc"] as? [String], !bcc.isEmpty {
            items.append(URLQueryItem(name: "bcc", value: bcc.joined(separator: ",")))
        }
        if let subject = args["subject"] as? String, !subject.isEmpty {
            items.append(URLQueryItem(name: "subject", value: subject))
        }
        if let body = args["body"] as? String, !body.isEmpty {
            items.append(URLQueryItem(name: "body", value: body))
        }
        if !items.isEmpty { comps.queryItems = items }
        guard let url = comps.url else { throw MCPToolError("could not build the draft") }
        state.openMailto(url)
        return "Draft opened in Vireo's composer. The user reviews and sends it — this tool cannot send."
    }

    // MARK: - Compose templates (the 0.0.55 library's MCP surface)

    /// compose_draft's `template` branch: build the draft the way `newDraft()`
    /// does and stamp the template as a PENDING insertion — ComposeView's
    /// onAppear performs it through the composer's own `insertTemplate` path
    /// (embeds, auto-vars, only-empty-field To/Cc/subject prefill, the footer
    /// fill flow), so MCP and the slash menu share one insertion rulebook.
    /// Recipients/subject args are respected; the template prefills only what
    /// stays empty. Deliberately NOT `requestedTemplateInsertID` — that
    /// onChange requires the key window, which is racy from an MCP call.
    private static func composeDraftWithTemplate(_ ref: String, _ args: [String: Any],
                                                 state: AppState) throws -> String {
        guard !state.accounts.isEmpty else { throw MCPToolError("Vireo has no accounts configured") }
        if let body = args["body"] as? String, !body.isEmpty {
            throw MCPToolError("body and template don't combine — the template is the body; omit one")
        }
        let tpl = try template(matching: ref, state: state)
        state.newDraft(applying: tpl,
                       to: (args["to"] as? [String] ?? []).map(EmailAddress.parse),
                       cc: (args["cc"] as? [String] ?? []).map(EmailAddress.parse),
                       bcc: (args["bcc"] as? [String] ?? []).map(EmailAddress.parse),
                       subject: args["subject"] as? String ?? "")
        return json([
            "ok": true,
            "template": tpl.name,
            "fields": templateFields(tpl, state: state),
            "note": "Draft opened in Vireo's composer with the template inserted. Custom {{blanks}} stay literal — the USER fills them in the composer's fill bar and sends; this tool cannot fill or send.",
        ])
    }

    /// A template's body with {{embed:Name}} partials spliced in (recursive,
    /// cycle-safe) — the SAME expansion the composer runs before field
    /// derivation, so the `fields` the tools echo are exactly what the fill
    /// flow will ask the user.
    private static func expandedTemplateBody(_ tpl: Template, state: AppState) -> NSAttributedString {
        let raw = state.templateBody(id: tpl.id) ?? NSAttributedString()
        return TemplateVariables.expandingEmbeds(in: raw, lookup: { name in
            state.templates.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                .flatMap { state.templateBody(id: $0.id) }
        }, visited: [tpl.name.lowercased()])   // the root seeds the cycle guard
    }

    /// The fill-flow blanks for a template, serialized — the agent's feedback
    /// loop for token typos ({{Name:choise:A|B}} parses as a phrase name, by
    /// the grammar's own design; echoing the derivation makes that visible).
    private static func templateFields(_ tpl: Template, state: AppState) -> [[String: Any]] {
        let expanded = expandedTemplateBody(tpl, state: state)
        // customFields' `auto` parameter is unused in the derivation — [:]
        // matches the fill flow's own call shape.
        return TemplateVariables.customFields(subject: tpl.subject, body: expanded.string, auto: [:])
            .map(fieldRow)
    }

    private static func fieldRow(_ field: TemplateVariables.Field) -> [String: Any] {
        var row: [String: Any] = ["name": field.name]
        switch field.kind {
        case .text:                row["kind"] = "text"
        case .multiline:           row["kind"] = "multiline"
        case .choice(let options): row["kind"] = "choice"; row["options"] = options
        case .date(let format):    row["kind"] = "date"; row["date_format"] = format.rawValue
        // customFields filters embeds out — kept for switch exhaustiveness.
        case .embed(let name):     row["kind"] = "embed"; row["embeds"] = name
        }
        if let d = field.defaultValue, !d.isEmpty { row["default"] = d }
        return row
    }

    /// A template's comma-separated To/Cc prefill as the array the tools speak.
    private static func splitAddressList(_ list: String) -> [String] {
        list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func listTemplates(state: AppState) throws -> String {
        let rows: [[String: Any]] = state.templates.map { tpl in
            var row: [String: Any] = [
                "id": tpl.id.uuidString,
                "name": tpl.name,
                "body": expandedTemplateBody(tpl, state: state).string,
                "fields": templateFields(tpl, state: state),
            ]
            if let folder = tpl.folder { row["folder"] = folder }
            if let trigger = tpl.trigger { row["trigger"] = trigger }
            if let subject = tpl.subject { row["subject"] = subject }
            if let to = tpl.to { row["to"] = splitAddressList(to) }
            if let cc = tpl.cc { row["cc"] = splitAddressList(cc) }
            return row
        }
        return json(["templates": rows, "count": rows.count, "folders": state.templateFolders])
    }

    private static func upsertTemplate(_ args: [String: Any], state: AppState) throws -> String {
        guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty
        else { throw MCPToolError("name is required") }
        let renameTo = (args["rename_to"] as? String)?.trimmingCharacters(in: .whitespaces)
        let bodyText = args["body"] as? String
        // Arrays join to the model's comma-separated form (the Templates
        // pane's own storage shape); [] joins to "" which normalizes to nil.
        let toList = (args["to"] as? [String]).map { $0.joined(separator: ", ") }
        let ccList = (args["cc"] as? [String]).map { $0.joined(separator: ", ") }

        // Resolve an update target: `id` directly, or name + replace — the
        // save_nest rulebook: a same-name upsert without replace refuses and
        // teaches the fix, never silently unique-ifies (importTemplate's
        // uniqueName can't kick in on this path because of this pre-check).
        var existing: Template?
        if let idString = args["id"] as? String, !idString.isEmpty {
            guard let id = UUID(uuidString: idString) else {
                throw MCPToolError("id must be a template UUID from list_templates")
            }
            guard let found = state.templates.first(where: { $0.id == id }) else {
                throw MCPToolError("no template with id \(idString) — see list_templates")
            }
            existing = found
        } else if let match = state.templates.first(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) {
            guard args["replace"] as? Bool == true else {
                throw MCPToolError("a template named \"\(match.name)\" already exists — pass \"replace\": true to update it in place, or delete_template to remove it")
            }
            existing = match
        }

        if let existing {
            // rename_to rides a LOUD collision refusal — renameTemplate itself
            // silently rejects blank/duplicate names, so the pre-check is the
            // agent's only honest signal.
            if let renameTo, !renameTo.isEmpty, renameTo != existing.name {
                if state.templates.contains(where: {
                    $0.id != existing.id && $0.name.caseInsensitiveCompare(renameTo) == .orderedSame
                }) {
                    throw MCPToolError("can't rename to \"\(renameTo)\" — a template with that name already exists")
                }
                state.renameTemplate(existing.id, to: renameTo)
            }
            // Omitted meta params PRESERVE current values; "" clears (the
            // updateTemplateMeta empty→nil normalization).
            state.updateTemplateMeta(existing.id,
                                     subject: (args["subject"] as? String) ?? existing.subject,
                                     trigger: (args["trigger"] as? String) ?? existing.trigger,
                                     to: toList ?? existing.to,
                                     cc: ccList ?? existing.cc)
            if let bodyText {
                state.updateTemplateBody(existing.id, body: NSAttributedString(
                    string: bodyText, attributes: DraftBody.bodyAttributes))
                // The editor's 500ms debounce must not outlive this tool call —
                // the file has to be on disk when the response goes out.
                state.flushTemplateBodySave()
            }
            if let folderRaw = args["folder"] as? String {
                let folder = folderRaw.trimmingCharacters(in: .whitespaces)
                if folder.isEmpty {
                    state.moveTemplate(existing.id, toFolder: nil)
                } else {
                    state.createTemplateFolder(folder)   // no-op when it exists
                    state.moveTemplate(existing.id, toFolder: folder)
                }
            }
            guard let updated = state.templates.first(where: { $0.id == existing.id }) else {
                throw MCPToolError("template vanished mid-update — retry")
            }
            return json(templateResponse("updated", updated, state: state))
        }

        // Create.
        if let renameTo, !renameTo.isEmpty {
            throw MCPToolError("rename_to needs an existing template (id, or name with \"replace\": true) — to create one under a new name, just pass it as name")
        }
        guard let bodyText else { throw MCPToolError("body is required when creating a template") }
        func norm(_ s: String?) -> String? {
            let t = s?.trimmingCharacters(in: .whitespaces)
            return (t?.isEmpty ?? true) ? nil : t
        }
        var template = Template(id: UUID(), name: name)
        template.subject = norm(args["subject"] as? String)
        template.trigger = norm(args["trigger"] as? String)
        template.to = norm(toList)
        template.cc = norm(ccList)
        // The adoption seam (name unique-ify + body save + saveConfig) — the
        // duplicate pre-check above means the name rides through unchanged.
        let adopted = state.importTemplate(template, body: NSAttributedString(
            string: bodyText, attributes: DraftBody.bodyAttributes))
        if let folder = norm(args["folder"] as? String) {
            state.createTemplateFolder(folder)   // no-op when it exists
            state.moveTemplate(adopted.id, toFolder: folder)   // the ONLY folder setter
        }
        guard let saved = state.templates.first(where: { $0.id == adopted.id }) else {
            throw MCPToolError("template vanished mid-create — retry")
        }
        return json(templateResponse("created", saved, state: state))
    }

    /// The upsert response ALWAYS echoes the derived fill fields — the
    /// agent's chance to catch a token typo before a human ever sees it.
    private static func templateResponse(_ verb: String, _ tpl: Template,
                                         state: AppState) -> [String: Any] {
        var result: [String: Any] = [
            "status": verb,
            "id": tpl.id.uuidString,
            "name": tpl.name,
            "fields": templateFields(tpl, state: state),
            "note": "Check `fields` matches your intent — a mistyped type keyword parses as a plain phrase name. Blanks are filled by the USER in the composer's fill bar, never by a tool.",
        ]
        if let folder = tpl.folder { result["folder"] = folder }
        return result
    }

    private static func deleteTemplate(_ args: [String: Any], state: AppState) throws -> String {
        let tpl = try resolveTemplate(args, state: state)
        guard args["confirm"] as? Bool == true else {
            throw MCPToolError("deleting a template is not undoable — ask the user, then pass \"confirm\": true")
        }
        // Echo BEFORE deleting (delete clears the body cache and the file) —
        // the transcript is the undo.
        var echoed: [String: Any] = [
            "deleted": tpl.name,
            "id": tpl.id.uuidString,
            "body": (state.templateBody(id: tpl.id) ?? NSAttributedString()).string,
        ]
        if let subject = tpl.subject { echoed["subject"] = subject }
        if let folder = tpl.folder { echoed["folder"] = folder }
        if let trigger = tpl.trigger { echoed["trigger"] = trigger }
        if let to = tpl.to { echoed["to"] = splitAddressList(to) }
        if let cc = tpl.cc { echoed["cc"] = splitAddressList(cc) }
        state.deleteTemplate(tpl.id)
        return json(echoed)
    }

    /// delete_template's id-or-name resolution: `id` must be a valid UUID
    /// when given; `name` matches case-insensitively.
    private static func resolveTemplate(_ args: [String: Any], state: AppState) throws -> Template {
        if let idString = args["id"] as? String, !idString.isEmpty {
            guard let id = UUID(uuidString: idString) else {
                throw MCPToolError("id must be a template UUID from list_templates")
            }
            guard let tpl = state.templates.first(where: { $0.id == id }) else {
                throw MCPToolError("no template with id \(idString) — see list_templates")
            }
            return tpl
        }
        if let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            guard let tpl = state.templates.first(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) else {
                throw MCPToolError("no template named \"\(name)\" — see list_templates")
            }
            return tpl
        }
        throw MCPToolError("pass a template id or name (from list_templates)")
    }

    /// compose_draft's one-string `template` arg: an id when it parses and
    /// resolves as one, else a (case-insensitive) name.
    private static func template(matching ref: String, state: AppState) throws -> Template {
        if let id = UUID(uuidString: ref), let tpl = state.templates.first(where: { $0.id == id }) {
            return tpl
        }
        guard let tpl = state.templates.first(where: {
            $0.name.caseInsensitiveCompare(ref) == .orderedSame
        }) else {
            throw MCPToolError("no template named \"\(ref)\" — see list_templates")
        }
        return tpl
    }

    // MARK: - Workflows (WORKFLOWS.md §6 — agents propose, the user disposes)

    private static func listWorkflows(state: AppState) throws -> String {
        let rows: [[String: Any]] = state.workflows.map { wf in
            var row = encodedDictionary(wf)
            row["summary"] = wf.summary
            row["recent_firings"] = state.workflowActivity.count(for: wf.id)
            if wf.needsNewerVireo { row["needs_newer_vireo"] = true }
            let unauthorized = wf.webhookHosts.filter { !state.authorizedWebhookHosts.contains($0) }
            if !unauthorized.isEmpty { row["unauthorized_webhook_hosts"] = unauthorized }
            if wf.hasLLMActions {
                // Mirrors unauthorized_webhook_hosts: the model grant's state.
                if let budget = wf.llmBudget {
                    row["llm_budget"] = budget
                    row["llm_calls_today"] = state.workflowState.llmCallsToday(wf.id)
                } else {
                    row["llm_unapproved"] = true
                }
            }
            return row
        }
        return json(["workflows": rows,
                     "authorized_webhook_hosts": state.authorizedWebhookHosts])
    }

    private static func upsertWorkflow(_ args: [String: Any], state: AppState) async throws -> String {
        guard let dict = args["workflow"] as? [String: Any] else {
            throw MCPToolError("workflow (an object) is required")
        }
        var workflow = try decodeWorkflow(dict)
        guard !workflow.name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw MCPToolError("workflow.name is required")
        }
        guard !workflow.condition.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw MCPToolError("workflow.condition is required")
        }
        guard !workflow.actions.isEmpty else { throw MCPToolError("workflow.actions must not be empty") }
        if case .unknown(let raw) = workflow.trigger {
            throw MCPToolError("unknown trigger \"\(raw)\" — this Vireo supports: messageReceived, messageSent, scheduled, reminderFired")
        }
        if workflow.trigger == .scheduled {
            switch workflow.effectiveSchedule {
            case .unknown(let kind):
                throw MCPToolError("unknown schedule kind \"\(kind)\" — this Vireo supports: daily")
            case .daily(let at):
                guard WorkflowSchedule.parseTime(at) != nil else {
                    throw MCPToolError("schedule.at must be a 24-hour time like \"17:00\", got \"\(at)\"")
                }
            }
        }
        for action in workflow.actions {
            if case .unknown(let type) = action {
                throw MCPToolError("unknown action type \"\(type)\"")
            }
            if case .webhook(let url, _, _, _) = action {
                guard let u = URL(string: url), u.scheme?.lowercased() == "https", u.host != nil else {
                    throw MCPToolError("webhook url must be a valid HTTPS URL: \(url)")
                }
            }
            if case let .llm(prompt, fields, output, gate, _, scope) = action {
                if let problem = WorkflowLLM.validationProblem(prompt: prompt, fields: fields,
                                                               output: output, gate: gate,
                                                               scope: scope) {
                    throw MCPToolError("llm action: \(problem)")
                }
            }
        }
        // Cross-action llm rules (one rulebook with the editor): duplicate
        // output names, and the model-routing guard — a move folder (or
        // non-freeform tag) templated from an llm output must name a
        // choice field (`oneOf`), so a hallucinated folder is impossible.
        if let routing = WorkflowLLM.routingProblem(actions: workflow.actions) {
            throw MCPToolError(routing)
        }
        // The condition must actually execute — notmuch is the validator.
        let compiled = state.workflowMatchSelector(workflow)
        do { _ = try await state.notmuch.count(.freeText(compiled), output: .messages, lane: .background) }
        catch { throw MCPToolError("condition does not compile to a runnable query: \(error)") }

        var warnings: [String] = []
        for action in workflow.actions {
            // The target of any folder-shaped action (0.0.74: labels too).
            // `creates` is false for removeFromFolder — you cannot remove a label
            // that doesn't exist, so a miss there is a real problem, not a
            // "we'll make it on first fire".
            let target: (name: String, verb: String, creates: Bool)?
            switch action {
            case .move(let f):        target = (f, "move", true)
            case .addToFolder(let l):    target = (l, "label", true)
            case .removeFromFolder(let l): target = (l, "label removal", false)
            default:                  target = nil
            }
            guard let target else { continue }
            let anyAccountHasIt = state.accounts.contains {
                state.workflowResolveFolder(named: target.name, accountMaildir: $0.maildir) != nil
            }
            guard !anyAccountHasIt else { continue }
            if !target.creates {
                warnings.append("no account has a label named \"\(target.name)\" — the \(target.verb) will find nothing to do")
            } else if target.name.contains("{{") && target.name.contains("/") {
                warnings.append("\"\(target.name)\" is a templated nested name — nested folders are only auto-created from a name written in the workflow, so the \(target.verb) will fail until one exists")
            } else {
                warnings.append("no account has a folder named \"\(target.name)\" yet — it will be created in the receiving account the first time the workflow fires")
            }
        }
        let unauthorized = workflow.webhookHosts.filter { !state.authorizedWebhookHosts.contains($0) }

        // Agents propose, the user disposes: MCP-created/updated workflows are
        // ALWAYS disabled + pending review, whatever the payload said.
        workflow.enabled = false
        workflow.pendingReview = true
        workflow.source = .mcp

        // The model grant can NEVER arrive through this tool: the payload's
        // llmBudget is discarded; a stored budget carries forward only when
        // the upsert leaves every llm action untouched. Adding or CHANGING
        // any llm action (a rewritten prompt = different data sent to the
        // model) clears it — the human re-grants at enable.
        let existing = state.workflows.first { $0.id == workflow.id }
            ?? state.workflows.first { $0.name == workflow.name && $0.source == .mcp }
        workflow.llmBudget = Self.carriedLLMBudget(new: workflow, existing: existing)
        let llmChanged = workflow.llmActions != (existing?.llmActions ?? [])

        let verb: String
        if let existing {
            workflow.id = existing.id
            state.updateWorkflow(workflow)
            verb = "updated"
        } else {
            state.addWorkflow(workflow)
            verb = "created"
        }

        var result: [String: Any] = [
            "status": "\(verb) — DISABLED, pending the user's review",
            "id": workflow.id.uuidString,
            "summary": workflow.summary,
            "next_step": "Tell the user to review and enable it in Vireo → Settings → Workflows.",
        ]
        if !warnings.isEmpty { result["warnings"] = warnings }
        if !unauthorized.isEmpty {
            result["webhook_consent_needed"] = unauthorized
            result["webhook_note"] = "The user will be asked to authorize these hosts when enabling."
        }
        if workflow.hasLLMActions, workflow.llmBudget == nil {
            result["llm_consent_needed"] = true
            result["llm_note"] = "This workflow's llm actions \(llmChanged && existing?.llmBudget != nil ? "changed, so its model-call approval was cleared — " : "")run only after the user approves model use (a per-workflow daily call budget) when enabling in Settings ▸ Workflows."
        }
        return json(result)
    }

    private static func deleteWorkflow(_ args: [String: Any], state: AppState) throws -> String {
        guard let idString = args["id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("id (a workflow UUID from list_workflows) is required")
        }
        guard let workflow = state.workflows.first(where: { $0.id == id }) else {
            throw MCPToolError("no workflow with id \(idString)")
        }
        guard workflow.source == .mcp else {
            throw MCPToolError("\"\(workflow.name)\" was created by the user — only they can delete it (Settings ▸ Workflows)")
        }
        // The user may have edited an agent-created workflow since — deleting
        // discards THEIR work, not just the agent's proposal (owner ruling
        // 2026-08-02: agents ask before destroying anything).
        guard args["confirm"] as? Bool == true else {
            throw MCPToolError("deleting a workflow is not undoable — ask the user, then pass \"confirm\": true")
        }
        state.removeWorkflow(id)
        return "Deleted workflow \"\(workflow.name)\"."
    }

    private static func testWorkflow(_ args: [String: Any], state: AppState) async throws -> String {
        let workflow: Workflow
        if let idString = args["id"] as? String, let id = UUID(uuidString: idString) {
            guard let existing = state.workflows.first(where: { $0.id == id }) else {
                throw MCPToolError("no workflow with id \(idString)")
            }
            workflow = existing
        } else if let dict = args["workflow"] as? [String: Any] {
            var inline = dict
            if inline["name"] == nil { inline["name"] = "test" }
            workflow = try decodeWorkflow(inline)
        } else {
            throw MCPToolError("pass an existing workflow's id or an inline workflow definition")
        }
        let scope = try parseWorkflowScope(args["scope"], requireBound: false)
        let limit = min(max(args["limit"] as? Int ?? 10, 1), 50)

        // Same slice a real firing sees (workflowMatchSelector), narrowed by
        // the optional scope — the exact selector apply_workflow would use
        // with this same scope object.
        let selector = state.workflowScopedMatchSelector(workflow, scope: scope)
        let matched = (try? await state.notmuch.count(.freeText(selector), output: .messages,
                                                       lane: .background)) ?? 0
        let histogram = await state.workflowHistogram(selector: selector, total: matched)
        let threads = (try? await state.notmuch.search(.freeText(selector), limit: limit,
                                                        lane: .background)) ?? []
        let sample: [[String: Any]] = threads.map { t in
            ["message_id": t.topMessageID, "date": iso.string(from: t.date),
             "from": t.authors, "subject": t.subject]
        }

        var result: [String: Any] = [
            "workflow": workflow.name,
            "trigger": workflow.trigger.rawValue,
            "enabled": workflow.enabled,
            "total_matches": matched,
            "histogram": [
                "recent_days": histogram.recentDays.map { ["date": $0.date, "count": $0.count] },
                "older": histogram.olderCount,
            ],
            "sample": sample,
            "sample_shown": sample.count,
            // The static plan — action summary lines, never rendered per
            // message. A move/tag/notify/webhook/setReminder value templated
            // from an llm output (e.g. "move to {{llm.folder}}") stays a
            // literal template string here, exactly like it does in
            // upsert_workflow's response and the Settings preview pane.
            "plan": workflow.actions.map(\.summary),
            "note": "Dry run — nothing was changed: no tags, no seen-ring updates, no llm calls, no receipts.",
        ]
        let cap = Self.effectiveApplyCap(scope: scope)
        if let note = Self.capDisclosureNote(matched: matched, cap: cap) {
            result["would_apply_to"] = min(matched, cap)
            result["apply_note"] = "apply_workflow with this scope would " + note
        }
        if workflow.hasLLMActions {
            result["llm_note"] = "Model outputs aren't simulated in preview — templates that use them show their fallback."
        }
        if !workflow.enabled {
            result["apply_requires"] = "apply_workflow needs this workflow enabled first — the user enables it in Settings ▸ Workflows, or tells you to (then call enable_workflow with confirm)."
        }
        return json(result)
    }

    private static func applyWorkflow(_ args: [String: Any], state: AppState) async throws -> String {
        guard let idString = args["id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("id (a workflow UUID from list_workflows) is required")
        }
        guard let workflow = state.workflows.first(where: { $0.id == id }) else {
            throw MCPToolError("no workflow with id \(idString)")
        }
        // Consent ruling (WORKFLOWS.md §MCP): apply REQUIRES the workflow be
        // user-enabled — that's where webhook-host and model-call consent
        // are granted. A structured refusal, never a path around that alert.
        if let refusal = Self.applyWorkflowRefusal(for: workflow) { return json(refusal) }
        guard let scope = try parseWorkflowScope(args["scope"], requireBound: true) else {
            throw MCPToolError("scope is required — set at least one of max_messages, newer_than_days, message_ids")
        }
        // The user's explicit yes in conversation, relayed — a named scope
        // alone is no longer the confirmation (delete_nest's confirm idiom).
        guard args["confirm"] as? Bool == true else {
            throw MCPToolError("retroactively applying a workflow acts on the user's existing mail — ask the user, then pass \"confirm\": true")
        }

        let outcome = await state.applyWorkflowRetroactively(workflow, scope: scope)
        var result: [String: Any] = [
            "workflow": workflow.name,
            "matched_in_scope": outcome.matched,
            "applied": outcome.applied,
            "with_failures": outcome.failures,
            "action_tallies": outcome.actionTallies,
            "skipped": outcome.failureTallies,
            "undo": "The user can undo the whole batch with ⌘Z in Vireo.",
        ]
        if let note = Self.capDisclosureNote(matched: outcome.matched, cap: Self.effectiveApplyCap(scope: scope)) {
            result["note"] = note
        }
        if outcome.webhooksCapped { result["webhooks_capped_at"] = AppState.workflowApplyWebhookCap }
        return json(result)
    }

    /// The maintainer's ruling, verbatim: "a model should be able to enable a
    /// workflow and apply it to prior messages, but it must not happen
    /// automatically — the MCP must tell the model it needs to ask the user
    /// first." So: `confirm` is the relayed yes, the blockers come from the
    /// SAME rulebook Settings' toggle runs (`WorkflowEnableRule`), and any
    /// enable that would expand egress consent (webhook host, model budget)
    /// stays Settings-only — MCP can flip on only no-new-grant shapes.
    private static func enableWorkflow(_ args: [String: Any], state: AppState) throws -> String {
        guard let idString = args["id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("id (a workflow UUID from list_workflows) is required")
        }
        guard let workflow = state.workflows.first(where: { $0.id == id }) else {
            throw MCPToolError("no workflow with id \(idString) — see list_workflows")
        }
        guard args["confirm"] as? Bool == true else {
            throw MCPToolError("enabling a workflow starts standing automation on the user's live mail — relay its summary, get their explicit yes in conversation, then pass \"confirm\": true. Never pass confirm preemptively.")
        }
        if workflow.enabled {
            return json([
                "status": "already enabled",
                "workflow": workflow.name,
                "note": "No change — \"\(workflow.name)\" was already running.",
            ])
        }
        let blockers = WorkflowEnableRule.blockers(for: workflow,
                                                   authorizedHosts: state.authorizedWebhookHosts)
        if blockers.emptyActions {
            throw MCPToolError("\"\(workflow.name)\" has no actions — there is nothing to enable. Add actions with upsert_workflow first.")
        }
        if blockers.needsNewerVireo {
            throw MCPToolError("\"\(workflow.name)\" uses features this Vireo doesn't understand (it was written by a newer version) — it can't be enabled here or in Settings until Vireo is updated.")
        }
        if blockers.needsConsent {
            // Enabling that expands egress consent stays Settings-only: the
            // human sees the consent alert (what leaves, where, how much).
            var refusal: [String: Any] = [
                "refused": true,
                "reason": "Enabling \"\(workflow.name)\" needs a consent grant this tool cannot make.",
                "next_step": "These grants are made in Vireo → Settings → Workflows at enable time — the app shows the user exactly what would leave the machine. MCP cannot grant them.",
            ]
            if !blockers.missingHosts.isEmpty {
                refusal["webhook_consent_needed"] = blockers.missingHosts
            }
            if blockers.needsLLMBudget { refusal["llm_consent_needed"] = true }
            return json(refusal)
        }
        var w = workflow
        w.enabled = true
        w.pendingReview = false
        state.updateWorkflow(w)   // primes the watermark silently — no retroactive firing
        return json([
            "status": "enabled",
            "workflow": w.name,
            "summary": w.summary,
            "note": "Runs on NEW matching mail from now on — nothing retroactive happened. apply_workflow can now run it over existing matches, after asking the user.",
        ])
    }

    /// Turning automation OFF is the conservative direction — no confirm.
    /// Routed through `updateWorkflow` so the disable drops the workflow's
    /// watermark (`workflowState.drop`): re-enabling re-primes, and the
    /// disabled stretch never fires retroactively.
    private static func disableWorkflow(_ args: [String: Any], state: AppState) throws -> String {
        guard let idString = args["id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("id (a workflow UUID from list_workflows) is required")
        }
        guard let workflow = state.workflows.first(where: { $0.id == id }) else {
            throw MCPToolError("no workflow with id \(idString) — see list_workflows")
        }
        guard workflow.enabled else {
            return json([
                "status": "already disabled",
                "workflow": workflow.name,
                "note": "No change — \"\(workflow.name)\" wasn't running.",
            ])
        }
        var w = workflow
        w.enabled = false
        state.updateWorkflow(w)
        return json([
            "status": "disabled",
            "workflow": w.name,
            "note": "It stops firing immediately. Mail it already acted on is untouched; the user (or you, with their yes) can re-enable it any time.",
        ])
    }

    /// Whether `apply_workflow` refuses a workflow outright (WORKFLOWS.md
    /// §MCP consent ruling): apply requires the workflow be user-enabled,
    /// full stop — a structured reply an agent can relay verbatim, never a
    /// thrown error to parse. `nil` = not refused. Pure, so the decision
    /// itself is unit-tested without a live AppState/notmuch harness.
    static func applyWorkflowRefusal(for workflow: Workflow) -> [String: Any]? {
        guard !workflow.enabled else { return nil }
        return [
            "refused": true,
            "reason": "\"\(workflow.name)\" isn't enabled yet.",
            "next_step": "The user enables it in Vireo → Settings → Workflows — or tells you to, in which case call enable_workflow (confirm required; webhook-host and model-call consent stays in Settings). apply_workflow can't run a workflow that isn't enabled.",
        ]
    }

    /// The effective per-run ceiling a scope leaves in place: a narrower
    /// `max_messages` if given, else the standing apply cap — always clamped
    /// to it. Shared by `test_workflow`'s "would apply to" preview and
    /// `applyWorkflowRetroactively`'s own cap math, so the two never drift.
    static func effectiveApplyCap(scope: WorkflowApplyScope?) -> Int {
        min(scope?.maxMessages ?? AppState.workflowApplyCap, AppState.workflowApplyCap)
    }

    /// The "silent truncation is forbidden" disclosure (WORKFLOWS.md §MCP):
    /// shared wording for `test_workflow`'s `apply_note` and
    /// `apply_workflow`'s `note` — a scope matching more than the effective
    /// cap always says so explicitly, in the same words, never silently.
    /// `nil` when nothing was truncated (no note needed).
    static func capDisclosureNote(matched: Int, cap: Int) -> String? {
        guard matched > cap else { return nil }
        return "matched \(matched), acting on the newest \(cap) (the \(cap)-message apply cap)."
    }

    /// Parse an MCP `scope` argument into a `WorkflowApplyScope` — shared by
    /// `test_workflow` (optional: an omitted scope means "the whole
    /// condition × trigger slice") and `apply_workflow` (`requireBound`:
    /// Matt's ruling that an apply always names its scope explicitly, never
    /// "everything that matches" silently). Caps CLAMP rather than reject —
    /// an agent naming max_messages: 50000 gets the real ceiling back in the
    /// response, not an error. `static` (not `private`) — the parsing rules
    /// are unit-tested directly (`MCPToolsWorkflowScopeTests`).
    static func parseWorkflowScope(_ raw: Any?, requireBound: Bool) throws -> WorkflowApplyScope? {
        guard let dict = raw as? [String: Any] else {
            if requireBound {
                throw MCPToolError("scope is required — set at least one of max_messages, newer_than_days, message_ids")
            }
            return nil
        }
        var scope = WorkflowApplyScope()
        if let raw = dict["max_messages"] {
            guard let n = raw as? Int, n > 0 else { throw MCPToolError("scope.max_messages must be a positive integer") }
            scope.maxMessages = min(n, AppState.workflowApplyCap)
        }
        if let raw = dict["newer_than_days"] {
            guard let d = raw as? Int, d > 0 else { throw MCPToolError("scope.newer_than_days must be a positive integer") }
            scope.newerThanDays = d
        }
        if let raw = dict["message_ids"] {
            guard let ids = raw as? [String] else { throw MCPToolError("scope.message_ids must be an array of strings") }
            let clean = ids.filter { !$0.isEmpty }
            guard !clean.isEmpty else { throw MCPToolError("scope.message_ids must not be empty") }
            scope.messageIDs = clean
        }
        guard !scope.isEmpty else {
            throw MCPToolError("scope needs at least one of max_messages, newer_than_days, message_ids")
        }
        return scope
    }

    /// The model grant an MCP upsert may carry forward (pure, tested): the
    /// stored budget survives ONLY when every llm action is byte-identical to
    /// the existing workflow's — an agent can propose or rewrite prompts, but
    /// any change to what would be sent to the model routes the human back
    /// through the consent alert at enable. The payload's own llmBudget is
    /// never consulted: agents cannot self-grant.
    nonisolated static func carriedLLMBudget(new: Workflow, existing: Workflow?) -> Int? {
        new.llmActions == (existing?.llmActions ?? []) ? existing?.llmBudget : nil
    }

    /// Decode a workflow from a tools/call JSON object via the same tolerant
    /// Codable path config.json uses — one schema, one truth.
    // main-actor I/O: in-memory JSON of one workflow — no file is touched.
    private static func decodeWorkflow(_ dict: [String: Any]) throws -> Workflow {
        let data = try JSONSerialization.data(withJSONObject: dict)
        do { return try JSONDecoder().decode(Workflow.self, from: data) }
        catch { throw MCPToolError("workflow does not decode: \(error)") }
    }

    // main-actor I/O: in-memory JSON of one workflow — no file is touched.
    private static func encodedDictionary(_ workflow: Workflow) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(workflow),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    // MARK: - 0.0.39 surface completion (raw source, folders, reminders, drafts, run-on-selection)

    private static func rawMessage(_ args: [String: Any], state: AppState) async throws -> String {
        guard let mid = args["message_id"] as? String, !mid.isEmpty else {
            throw MCPToolError("message_id is required")
        }
        guard let content = await state.rawSource(forMessageID: mid) else {
            throw MCPToolError("no readable file for message \(mid)")
        }
        // Agents need headers + structure, not megabytes of base64 — cap well
        // below the app's raw-view cap and say so.
        let cap = 200_000
        let truncated = content.isTruncated || content.text.count > cap
        return json([
            "message_id": mid,
            "byte_count": content.byteCount,
            "truncated": truncated,
            "source": String(content.text.prefix(cap)),
        ])
    }

    private static func account(_ address: String, state: AppState) throws -> Account {
        guard let account = state.accounts.first(where: { $0.address.caseInsensitiveCompare(address) == .orderedSame }) else {
            throw MCPToolError("no account with address \(address) — see list_mailboxes")
        }
        return account
    }

    private static func manageFolder(_ args: [String: Any], state: AppState) async throws -> String {
        guard let action = args["action"] as? String else { throw MCPToolError("action is required") }
        let account = try account(args["account"] as? String ?? "", state: state)
        func resolveFolder() throws -> MailFolder {
            guard let path = args["folder"] as? String,
                  let folder = state.folderStore.folders(forAccountID: account.id)
                      .first(where: { $0.relativePath == path }) else {
                throw MCPToolError("folder not found — pass a relative path from list_mailboxes (the folder cache may still be warming; retry once)")
            }
            return folder
        }
        switch action {
        case "create":
            guard let name = args["name"] as? String, !name.isEmpty else { throw MCPToolError("name is required") }
            guard let path = FolderStore.validatedFolderPath(name) else {
                throw MCPToolError("\"\(name)\" isn't a usable folder name — no empty path segments, \"..\", or the maildir names cur/new/tmp")
            }
            state.folderStore.createFolder(in: account, named: path)
            return json(["ok": true, "created": path,
                         "note": path.contains("/")
                             ? "created locally and on the server (subscribed), nested under \(path.split(separator: "/").dropLast().joined(separator: "/"))"
                             : "created locally and on the server (subscribed)"])
        case "rename":
            guard let name = args["name"] as? String, !name.isEmpty else { throw MCPToolError("name is required") }
            let folder = try resolveFolder()
            guard folder.common == nil else { throw MCPToolError("system folders can't be renamed") }
            state.folderStore.renameFolder(folder, to: name)
            return json(["ok": true, "renamed": folder.relativePath, "to": name])
        case "empty", "delete":
            guard args["confirm"] as? Bool == true else {
                throw MCPToolError("\(action) is not undoable — ask the user, then pass \"confirm\": true")
            }
            let folder = try resolveFolder()
            if action == "empty" {
                // Non-recursive, matching what emptyMailbox actually expunges.
                let count = await state.folderStore.folderMessageCount(folder)
                state.folderStore.emptyFolder(folder)
                return json(["ok": true, "emptied": folder.relativePath, "messages_removed": count,
                             "note": "subfolders are not affected"])
            }
            // DELETE takes the subtree, so the receipt has to count it that way.
            let subfolders = state.folderStore.subfolderCount(folder, accountID: account.id)
            let count = await state.folderStore.folderMessageCount(folder, recursive: true)
            // A REDUNDANT, empty role folder is deletable; the one the account
            // relies on is not. (The old `common == nil` guard refused both.)
            if let refusal = FolderStore.deletionRefusal(
                folder, in: state.folderStore.folders(forAccountID: account.id),
                messageCount: count) {
                throw MCPToolError(refusal)
            }
            state.folderStore.deleteFolder(folder)
            return json(["ok": true, "deleted": folder.relativePath,
                         "sub_labels_removed": subfolders, "messages_removed": count])
        default:
            throw MCPToolError("unknown action: \(action)")
        }
    }

    private static func listReminders(state: AppState) throws -> String {
        let rows: [[String: Any]] = state.reminders.items
            .sorted { $0.fireDate < $1.fireDate }
            .map { r in
                ["reminder_id": r.id.uuidString, "kind": r.kind.rawValue,
                 "message_id": r.messageID, "subject": r.subject, "sender": r.sender,
                 "fires_at": iso.string(from: r.fireDate)]
            }
        return json(["reminders": rows, "count": rows.count])
    }

    private static func setReminder(_ args: [String: Any], state: AppState) async throws -> String {
        guard let mid = args["message_id"] as? String, !mid.isEmpty else {
            throw MCPToolError("message_id is required")
        }
        guard let kind = args["kind"] as? String, ["snooze", "reminder"].contains(kind) else {
            throw MCPToolError("kind must be snooze or reminder")
        }
        let fireDate: Date
        if let at = args["at"] as? String {
            guard let parsed = iso.date(from: at) else { throw MCPToolError("at must be ISO8601 (e.g. 2026-07-14T09:00:00Z)") }
            fireDate = parsed
        } else if let minutes = args["in_minutes"] as? Int, minutes > 0 {
            fireDate = Date().addingTimeInterval(TimeInterval(minutes) * 60)
        } else {
            throw MCPToolError("pass `at` (ISO8601) or `in_minutes`")
        }
        guard fireDate > Date() else { throw MCPToolError("the fire time is in the past") }
        // The banner needs subject/sender — resolve them the way the UI does.
        let summary = try await state.notmuch.search(.freeText("thread:{\(NotmuchClient.idTerm(mid))}"),
                                                     limit: 1, offset: 0, includeSnoozed: true).first
        guard let summary else { throw MCPToolError("no conversation found for \(mid)") }
        if kind == "snooze" {
            state.snoozeThread(messageID: mid, until: fireDate,
                               subject: summary.subject, sender: summary.authors)
        } else {
            state.remindThread(messageID: mid, at: fireDate,
                               subject: summary.subject, sender: summary.authors)
        }
        return json(["ok": true, "kind": kind, "message_id": mid,
                     "fires_at": iso.string(from: fireDate),
                     "note": kind == "snooze" ? "conversation leaves the Inbox until then" : "conversation stays put; a banner fires"])
    }

    private static func cancelReminder(_ args: [String: Any], state: AppState) throws -> String {
        guard let idString = args["reminder_id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("reminder_id (a UUID from list_reminders) is required")
        }
        guard let reminder = state.reminders.items.first(where: { $0.id == id }) else {
            throw MCPToolError("no pending reminder with id \(idString)")
        }
        state.cancelReminder(reminder)
        return json(["ok": true, "cancelled": reminder.kind.rawValue, "subject": reminder.subject])
    }

    // MARK: - sync_now (the ↻ button as an awaitable tool)

    /// Run — or join — a full sync and report when it's done. One of the
    /// sanctioned sync triggers (ARCHITECTURE.md "Rules for new features" #3):
    /// an explicit user-driven flow relayed by an agent, awaiting the SAME
    /// serialized chain as the timer/↻/doorbell, never a parallel pass.
    ///
    /// Full passes only, deliberately: `syncScoped` exists but is INBOX-only
    /// and silently coalesces into imminent/pending full passes, so a
    /// per-account arg would lie about what actually ran — skipped for v1.
    ///
    /// Joining an in-flight chain (`pendingSync`) instead of queuing another
    /// keeps an eager agent from stacking redundant mbsync runs behind the one
    /// already answering its question. `mailArrived` increments only when
    /// indexing actually changed something, so before/after is a boolean-grade
    /// "new mail" signal — the sync path keeps no per-message counts.
    private static func syncNow(state: AppState) async -> String {
        let before = state.mailArrived
        let started = Date()
        if let inFlight = state.syncEngine.pendingSync {
            await inFlight.value
        } else {
            await state.syncEngine.sync().value
        }
        let failure: String? = {
            if case .failed(let message) = state.syncEngine.status { return message }
            return nil
        }()
        var result: [String: Any] = [
            "ok": failure == nil,
            "status": failure.map { "failed: \($0)" } ?? "synced",
            "new_mail": state.mailArrived > before,
            "elapsed_seconds": Int(Date().timeIntervalSince(started)),
        ]
        if let last = state.syncEngine.lastSyncDate { result["last_sync"] = iso.string(from: last) }
        return json(result)
    }

    /// Every draft the app knows: the open composer, minimized pills, windowed
    /// composers, the scheduled-send engine's live mirror, and the persisted
    /// store — deduped by id (live wins). The engine's instances MUST be in
    /// the live set: a scheduled draft surfacing as its store COPY would let
    /// open_draft stale the engine's mirror (same object graph rule as the
    /// composer's own paths).
    private static func allDrafts(state: AppState) -> [ComposeDraft] {
        var seen = Set<UUID>()
        var out: [ComposeDraft] = []
        let live = [state.composeDraft].compactMap { $0 } + state.minimizedDrafts
            + Array(state.windowedDrafts.values) + state.scheduledSends.drafts
        for d in live + state.draftStore.loadAll() where !d.isEmpty && seen.insert(d.id).inserted {
            out.append(d)
        }
        return out
    }

    private static func listDrafts(state: AppState) throws -> String {
        let rows: [[String: Any]] = allDrafts(state: state).map { d in
            // Parked (sendError set) outranks scheduled: a parked failure is
            // never auto-refired — Send Now in the Scheduled nest is the
            // deliberate retry, so the agent must see it as needing the user.
            // Edge, accepted: a draft MID-FIRE has scheduledAt claimed nil
            // (the crash-safety claim before the 5s hold), so it can briefly
            // read as a plain "draft" here.
            var row: [String: Any] = [
                "draft_id": d.id.uuidString,
                "subject": d.subject.isEmpty ? "(no subject)" : d.subject,
                "to": d.to.map(rfc), "cc": d.cc.map(rfc),
                "kind": d.sendError != nil ? "parked"
                        : (d.scheduledAt != nil ? "scheduled" : "draft"),
            ]
            if let fireDate = d.scheduledAt { row["scheduled_for"] = iso.string(from: fireDate) }
            if let failure = d.sendError { row["send_failure"] = failure; row["parked"] = true }
            if !d.attachments.isEmpty { row["attachments"] = d.attachments.map(\.filename) }
            return row
        }
        // The engine's live mirror, not AppState's @Published sidebar count —
        // that equality-guarded mirror is armed only in startAutoSync, so the
        // engine is the always-fresh truth the badge itself follows.
        return json(["drafts": rows, "count": rows.count,
                     "scheduled_count": state.scheduledSends.drafts.count])
    }

    private static func draft(_ args: [String: Any], state: AppState) throws -> ComposeDraft {
        guard let idString = args["draft_id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("draft_id (a UUID from list_drafts) is required")
        }
        guard let draft = allDrafts(state: state).first(where: { $0.id == id }) else {
            throw MCPToolError("no draft with id \(idString)")
        }
        return draft
    }

    private static func openDraft(_ args: [String: Any], state: AppState) throws -> String {
        let d = try draft(args, state: state)
        // A scheduled draft opens through the engine's own path: the entry
        // stays booked (fires defer while it's open — the 2026-07-30 ruling
        // that editing keeps the schedule), and the composer gets the
        // engine's OWN instance, never a store copy that would stale the
        // running mirror.
        if state.scheduledSends.drafts.contains(where: { $0.id == d.id }) {
            state.openScheduledDraft(d.id)
            return json(["ok": true, "opened": d.subject.isEmpty ? "(no subject)" : d.subject,
                         "scheduled": true,
                         "note": "the draft is in the composer WITH ITS SCHEDULE INTACT — the send stays booked and defers while open; Send Now / Cancel Send live in the composer footer, for the user"])
        }
        state.reopen(d)
        return json(["ok": true, "opened": d.subject.isEmpty ? "(no subject)" : d.subject,
                     "note": "the draft is in the composer for the user to review — nothing was sent"])
    }

    private static func discardDraft(_ args: [String: Any], state: AppState) throws -> String {
        guard args["confirm"] as? Bool == true else {
            throw MCPToolError("discarding is not undoable — ask the user, then pass \"confirm\": true")
        }
        let d = try draft(args, state: state)
        state.discard(d)
        return json(["ok": true, "discarded": d.subject.isEmpty ? "(no subject)" : d.subject])
    }

    private static func runWorkflow(_ args: [String: Any], state: AppState) async throws -> String {
        guard let idString = args["id"] as? String, let id = UUID(uuidString: idString) else {
            throw MCPToolError("id (a workflow id from list_workflows) is required")
        }
        guard let workflow = state.workflows.first(where: { $0.id == id }) else {
            throw MCPToolError("no workflow with id \(idString)")
        }
        // Same consent stance as apply_workflow: the user enables in Settings,
        // where webhook-host and model-call consent live. No path around it here.
        guard workflow.enabled else {
            throw MCPToolError("workflow “\(workflow.name)” isn't enabled — the user enables it in Settings ▸ Workflows (that's also where webhook/model consent is granted)")
        }
        guard !workflow.needsNewerVireo else {
            throw MCPToolError("workflow “\(workflow.name)” uses features this Vireo doesn't have")
        }
        guard let ids = args["message_ids"] as? [String], !ids.isEmpty else {
            throw MCPToolError("message_ids is required")
        }
        // Manual runs act on whole conversations, like the app's Run on
        // selection — resolve the messages' threads first.
        let selector = AppState.idSelector(ids)
        let threads = try await state.notmuch.search(.freeText(selector), limit: ids.count,
                                                     offset: 0, includeSnoozed: true)
        guard !threads.isEmpty else { throw MCPToolError("none of those message ids resolve to conversations") }
        let outcome = await state.runWorkflowOnSelection(workflow, threadIDs: threads.map(\.threadID))
        return json([
            "ok": true, "workflow": workflow.name,
            "conversations": threads.count,
            "messages_acted_on": outcome.applied,
            "messages_with_failures": outcome.failures,
            "truncated": outcome.truncated,
            "webhooks_capped": outcome.webhooksCapped,
            "note": "undoable in Vireo as one group (⌘Z); manual runs are repeatable by design",
        ])
    }

    /// Pretty JSON for tool output — structured enough for agents, readable
    /// enough for humans eyeballing a transcript.
    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
