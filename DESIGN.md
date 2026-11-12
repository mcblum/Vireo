# Vireo Design Standards

Conventions every contributor (human or AI) follows so the app feels consistent.

> **Building UI? Start with [STYLEGUIDE.md](./STYLEGUIDE.md)** — the canonical
> component catalog (every reusable button/pill/row/input, with specs). Reuse a
> component, stay consistent, and if you need something new, **spec it there
> first**. This file covers the broader conventions below.

## Design principles (the north star)

Vireo is **modern, sparse, and calm** — a serious tool with one light-hearted
thread running through it (the bird). When a decision isn't covered by a concrete
rule elsewhere in this file, these principles decide:

1. **Sparse by default.** Whitespace does the layout work; chrome earns its place.
   Every new control, divider, badge, or label starts from "no" — the default
   answer to "should we also show…" is no. One brand accent (`Theme.accent`) plus
   one warm pop (`Theme.flag` amber); everything else neutral. Hierarchy comes
   from typography (weight/size), not from boxes and borders.
2. **Modern macOS-native.** Vireo should feel like it shipped with this year's
   macOS: system materials, native menus/alerts/spacing rhythms, dark mode
   everywhere. Custom chrome exists only where a system control genuinely can't do
   the job — and then it lives in `UI/` with a STYLEGUIDE entry.
3. **Instant is a design feature.** Optimistic UI, fixed-height native tables, no
   spinner for work that's effectively instant. A design that requires the user to
   wait is the wrong design.
4. **The bird is a light touch, never a theme park.** The brand bird appears at
   rare, deliberate moments — launch, empty states, a hover easter egg — and is
   always decorative, never functional:
   - **At most one bird moment per surface.** (The reader's bird-on-wire and the
     list's empty nest are deliberately different art so two panes never show the
     same bird side by side.)
   - **Never in the everyday path.** No bird iconography in toolbars, buttons,
     menus, badges, or anything the user clicks. Triage and chrome stay neutral.
   - **No cute copy.** Bird visuals pair with plain, factual text ("No message
     selected"). The cuteness is the bird, not the writing — no puns, no
     nest/flock/tweet wordplay in UI copy. (Release-note *headlines* are the one
     licensed exception.)
   - **New bird art uses the existing vocabulary** — single-stroke line art,
     `.secondary`-weight strokes, the same grid discipline as `VireoBirdMark` /
     `NestArt`. If a proposed delight element needs a new visual language, it's
     probably off-brand.
5. **Every pixel is accountable.** If a surface can't name the rule or principle
   it follows, it gets redesigned or removed. Consistency beats novelty; the
   STYLEGUIDE catalog beats invention.

## State & data flow (REQUIRED)

`AppState` is the **single source of truth** — one `@MainActor ObservableObject`
store that views read via `@EnvironmentObject`, and the only place persisted
state mutates. That *contract* is permanent. Its *implementation* is not a
monolith: AppState is a thin coordinator over extracted engines, and it must stay
that way — see **"AppState stays spare"** below. Data flows one way:

1. **Views read** state via `@EnvironmentObject` and **dispatch intents** — they
   never mutate the store's arrays. `state.servers.append(…)` in a view is a bug;
   call `state.upsertServer(…)` instead.
2. **The store owns every mutation.** All writes to `servers` / `accounts` /
   `groups` go through `AppState` methods (`upsert…`, `remove…`, `save…`), which
   update the `@Published` state and persist to `config.json` in one place.
   Because the store is `@MainActor`, mutations are guaranteed on the main actor,
   so every screen observing it updates immediately (this is what makes "add a
   server in Settings" reflect everywhere at once).
3. **Side effects live in the store, not the view.** A save that needs a
   connectivity/auth check (`saveServer`, `saveAccount`) runs the check, then
   commits on success and returns a `SaveResult`. The view just dispatches and
   reacts to the result (show status, or offer "Save Anyway" on `.unverified`).

If a view needs to change persisted state, add/extend an `AppState` intent — do
not reach into the published arrays.

## AppState stays spare (REQUIRED)

AppState is the most-observed object in the app (~40 views hold it wholesale via
`@EnvironmentObject`), so **every `@Published` write invalidates most of the
window**. History: the file grew past 4,300 lines, and multiple performance
regressions traced to hot state or heavy work living on the root store. The
remedy is the **numbered-cuts program** — engines extracted one responsibility at
a time on a single consistent pattern (SyncEngine #1, AssistantEngine #2,
TriageEngine #3, FolderStore #4, SpamPipeline #5, OutboxEngine #6, ReminderEngine
#7, ContactStore #8, UnreadCounter #9, UnsubscribeEngine #10, plus
SearchFieldModel, SnippetStore, SelectionModel, UndoModel and MailTicker — the
last three carry the per-click message-selection churn, the undo stack/toast,
and the per-sync `inboxVersion`/`mailArrived` bumps, so a click, a delete or a
finished sync invalidates only their own observers). The rules that keep it spare:

1. **New subsystems start as engines, never as AppState methods.** Build a class
   in `Backend/` (or `App/` for UI-adjacent models) with a **hooks struct** for
   its AppState touchpoints, let it own its state, and inject it as its own
   `environmentObject` (see the wiring in `VireoApp.swift`). Copy the pattern
   from an existing engine verbatim — no DI frameworks.
2. **No new `@Published` on AppState without a written justification** — a
   comment stating why it can't live on an engine. Hot-frequency state (anything
   changing on a timer, per sync tick, per keystroke, or per classification) is
   disqualified outright: it gets its own ObservableObject so its churn
   invalidates only its own observers. This split is why sync progress, search
   typing, unread badges, and LLM activity don't redraw the window.
3. **No I/O on the root store.** Networking, file reads, parsing, and subprocess
   calls are engine work. (The unsubscribe HTTP client that once lived on
   AppState was the cautionary tale — cut #10.)
4. **Pure logic is `nonisolated static` with test pins**, owned by the type whose
   domain it is — not AppState-by-accident. Existing examples:
   `stableQueryText`, `cascadeServerRename`, `notSpamClause`.
5. **`Backend/` never extends AppState.** The Workflows `extension AppState`
   files are legacy being unwound — do not copy that shape. Extensions can't add
   stored properties, so engine state leaks back onto the root and the layer
   boundary becomes a fiction.
6. **Forwarders are good.** Thin AppState wrappers that delegate to engines ARE
   the narrow API that keeps the L0–L3 pipeline contract (ARCHITECTURE.md) in one
   place. Don't flatten them to save lines — line count is not the goal;
   publish-frequency and main-thread hygiene are.
7. **Equality-guard every publish.** A same-value publish is a free window
   invalidation. (Already house style — keep it.)

## Mail operations are events (REQUIRED)

Operations that several layers care about — **mark spam / not-spam, trash, archive,
move** — are an **event stream**, not a chain of direct calls. The operation publishes
a `MailEvent` on `AppState.mailEvents` (a Combine `PassthroughSubject`); independent
listeners subscribe in `subscribeToMailEvents()` and each does its own thing:

- The trainable classifiers learn from a user spam decision (`SpamFilter.train` fans
  it out to every classifier, so bogofilter learns and rules/LLM no-op).
- The assistant reconciles its activity log + inline verdicts + `llm-*` tags, and
  teaches the model when it had disagreed.
- The undo log (`UndoModel` / `UndoableOperation`) records each user op with the
  inverse needed to reverse it (⌘Z). This is the canonical example of the rule paying off:
  Undo was added as **one more `sink`**, not by touching any triage verb. The `.outcome`
  event carries the pre-move `files` (so the source folder resolves) and the destination,
  which is all a subscriber needs to build the inverse.

**Why:** the same operation fires from many triggers — the message-list context menu,
the Assistant panel, the auto-filter — and every listener must react identically no
matter the trigger. So a trigger **publishes**; it must not call the reactions directly.
Adding a new reacting layer (or, one day, a plugin) is just another `sink` — you never
touch the call sites. `MailEventSource` (`.user` / `.automatic` /
`.workflow(name:runID:)`) lets a listener ignore the app's own automatic decisions
(e.g. don't train the filter on the LLM's auto-verdicts — that's a feedback loop);
`.workflow` carries the label + per-run id the undo log uses to group a firing's
batch into one "Undo Workflow …".

When you add a feature that should respond to one of these operations, subscribe to
`mailEvents`; do not wedge a call into the operation.

## Component library (REQUIRED)

Every repeated UI element is a **shared component** — the same input/row/button
looks and behaves identically everywhere. **Never inline a one-off**; if a new
shape is needed, build a component for it in `UI/` and reuse it.

| Component | Use |
|-----------|-----|
| `LabeledField` (`UI/LabeledField.swift`) | The text input. Every form text/secure field. |
| `LabeledPicker` | The dropdown row, matching `LabeledField`'s layout. |
| `HoverRow` (`UI/HoverRow.swift`) | Every settings/list row. |
| `SidebarRow` | Sidebar rows (smart mailboxes, accounts, groups). |
| `HoverIconButton` (`UI/HoverIconButton.swift`) | Toolbar/icon buttons. |
| `TriageButton` (`UI/TriageButton.swift`) | Icon-only triage actions (flag/read/archive/trash/spam) in list rows + reader toolbar — faint chip, hover deepen, hand cursor. |
| `TriageMenu` (`UI/TriageButton.swift`) | A pull-down (e.g. Move to folder) styled identically to `TriageButton`, so menus sit flush in a triage cluster instead of reading as a bare icon. |
| `TextPillButton` (`UI/TextPillButton.swift`) | Small text chip button (assistant chips, "Load all", "Retry") — pill fill, hover bg, hand cursor. |
| `HoverLinkText` (`UI/HoverLinkText.swift`) | Inline text link — plain text, hover underline + hand cursor; for quiet actions where a chip would read as a badge. |
| `VireoBirdMark` (`UI/VireoBird.swift`) | The brand bird (app-icon line art) as animated vector strokes — launch splash, long-running waits. `animated: false` for a static mark; `perch: false` drops the twig/leaf so it can sit on something else. |
| `BirdOnWireEmptyState` (`UI/BirdOnWire.swift`) | The reader pane's empty state — the bird on a wire with a speech bubble ("No message selected"). Not for setup prompts with action buttons. |
| `NestEmptyState` (`UI/EmptyNest.swift`) | The message list's empty state — a line-art empty nest with the message below ("No messages"). Keeps the two panes' empty art distinct. |
| `SearchChipView` (`UI/SearchChipView.swift`) | A structured search token (`field:value`) in the search bar. Click body = flip include↔exclude, ⨯ = remove. Include = accent fill, exclude = red tint + minus. Created via the include/exclude context-menu affordances on senders/domains — anywhere a message property is visible, offer "Mail from / Exclude" items that become chips. |

If you reach for a raw `TextField`, `Toggle`, or hand-rolled row in a view,
stop — use (or extend) the component instead. A `Menu` with a bare `Image` label
violates Rule #0 (no hover/cursor) — use `TriageMenu`.

## Interactive rows & clickable things (REQUIRED)

**Any list of things — accounts, servers, groups, messages, suggestions, menu
items — uses rows where the *entire row* is interactive.** Never make only the
text or only an icon clickable.

Each interactive row MUST:

1. **Full-row hit target** — the whole row responds to clicks/taps
   (`.contentShape(Rectangle())` over the full width), not just the label.
2. **Hover background** — a subtle fill appears on hover (`Color.secondary`
   ~0.12 opacity), fading in over ~0.12s.
3. **Pointer cursor** on hover when the row is tappable (`NSCursor.pointingHand`).
   This is non-negotiable: **anything that does something on click — every list
   row (Inbox/Unread/accounts/groups/…), button, menu trigger — MUST switch to
   the pointing-hand cursor on hover.** (Text inputs use the I-beam instead.)
4. **Selected state** — if the row can be selected, selection shows a **neutral
   grey fill** (`Color.secondary` ~0.30 opacity), NOT an accent fill — custom
   icon colors and the accent unread pill must stay legible on it. **The
   sidebar is the exception (2026-10-02): no fill at all.** Its active row and
   the account/group it sits inside are marked by *contrast* — they stay full
   strength while every other navigable row, in every section, dims
   (`SidebarRowState`, `Theme.sidebarInactiveScopeOpacity` 0.78); hover lifts
   a row back; counts never dim; VoiceOver hears "selected". **Bold is not
   selection** in the sidebar: a bold label means unread mail waits at that
   row (`SidebarCountKind.emphasizesLabel`); the active/scope rows without
   unread read medium (`SidebarRowState.labelWeight`). Exactly ONE row reads
   as selected — never a second, softer fill, a bar or an accent label.
   (Accent fills are still fine for selection surfaces that never host
   colored content — e.g. the message list's native selection. Never
   `Color.accentColor`; see Typography & color.)
5. **Hover-revealed controls** — secondary actions (delete, ⋯ menu) appear on
   hover only, and don't shift layout (reserve their space).

**Use the shared components** rather than re-rolling this:

- `HoverRow` (`UI/HoverRow.swift`) — list rows with optional trailing controls.
- `SidebarRow` (`Features/Sidebar/SidebarRow.swift`) — the sidebar's variant.
- `HoverIconButton` (`UI/HoverIconButton.swift`) — icon buttons (always a faint
  background so the hit box is clear; hover deepens it; pointer cursor).

If you build a new list, build it from `HoverRow`. If a one-off needs the same
feel, factor it into a shared component instead of copying the modifiers.

## Tables (REQUIRED)

**Every table behaves like the message list:** a constant row height, full-width
(side-to-side, edge-to-edge) selection/hover that spans the whole column, and
instant scrolling regardless of row count.

- **Every scrollable list MUST be backed by `NSTableView`** — never SwiftUI
  `List` or `LazyVStack`. Two shared implementations, in
  `Features/MessageList/ThreadTableView.swift` and `NativeList.swift`:
  - **`ThreadTableView`** — the message list. Fixed `rowHeight` (no per-row
    measurement), a flat row model rebuilt *only* when data changes (never on
    selection/scroll), native selection + keyboard. Built for 50k+ rows.
    **A data change is spliced, never `reloadData()`'d** (#18,
    `ThreadListRows.swift`): the new model is diffed against the old by row id
    and applied as row removes/inserts plus in-place reloads of the rows whose
    content changed. `reloadData()` tears down and re-hosts every visible
    SwiftUI cell — 70–100 ms for 20 rows, the 300–850 ms `list: FULL rebuild`
    stalls in the field — whatever the size of the change. A change too big
    to splice (folder switch, re-sort) reconfigures the on-screen cells in
    place instead. Badges, label pills and the read/flag/bell overlays reload
    only the rows whose value moved.
  - **`NativeList<Item, Row>`** — the generic component for every other list
    (assistant activity log, subscriptions). Self-sizes rows to their hosted
    SwiftUI content (fine for small lists), reuses row views, renders full-width.
    Rows aren't table-selectable — each row owns its clicks/hover, so buttons
    inside work. Bump the `version` arg whenever item data changes so it reloads.
  Row **content** is a SwiftUI view hosted in each reused cell, so the look
  matches the rest of the app.
- **Why, so nobody "fixes" it back:** SwiftUI `List` runs automatic diffs you
  can't disable and doesn't reuse cells; `LazyVStack` never frees off-screen
  rows. Both peg the CPU and stutter at scale. `NSTableView` is what Mail/Postbox
  use and what scrolls 50k+ rows in real time. (See
  <https://kean.blog/post/not-list> — same diagnosis and fix.)
- **Selection/hover is full-width** — the highlight runs the entire width of the
  column. The hosted row fills the cell (`.frame(maxWidth: .infinity)`) and draws
  its highlight edge-to-edge; content is padded *inside* it. No inset gutters.
- **Multi-select follows Finder/Mail, and the ⇧-anchor is explicit.** ⌘-click
  toggles the clicked row into/out of the selection wherever it is; ⇧-click
  selects the whole range from the **anchor** — the row of the last plain-click,
  ⌘-click, or arrow-key move — and leaves the anchor put, so successive
  ⇧-clicks all range from that same point (select 1, ⇧-click 4 → 1–4, then
  ⇧-click 5 → 1–5). **Never use `NSTableView.selectedRow` as the anchor**: it's
  just the last-selected index, which makes each ⇧-click range from the previous
  ⇧-click (1–4 then 4–5). The rules live in `ListClickSelection` as pure
  arithmetic so they stay test-pinned (`ListClickSelectionTests`); the table only
  supplies the anchor and applies the result.
- **One click, one selection handler.** A row's hosting view resolves the click
  (`selectFromClick`) and then hands the SAME event to SwiftUI so in-row controls
  fire without a second click. When SwiftUI doesn't consume it, `NSResponder`
  walks that event back down the chain into `PMTableView.mouseDown`, where
  `super` would run NSTableView's **native** selection on it — applied second, so
  it wins. That silently broke both gestures for a release: ⌘ toggled our
  just-added row straight back off (⌘-click "did nothing"), and ⇧ re-ranged from
  AppKit's anchor, which our own `selectRowIndexes` had just reset to the clicked
  row. The table claims each click by `event.eventNumber` and swallows the
  duplicate. **Symptom to recognize:** selection gestures that behave as though
  your code never ran, even though it demonstrably did.
  **Claim ⌘/⇧ clicks ONLY.** A plain click has to reach AppKit: native selection
  agrees with ours there (the one clicked row), and that event is what starts
  `NSTableView`'s mouse-tracking loop — so swallowing it silently killed
  drag-selecting a range by dragging across rows, a gesture no test covers
  because it lives entirely inside AppKit. `ListClickSelection.claimsEvent`
  holds the rule.
- `Form`-based screens (Settings) and the navigation sidebar are not data tables
  and stay as they are.

## Optimistic UI (REQUIRED)

The app must feel **instant**. Decouple a control's feedback from the work it
triggers — the control responds on the very next frame; the work happens after.

- **Immediate control state.** Toggling a filter, selecting a row, flagging a
  message — the button/row reflects the new state synchronously (drive it from
  `@Published`/`@State`, never gate it on an async result).
- **Do work locally when you can.** If a result is derivable from data already in
  memory, compute it in-memory rather than re-querying (e.g. the filter chips
  narrow the loaded list and the message count sums it — no notmuch round-trip,
  so it's instant).
- **Loading state for genuinely-async work only.** When work *does* take time
  (a folder switch / search hitting notmuch), show a skeleton or spinner in the
  affected area — never freeze the UI or block other interaction. Don't show a
  loading state for work that's effectively instant (it just flashes).

## Context menus (REQUIRED)

A right-click triggers the **most specific** context menu for whatever is under
the cursor. If an item has its own menu — an account, a group, a message row —
right-clicking it shows *that item's* menu, never the broader container's. Attach
`.contextMenu` to the item itself; a container's context menu is only for its
empty space (e.g. the sidebar's "New Account / New Group" menu shows only when
you right-click blank sidebar area, not on an account row).

Share the menu items between the right-click `.contextMenu` and any hover ⋯
button so both surfaces stay identical (factor them into a `@ViewBuilder`).

**Message-action labels come from the oracle (0.0.46).** Every state-dependent
decision on a message menu or triage icon — Mark Read/Unread, Flag/Unflag,
Spam-vs-Not-Spam, the draft collapse, count/scope wording — is answered by
`MessageActions` via `AppState.messageActions(for:)`, resolved **when the menu
opens**, never from a render-time or load-time snapshot. Hand-rolled label
branches are how the reader offered "Mark as Read" on the message being read
and the sub-row menu offered "Mark as Spam" inside the Spam folder. New
surfaces MUST route through the oracle; if it can't answer your case, extend
it (with tests in `MessageActionsTests`), don't branch locally.

## One noun: folders (REQUIRED, 0.0.74)

There is no "label" in Vireo's vocabulary. A Gmail label and a Fastmail folder
are the same IMAP mailbox — verified on disk: a folder created as a label in
Gmail and one created as a folder in a mail client are byte-identical maildirs,
and Gmail's own IMAP layer presents its labels as folders. "Folder" is the true
noun on every server, so it is the only noun the UI uses. `New Folder…` creates
one; the sidebar section is FOLDERS; the reader chips are the folders a message
is in.

What differs is the VERB, and only in one bit — whether the source copy is
removed:

- **Move to Folder** — it lives there now, and not where it was.
- **Add to Folder** — it lives there *too*. This is the capability Gmail users
  know as labelling, named so that someone who has only ever used folders
  understands it without learning a second noun.

Two consequences the UI must respect:

- **Adding moves nothing.** The row stays in the list, the message keeps its
  `inbox` tag, the reader does not advance past it, and no veil fires. Anything
  that treats an add like a move is a bug — `MailEvent.Outcome.removesRow`
  answers this so no surface branches on the outcome kind itself.
- **Removing from a folder never deletes mail.** Expunging the last copy would
  destroy the message, so `TriageEngine` carries that case out as a MOVE to the
  account's archive instead. No withheld verb, no disabled menu item, no
  copy-count concept in the UI. It is not SILENT, though: the undo toast says
  where the message went ("Removed from Receipts · moved to Archive"), because
  someone will go looking for it (ops never end in silence).

**What cannot be hidden:** on servers without Gmail's label support, *Add to
Folder* is a real second copy of the bytes. Behaviour unifies; storage does not.

## Destructive actions (REQUIRED)

- **Never delete without a confirmation.** Every delete (account, server, group,
  message, …) goes through a confirmation alert — a trash button or menu item
  opens the confirm, it never deletes on the first click.
- **Don't allow deleting a resource that something else depends on.** E.g. a
  `MailServer` referenced by any account can't be deleted (the trash button is
  disabled with a reason); remove/repoint the dependents first.

## Form inputs (REQUIRED)

Form rows are **label-left, input-right**, never placeholder-as-label:

1. The **label** sits on the left with no background.
2. The **input is right-justified inside a rounded background box** (the box,
   not the label, has the fill).
3. **Clicking anywhere in the box focuses** the input (full-box hit target).
4. The box **highlights when focused** (deeper fill + accent border).
5. The cursor becomes an **I-beam on hover** over the input box.

Use `LabeledField` / `LabeledPicker` (`UI/LabeledField.swift`). Never use a bare
`TextField("Label", …)` whose placeholder doubles as the label.

## Buttons

Icon buttons always show a faint background (so the hit area is visible) and
deepen on hover. Use `HoverIconButton`.

## Typography & color

Tokens live in `App/Theme.swift`. The reader's HTML typography lives in
`Resources/reader.css`. Don't hard-code colors/sizes in views — reference Theme.

**Text Size (user setting).** Settings ▸ Advanced ▸ Text size (Small / Default /
Large, `TextSize` in `App/TextSize.swift`, `@AppStorage("textSize")`) scales the
**message-list row typography** (via `Theme.listSender/listBody/listDetail/
listSummary/listCaption(_:)` — the sender line is `listSender`, subject text
uses `listBody`; row *height* scales in step via `Theme.listRowHeight`) and the **reader body** (reader.css `--body-size`,
injected by `Theme.cssVariables(for:textSize:)`; the open message re-typesets
when the setting changes). Compose and the sidebar are deliberately out of
scope. It is a UserDefaults-backed setting on purpose: views re-render off
`@AppStorage` — never route it through an AppState `@Published`.

**Brand accent — use `Theme.accent`, never `Color.accentColor` (REQUIRED).** The
brand accent is **violet `#7C4585` on light, raspberry `#C95792` on dark**, defined
self-contained in `Theme.accent` (and `Theme.accentNSColor` for AppKit code). macOS
overrides the system `Color.accentColor` with whatever accent the user picks in
System Settings, so referencing it lets the brand vanish — every selection fill,
button tint, sidebar highlight, and message link must read `Theme.accent`. The root
view also sets `.tint(Theme.accent)` so standard controls follow. For NSTableView
selection (the message list), a custom `BrandSelectionRowView` paints the highlight
in `Theme.accentNSColor` — the native `.regular` highlight would otherwise use the
system accent.

**Flag/star accent is amber (`Theme.flag`)** — the one warm pop against the cool
accents; the only intentional color in the otherwise-grey triage icon row.

**Dark mode.** The whole app follows the system appearance. **Reader mode** goes
dark with it — `reader.css` restyles inbound HTML into our `--ink`/`--surface`
tokens (`Theme.cssVariables(for:)`), so it's safe to darken regardless of the
sender's markup. **Original mode always stays on a white canvas** (sender HTML is
designed for white; darkening it gives dark-on-dark). `MailWebView`'s `prefersDark`
drives the web view appearance + `color-scheme`; only Reader mode passes it true.
**Original means the sender's HTML untouched** (0.0.85): the wrapper injects
only `color-scheme: light`, the scrollbar and ⌘F highlight CSS, and a
zero-specificity fit for unsized images — no width cap, padding, font, or
background. Its white canvas comes from the web view (`drawsBackground`), so a
sender's body colour still runs full bleed. **Which mode a message opens in**
defaults to Automatic (`ReaderOpenMode`): `HTMLMailKind` classifies the
newest message — text-like mail (Gmail/Apple Mail/Outlook personal mail)
opens in Reader, designed mail (newsletters, receipts, notifications) in
Original; unsure → Original. A Reader/Original flip is remembered per sender
in `reader-sender-prefs.json` and beats the classifier
(`ReaderModeResolver`: session → sender → carried → setting).

## Contacts

Autocomplete draws on THREE sources, merged by lowercased address into one
published list (`ContactStore.republish`, 0.0.81) — so a person who is all
three is one row:

| Source | Where from | Vireo may edit |
|---|---|---|
| `.harvested` | `notmuch address` scans of your mail | no (a reflection of your mail) |
| `.addressBook` | macOS Contacts, via `SystemContacts.allPeople()` | no (the Contacts app owns it) |
| `.userCreated` | typed into Settings ▸ Contacts | **yes** — `ContactBookStore`, Vireo's own JSON |

- **Name precedence on merge is deliberateness order**: what you typed beats
  your address book, which beats a mail header. Correspondence history survives
  regardless (`Contact.merged`), so someone in your address book who also writes
  to you keeps their rank.
- **Ranking**: `seenCount` dominates — anyone you have emailed is 100, above
  every boost — and the source boost only settles ties below that
  (userCreated 50, addressBook 10, harvested 0).
- **The address book is never enumerated without existing authorization.** Both
  `allEmails()` and `allPeople()` check `.authorized` and return empty
  otherwise, so no scan can trigger a permission prompt; the prompt belongs to
  the explicit button in Settings ▸ Contacts.
- **`Contact` has a hand-written `Codable`** so a missing `source` decodes as
  `.harvested`. The synthesized one ignores property defaults and throws, which
  would fail the whole `contacts-cache.json` decode and silently kill the
  warm-start autocomplete every launch.

## Compose

Constrained, Notion/Obsidian-style: a small format vocabulary
(`Features/Compose/Editor/RichText.swift`). If it's not in `InlineStyle` /
`BlockStyle`, we don't offer it. Output is minimal semantic HTML.

**Input methods, all routed through the same `BlockStyle`/`InlineStyle` commands:**
- **Slash menu** — `/` opens a caret-anchored palette
  (`Editor/SlashCommands.swift`, `SlashCommandFilter.swift`,
  `SlashCommandMenu.swift`). Keys handled in the editor's `doCommandBy`
  (↑↓/Return/Tab/Esc). Slash commands come in exactly TWO classes (amended
  0.0.55, owner ruling): **block transforms** bound to `setBlock`/`toggle`,
  and **insert-content commands** that splice a rich body authored in this
  same editor at the caret (compose templates via `insertTemplate` — the only
  current member). Insert-content commands are injected per-surface through
  `slashTemplateProvider` (composer-only; the Signature/Template editors leave
  it nil so a template can't insert into a template), and their bodies ride
  verbatim like signatures. The body splice itself stays body-only; a
  template insert may additionally prefill subject/To/Cc — but only into
  fields still EMPTY at insertion, never overwriting what the user typed.
  - **Trigger boundary** (tightened 0.0.76, design review — "protect ordinary
    typing... URLs and paths don't summon it"): `/` only opens the menu at
    the start of a block — the true start of a line, or a line so far made of
    nothing but whitespace — never mid-sentence after a single space (so
    "cd /usr/local" or "see notes /projectname" stays plain text). Pure rule:
    `SlashTrigger.shouldOpen(textBefore:)`.
  - **Grouping + search** (0.0.76): every command carries a
    `SlashCommandGroup` (`.formatting`, `.insert`, `.templates` — display order, with a
    small section header per group) and a `keywords` list covering common
    synonyms ("bullet" also matches "bullets"/"ul"/"list"; "quote" also
    matches "blockquote"/"cite"; a template's keywords derive from its name +
    optional `trigger` alias). Typing after `/` filters by keyword-prefix or
    title-substring, case-insensitive, via the pure `SlashCommandFilter`; the
    first match is highlighted automatically. A command's `subtitle` is `nil`
    when the title already says everything (no "Bulleted List / Unordered
    list" restatements) — a template row's subtitle instead carries a short
    body preview (`TemplatePreview`, first ~3 lines).
  - **Emoji picker** (0.0.89): `/emoji` is the one command in the `.insert`
    group (between formatting and templates). It opens `EmojiPickerMenu` at
    the caret: an ordinary search field that TAKES FOCUS (`AutoFocusTextField`
    — select all, delete and paste act on the search, never on the message)
    over an 8-column grid. Keys are mapped by the pure
    `EmojiPickerKeyAction`: arrows walk the grid, Return/Tab insert, Esc or a
    delete on an empty search closes and returns focus to the editor. Browse
    view leads with "Frequently used" (`EmojiUsageStore`, per Mac); search is
    word-prefix over Unicode names plus a small alias table (`EmojiSearch`),
    usage breaking ties. The catalog is built from the OS's Unicode data, so
    there are no skin-tone variants or multi-person sequences. It is also the
    one exception to the trigger boundary: `/em`…`/emoji` after a space
    mid-sentence offers Emoji and nothing else
    (`SlashTrigger.shouldOpenInline`, two letters minimum).
- **⌘K** → link the selection (or insert the URL), `LinkEntryField.swift`. Links use the
  **brand accent** (`#7c4585` in outbound HTML), never system blue.
  - **A space ends the link** (`LinkBoundary`, 0.0.81). AppKit rebuilds
    `typingAttributes` from the character before the caret, so everything typed
    after a linked run inherited the link — "see example.com now" went out with
    " now" inside the `<a>` (owner report, 2026-09-18). Whitespace landing at the
    TRAILING edge of a link drops `.link`/`.foregroundColor`/`.underlineStyle`
    from itself and from the caret; whitespace INSIDE a link is left alone, so
    typing a space in "click here" keeps one anchor instead of splitting it.
- **Markdown shortcuts** (`# `, `## `, `> `, `- `, `1. `, ``` `code` ```) still fire on input.

**HTML mode (0.0.81)** is the escape hatch, and it is deliberately OUTSIDE the
editor rather than a loosening of it. `ComposeDraft.htmlBody` non-nil means the
body is raw HTML: `HTMLSourceEditor` replaces the editor stack with the markup
on the left and a live render on the right, the FormatBar and compose assist
step aside (both act on the rich body, which HTML mode isn't editing), and
`OutgoingContent.assemble` ships the markup verbatim with a `plainText`
alternative extracted from it. The rich `body` is preserved untouched
underneath.

- **The preview is Original mode, not Reader mode** — raw markup into
  `MailWebView` with no `reader.css` and no sanitize pass, because the point is
  to see what a recipient sees. Same protections as the reader's Original:
  JavaScript off, remote loads blocked by the content rule list until the user
  presses Load Images (SECURITY.md egress row 10a).
- **A complete document is passed through** (`OutgoingHTMLDocument`) so a
  template's own `<head>`/`<style>` survives; fragments keep the wrapper Mailer
  has always added. Nesting a document inside a second `<html><body>` buries the
  `<style>` in clients that drop it there.
- **No quote or forward furniture is appended** in HTML mode. A designed email
  is a complete document; an attribution block after `</html>` renders
  unpredictably. HTML mode is for composing, not replying.
- **Entering** is Message ▸ Edit as HTML (Insert Template's key-window routing),
  seeded from the serializer's output so you see your own message as markup.
  **Leaving** reads the HTML back through `RichTextDeserializer` behind a
  confirm — lossy by construction against the closed vocabulary, worded like the
  quote-melt's one-way warning.

**Signatures (Settings ▸ Signatures)** are first-class: a library of named RICH
bodies written in this same constrained editor — never per-account strings.

- **Model/persistence:** `Signature {id, name, body}`. `config.json` carries only
  the `{id, name}` metadata (a `signatures` array, like `savedSearches`); bodies
  are keyed-archive files under `Application Support/Vireo/Signatures/<id>.body`
  (`SignatureStore`) — the archive is the only format that keeps
  pmBlock/pmListLevel/pmCode/pmInlineImage (same fidelity rule as `DraftStore`).
  Accounts reference a signature by `signatureID`; deleting a signature clears
  every reference (the confirm says so).
- **Pane layout:** master-detail. Left = a scrollable `HoverRow` list (selection
  = grey fill + semibold, rule 4) with New Signature (unique-ified name,
  auto-selected) and a per-row context menu (Rename… / Delete… with the
  standard confirm). Right = the compose editor stack itself — `FormatBar` +
  `RichTextView`/`RichTextController` with slash commands, markdown shortcuts,
  and ⌘K — minus the To/Cc/Subject chrome. Edits live-apply (debounced
  autosave), no OK/Save.
- **Insertion** happens ONCE at draft creation from the resolved FROM account
  (`DraftBody`): new message = caret paragraph, signature below; reply/forward =
  caret, signature, quote below it (Apple Mail convention). The signature's own
  attributes ride into the draft verbatim. No signature / visually-empty body →
  no insertion. Unsubscribe-mailto composes stay signature-free on purpose.

**Templates (Settings ▸ Templates, 0.0.55)** are the same library pattern with
the nouns changed: `Template {id, name, subject?, folder?, trigger?, to?, cc?,
body}`, metadata in `config.json`, bodies under
`Application Support/Vireo/Templates/<id>.body` (`TemplateStore`, same codec),
the identical master-detail pane — plus ONE level of folders (collapsible
groups, Move to Folder on the row menu; folders are organization, deleting one
never deletes templates). They differ from signatures in HOW they insert: at
the caret, on demand, three ways — the composer's slash menu (`/` + the
template's name; keywords derive from the name's words, and the optional
`trigger` alias matches FIRST, beating name collisions), Message ▸ Insert
Template (targets the key window), or the editor's right-click menu. The
optional subject fills the draft's subject only when it's still empty, and
the To/Cc prefill likewise fills only empty recipient fields.

**Template variables** (`TemplateVariables`, ruled 2026-07-30) are the compose
DIALECT of the app's one double-brace grammar: same `{{…}}` shape as
`WorkflowTemplate`, but phrase names are allowed (they ARE the field labels)
and there are no fallback chains. Two tiers plus partials, the
market-consensus design: auto variables (`{{to.first}}`, `{{to.name}}`,
`{{my.first}}`, `{{my.name}}`, `{{date}}`) resolve silently from the draft —
and stay LIVE (owner ruling): the resolved run keeps a `PMAutoVar` payload
under a soft accent wash, re-resolves when the recipient changes (body and
subject), demotes to plain prose the moment the user edits it, and finalizes
as ordinary text at send. Unresolvable auto tokens are NEVER fill fields —
they wait visibly and resolve the moment the draft can answer.
`{{embed:Name}}` partials embed one template inside another: expanded
recursively (cycle-safe, depth-capped) BEFORE field derivation, so an
embedded template's blanks join the fill flow — never fill fields
themselves; a missing or cyclic reference stays literal for the send-time
confirm. Anything else is a FILL FIELD.
Typed fields are the TextExpander primitive set (owner ruling — no
nested/optional sections yet): `{{Name}}` text, `{{Name:multiline}}`,
`{{Name:choice:A|B|C}}` dropdown, `{{Name:date}}` — plus date output
formats (`{{Name:date:short|iso|long-time|short-time}}`) and default
payloads for text/multiline (`{{Name:text:default}}`); an unknown "type"
keyword just means the colon was part of a phrase name.

**The footer fill flow** (owner ruling): a template with fill fields inserts
IMMEDIATELY with its tokens literal, the message pane LOCKS (hit-testing
off — you watch, you don't click), the current token highlights in the body
(temporary layout-manager attributes, storage never dirties) and scrolls into
view, and the composer's footer swaps to `TemplateFillBar` — one field at a
time, Typeform-style: Return advances (choice: choosing advances; ⌥↩ for a
newline in multi-line), Back revisits earlier fields (committed answers
prefill), Skip leaves the token literal, Esc bows out with the rest literal.
Each commit or Back rebuilds body+subject from the session's insertion-time
base snapshot plus the committed values — a pure recompute, safe because the
pane is locked. The send gauntlet confirms before any literal `{{…}}` goes out
(the Superhuman warn-before-send). Nothing references a template by id, so
deletion has no blast radius beyond the template itself.

**Line/paragraph model (plain-text-email rhythm):** body `paragraphSpacing = 0`, so a
single Return is a tight line break and a blank line is a paragraph gap. **Shift+Return**
inserts a `U+2028` soft line (serialized `<br>`). A heading/quote Return falls back to
body; lists continue/exit; **Down-arrow** exits a code/list/quote at the message end.

**Code blocks are ONE paragraph** (visual lines joined by `U+2028`), so the block has a
single chip + one set of outer margins. The full-width code chip and the quote left-bar
are drawn by **`Editor/EditorLayoutManager.swift`** (a TextKit-1 `NSLayoutManager`
subclass) from line-fragment *used* rects — not character backgrounds, and not
`boundingRect` (which bleeds onto the trailing newline's line).

**What's New** (`Features/WhatsNew/`): `ReleaseNotes.swift` is the single source of truth
— one entry per shipped version. Bumping the version = add an entry; the window
auto-shows once per version (gated by `@AppStorage "lastSeenWhatsNewVersion"`).

## The interactive lane (REQUIRED)

The notmuch database and its subprocess queue are ONE shared, scarce resource. Every
sluggish-UI regression in Vireo's history traces to background work (retag passes,
screening, classifier tags, reconciles, splice probes) contending with a read the user
is actively waiting on. Ordering fixes do not survive new features — so priority is
enforced at the resource, not by call-site discipline:

- `NotmuchClient` calls carry a **lane**: `.interactive` (a user is waiting — reader
  show, list reload, triage reconcile, user tag writes) or `.background` (anything
  driven by a timer, a sync completion, screening, or a probe). Background calls PARK
  until no interactive call is in flight (`InteractiveGate`).
- **New feature rule:** if your code runs without a user gesture in the same breath,
  it passes `lane: .background`. No exceptions for "it's just one quick query" — that
  is exactly how every prior regression started.
- Background `tag` writes park BEFORE the write gate and never while holding it
  (priority inversion otherwise: user writes queue behind a parked background write).
  Holding it, they still run as background — never marked interactive, which would
  park every background read (the new-mail splice) behind the write. A bulk
  background write goes in pages, so no single write holds the lock for seconds.
- **Tripwire:** an interactive call slower than 300ms logs
  `notmuch: interactive <cmd> took Nms` to ~/Library/Logs/Vireo/vireo.log. If users report sluggish
  nav, that line names the contention — check it before theorizing.
