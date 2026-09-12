# Workflows — a guide

Workflows are how you tell Vireo "when mail like this shows up, do this" — without
writing a rule engine yourself. You can build one by hand in Settings ▸
Workflows, or just ask Claude (or another AI agent connected through Vireo's
MCP server) to write it for you in plain English.

For the exact data model, semantics, and decision history, see
[WORKFLOWS.md](WORKFLOWS.md) (the implementation spec). This page is the
how-to.

## The trust model, in one paragraph

A workflow an agent creates always arrives **switched off**, badged "Needs
review," in Settings ▸ Workflows. Nothing runs until you read the
plain-English summary and say yes — by flipping it on in Settings, or by
telling the agent to turn it on in chat (the agent must relay the summary,
get your explicit yes, and only then call the enable tool — it's built to
refuse a preemptive enable). Same as "an agent can never send mail on your
behalf." Once a workflow can reach outside your Mac (a webhook, or the
assistant model), turning it on always goes through Settings: the app asks
you, once, exactly what leaves, where it goes, and how much — an agent can
never make that grant — and you can revoke it at any time by disabling the
workflow. And your explicit not-spam click always outranks a workflow rule:
a workflow's Mark spam quietly skips any message you've rescued yourself.

## Triggers — when a workflow fires

Set in the workflow editor's trigger picker (Settings ▸ Workflows):

| Picker label | Fires when… |
|---|---|
| **Email is received** | New mail matching your condition arrives (the default) |
| **Email is sent** | A copy of mail *you* sent matches the condition — good for auto-filing or follow-up tracking on outbound mail |
| **Every day at a time** | Once a day, at a time you set, Vireo re-**Find**s everything currently matching the condition and acts on it — a sweep, not an arrival watch. The condition editor even relabels itself "Find" for this trigger, and the preview pane says "What today's 17:00 run would find and act on." Good for retention rules ("archive read newsletters older than 7 days, nightly") and digests. |
| **A reminder fires** | A "Remind Me" or a snooze wakes up and the reminded message matches the condition — the escalation trigger ("a reminder on mail from the client fires → also ping the webhook that pages me"). If you re-snooze and it wakes again, it can escalate again — that's the point, not a bug. |

There's also a fifth way to run a workflow that isn't a trigger at all:
**"Run Workflow ▸"** on the message-list right-click menu runs any workflow
— enabled or not — on whatever messages you've selected, ignoring the
condition entirely. It's a manual macro: select some mail, pick a workflow,
it acts on exactly what you selected. A disabled workflow with actions is
exactly "a macro that never fires on its own" — a safe way to try a workflow
before trusting it to run automatically. Running the same workflow twice on
the same selection acts twice (no "already ran this" tracking, on purpose).

## The condition — the same search you already know

A workflow's condition is a normal Vireo search query — `from:*@example.com
is:unread`, the same syntax the search bar and Nests use. If you're not sure
what a condition matches, paste it into the search bar and look. Every
trigger except "A reminder fires" (which is scoped to the one message that
woke) and "Run Workflow ▸" (which is scoped to your selection) evaluates this
condition to decide what to act on.

One safety rail: **a condition never matches mail sitting in your Trash or
Spam folders** — a broad workflow can't drag deleted or spam-filed messages
back out. If you *want* a workflow to reach in there, say so in the
condition: name a folder (`folder:…`), scope with `in:trash` / `in:spam`
("only mail in that place"), or add `with:trash` / `with:spam` ("normal
search, but include the mail that's usually hidden"). The same terms work in
the search bar and in Nests — `from:boss@example.com with:spam` makes a Nest
that keeps showing an important sender even when the spam filter eats their
mail.

## Actions — what a workflow does

Actions run in order, on the messages the trigger found. All the basics ride
the exact same code path as clicking the buttons yourself, so undo, spam
training, and the activity log all keep working:

| Action | What it does |
|---|---|
| Move to folder | Real server-side move, undoable. Use a slash for a sub-folder: `Work/Clients` |
| Add to folder | Files the message in a folder **without moving it** — it stays in the Inbox (or wherever it is) and gains a second home. One message can be in several folders at once; this is what Gmail calls a label |
| Remove from folder | Takes it out of one folder and leaves the rest. It never loses a message: if that folder was the only place a message lived, it moves to Archive instead of vanishing, and the undo toast tells you |
| Archive / Trash / Mark spam / Mark read / Flag | The usual triage verbs — mark spam trains the filter like a click |
| Add/remove tags | Power-user notmuch tags — feeds Nests and searches |
| Notify | Posts a Vireo notification, with your template rendered in |
| Set a reminder | `2h` (also `30m`, `1d`), or at a specific time |
| Webhook | POSTs a templated body to a URL — Slack, Home Assistant, ntfy, n8n, anything that takes an HTTP POST |
| **Ask model** | Sends a templated prompt to your configured assistant (Settings ▸ Assistant) and gets an answer back for later actions to use |

**Ask model — the consent and budget story.** This is the one action that
calls out to an LLM. The first time you enable a workflow that has an "Ask
model" step, Vireo asks you once, plainly: *"Allow 'Invoice due dates' to use
your assistant model?"* — naming exactly what leaves (whatever fields the
prompt names; if it names the full message body, the alert says so), where it
goes (your configured assistant — an endpoint you run, or on-device Apple
Intelligence, in which case nothing leaves your Mac), and how many calls a
day it's allowed (50 by default, and you can change the number right there,
1–500).
That daily number **is** the consent — no budget means the action refuses to
run, the same way an unauthorized webhook host refuses. Spend resets every
day, survives you toggling the workflow off and on, and if an agent later
changes what the prompt asks for, the approval is cleared and you're asked
again (your own edits in Settings keep the grant — you're the one who gave
it; removing the last Ask-model step revokes it). When the budget runs out
for the day, the action just skips quietly (logged, never a notification
storm) until tomorrow.

An "Ask model" action can't invent a folder to file mail into or a tag to
apply out of thin air — if a later action uses the model's answer to choose a
folder, the "Ask model" step has to declare the allowed choices up front (so
the model picks from a list, it doesn't freehand one).

## Template variables — the vocabulary

Any text field in an action (a notify body, a webhook body, a tag name, a
reminder time) can use these, filled in from the real message when the
workflow fires:

- `{{subject}}`, `{{from}}`, `{{fromAddress}}`, `{{to}}`, `{{date}}`
- `{{snippet}}` — the first ~200 characters of the message, plain text
- `{{summary}}` — the assistant's one-line summary, if you have summaries on
- `{{body}}` — the full message, plain text, up to ~8,000 characters. This is
  the one variable that sends the whole message somewhere — used deliberately
  (an "Ask model" prompt, or a webhook that needs full context)
- `{{llm.field}}` — an answer from an earlier "Ask model" action in the same
  workflow, addressed by the field name you gave it (e.g. `{{llm.dueDate}}`).
  Empty until that action runs.
- `{{count}}` / `{{matches}}` — only have values on a scheduled or batched
  run: how many messages matched, and their subjects (one per line, capped at
  10). Empty on a single live arrival.

**Fallback chains:** `{{summary|snippet}}` renders the summary if one exists,
otherwise falls back to the snippet — handy since summaries take up to 45
seconds to generate and a chain never leaves you with a blank notification.

## Seeing what your workflows did

Every firing writes a receipt: which workflow, which message, what each action
did, and what failed or skipped (a spent model budget, a closed gate, a
message you'd marked not-spam). Two places to read them:

- **The Workflow activity tab in the assistant panel** (the panel toggles from
  the sidebar's Assistant row) — the full stream, every workflow, newest
  first. **It's context-aware:** with a message selected in the list, the tab
  shows just that conversation's receipts — "what touched this email" — with a
  **Show All** button to widen back out. Filter by workflow, flip **Problems
  only** to see just failures and skips, or type to search subjects, senders,
  and action text. Click a receipt for the full record — every action line,
  the run id, the origin (arrival, apply, scheduled, manual, reminder) — and
  **Open Message** to jump to the mail itself (if it's since been deleted, the
  receipt says so instead).
- **Settings ▸ Workflows** — each workflow's editor shows its own last few
  receipts inline ("Recent activity"), with a "View all activity" shortcut to
  the panel tab.

Receipts are a trail, not an archive: Vireo keeps the last 500 operations and
prunes the oldest.

## Worked examples

### 1. The daily unread count

*Matt's own workflow.* Trigger: **Every day at a time**, 6:00 PM. Condition:
`is:unread date:today`. One action:

- **Notify**: `You have {{count}} unread emails from today`

Every evening at 6, Vireo re-Finds everything unread from today and posts one
notification with the real count filled in.

### 2. Invoice due-date extraction, then a reminder

Trigger: **Email is received**. Condition: `from:billing OR subject:invoice`.
Actions, in order:

1. **Ask model** — prompt: *"What is the due date on this invoice?"* —
   declares one output field, `dueDate` (instructed as "the due date, as
   YYYY-MM-DD").
2. **Set a reminder** — at `{{llm.dueDate}}`.
3. **Add tag** — `invoice`.

The model reads the invoice, extracts the date, and the reminder is set for
exactly that day — extract-then-act in one workflow, no copy-pasting a date
into your calendar by hand.

### 3. Newsletter digest with a model-written summary

Trigger: **Every day at a time**, 8:00 AM. Condition: `tag:newsletter
is:unread`. Actions:

1. **Ask model**, scoped to the whole run (not per-message) — prompt: *"Summarize
   today's newsletters in three bullet points."* This makes exactly ONE model
   call for the entire run, not one per newsletter.
2. **Notify** — body: `{{llm}}`

One notification each morning with a real digest, one model call no matter
how many newsletters showed up.

### 4. Auto-file sent mail by recipient

Trigger: **Email is sent**. Condition: `to:*@lakecountryschool.org`. Action:

- **Move to folder** — `School`

Every reply you send to the school lands filed in the School folder
automatically — the mirror image of a "file incoming mail from X" workflow,
but watching what you send instead of what arrives.

### 5. The Claude/MCP flow — building and running a workflow through an agent

This is the flow behind "hey Claude, sort my school mail" — three MCP calls,
matching Matt's own ruling on how this should feel: *"I would want to ask
Claude what would be affected if I ran the workflow it made, and then if it
says '23 messages over the last 4 days' then I want to ask it for a preview
(dry run) and then allow it to run the workflow."*

1. Claude drafts a condition and calls **`test_workflow`** (no scope) — a
   read-only dry run that answers "what would this affect?": a total match
   count, a day-by-day breakdown, and a small sample of real matches. No mail
   is touched.
2. Claude calls **`upsert_workflow`** to create it. It's saved **disabled**,
   badged "Needs review." Claude relays the plain-English summary.
3. You say yes — either by flipping it on in Settings ▸ Workflows, or by
   telling Claude "turn it on," after which it calls **`enable_workflow`**
   (the tool refuses unless Claude passes `confirm: true`, which it may only
   do after your explicit yes). If the workflow needs a webhook host or a
   model budget, only Settings can grant that — Claude gets a refusal that
   says so, and you approve it in the app, which shows you exactly what
   would leave your Mac. Enabling never touches existing mail.
4. Claude calls **`test_workflow`** again, this time with a `scope` (e.g. "the
   last 30 days") — the exact dry run for what it's about to apply.
5. You give the go-ahead, and Claude calls **`apply_workflow`** with that
   same scope and `confirm: true` — it runs for real, for exactly that
   bounded set, logged and undoable as one ⌘Z.

An agent can never skip straight to step 5: `apply_workflow` refuses outright
if the workflow isn't enabled yet, refuses without your relayed `confirm`,
and a `scope` is mandatory — there's no "apply to everything" without you
having seen the number and said yes first.
