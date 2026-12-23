# Vireo Style Guide

The **canonical component catalog**. This is the "set list": every reusable UI
piece, what it looks like, and when to use it. It exists so we stop re-inventing
buttons, pills, and rows that already exist.

> Broader conventions (state/data flow, optimistic UI, context menus, destructive
> confirms) live in **[DESIGN.md](./DESIGN.md)**. This file is specifically about
> **components and their visual contracts**.
>
> The aesthetic north star — **modern, sparse, calm; the bird as a light touch,
> never a theme park** — is DESIGN.md → "Design principles". Read it before
> inventing any new visual treatment, and especially before adding any bird.

---

## 🚨 Rule #0 — every clickable thing has a hover state AND a pointer cursor

This is the single most-repeated mistake. **No exceptions, no excuses:**

- Any control the user can click — icon, pill, chip, text link, row, the `+` in a
  header — MUST show (a) a visible **hover background/affordance** and (b) the
  **pointing-hand cursor** on hover.
- **Never** use a bare `Button { } label: { Image(...) }` or `.buttonStyle(.plain)`
  for an icon. Use **`HoverIconButton`** (icon) — it bakes in both. For text links
  use **`HoverLinkText`** (`UI/HoverLinkText.swift`) — the hover-underline +
  `NSCursor.pointingHand` treatment as a component.
- A plain `Button`/`Text`/`Image` with an `onTapGesture` and no hover+cursor is a
  bug. If you're typing `NSCursor` by hand in a new place, you probably should have
  reached for `HoverIconButton` instead.
- Checklist before finishing ANY clickable UI: hover background ✅  hand cursor ✅.

## The three rules (every component must satisfy all three)

When you add or change any UI, it must be:

1. **Reusing an existing component.** Never inline a one-off button/pill/row/input.
   If a shape exists below, use it. `grep` this file first.
2. **Consistent.** The same element looks and behaves identically everywhere — same
   padding, radius, hover, cursor, colors. Pull values from `Theme`, not literals.
3. **Looks good.** Follow the visual spec below and the design tokens.

### Need something that doesn't exist yet? Spec it first. ⛔️

If none of the components fit, **do not just build a new one inline.** Instead:

1. **Add its spec to this file first** — name, file (`UI/<Name>.swift`), what it's
   for, and its visual contract (size, radius, fills, hover, cursor).
2. Build it as a reusable `View` in `UI/` (or the feature's folder if truly local).
3. Use it everywhere that shape appears — never a second copy.

A new visual treatment without an entry here is a bug, the same as inlining one.

---

## Design tokens — `App/Theme.swift`

Never hard-code these; reference `Theme`.

| Token | Value | Use |
|-------|-------|-----|
| `Theme.gutter` | 16 | Standard content padding (reader metadata, compose fields). |
| `Theme.controlRadius` | 6 | Corner radius for **buttons, rows, inputs, small chips**. |
| `Theme.radius` | 8 | Corner radius for **larger container surfaces** (incl. floating cards: slash palette, autocomplete). |
| `Theme.cardRadius` | 12 | Corner radius for **large content cards** (conversation message blocks). |
| `Theme.toolbarHeight` | 48 | Top toolbars (list search bar, reader action bar) — keeps cross-column dividers aligned. |
| `Theme.headerControlHeight` | 28 | ONE height for every top-toolbar control: the list header (search field, View `MenuChip`, its ✕, sync, compose — single-row and narrow/titlebar layouts) AND the reader action bar (Reply / Reply All / Forward, the triage icons, More, the inspector toggle). |
| `Theme.sidebarCountMinWidth` / `Theme.sidebarCountTrailingInset` | 22 / 10 | The sidebar's trailing count column: minimum slot width (two digits) and the trailing inset every `SidebarRow` shares. |
| `Theme.bottomBarHeight` | 40 | Bottom bars (sidebar Settings row, list footer). |
| `Theme.sidebarBottomInset` | 8 | Compensates for the Tahoe floating-sidebar inset. |
| `Theme.composeContentMaxWidth` | 680 | Readable-width CAP (never a forced width) for the compose header fields and editor body — see `ComposeContentWidthLayout`. |
| `Theme.body` | system 14 | Body text. |
| `Theme.subject` | system 14 semibold | Subjects / emphasized row text. |
| `Theme.title` | system 20 semibold | Reader subject, large titles. |
| `Theme.listBody/listSender/listDetail/listSummary/listCaption(ts)` | bases 14/15/11/12/10, × Text Size | Message-list row type, scaled by the user's Text Size setting (`TextSize`, 0.85/1.0/1.15). `listSender` takes an `unread:` flag (bold only when unread); the subject gets `.fontWeight(ListRowUnreadStyle.subjectWeight)` (semibold unread) — see Thread row anatomy. Row height scales in step via `Theme.listRowHeight`. |
| `Theme.listRowVerticalPadding` / `Theme.listRowSummaryContentHeight` | 4 / 72 | Message-list row **outer** top/bottom padding — the space between conversations (adjacent rows sit 2× apart) — and the content box it wraps. `listRowHeight` = (content + 2 × padding) × Text Size: **80pt** Standard (68 Small, 92 Large) since 0.0.85, was 86 with 7pt padding. Trim the rhythm here, never the intra-row line gaps (`spacing: 3`). Expanded child rows and the "Show all" row share the same fixed height. |
| `Theme.cssVariables(for:textSize:)` | ink/muted/surface/line/accent + `--body-size` | The reader HTML color ramp + body type size (`reader.css`). |
| `Theme.selectionFillAlpha` / `Theme.selectionFillAlphaFocused` | 0.12 / 0.18 | Message-list selected-row fill alpha (muted accent wash) — the stronger value when the table is key/first-responder (`isEmphasized`), so a keyboard-focused selection reads distinct from a selected-but-unfocused row. |
| `Theme.selectionEdgeBarWidth` | 3 | Width of the solid accent bar on a selected row's leading edge — the edge indicator that reinforces the muted fill. |
| `Theme.selectionContextFillAlpha` | 0.07 | Message-list **selected-conversation** tint (`ListSelectionLevel.conversation`): the parent row while one of its child rows is the active message, plus the expanded children / "Show all" row under a selected thread. No edge bar. |

**Color conventions:** accent = **`Theme.accent`** (selection, active, focus) — the
brand violet/raspberry, **never `Color.accentColor`** (macOS overrides the system
accent with the user's pick; `Theme.accentNSColor` is the AppKit form). Flag/star =
`Theme.flag` (amber). Neutrals = `Color.secondary` at low opacity for fills/hover.
White foreground only on an accent-**filled** surface — a *muted accent wash* (the
message list's selected-row fill, 0.0.76) is NOT one: its text stays the row's normal
color. See `DESIGN.md` `## Typography & color`.

**Accent fill is reserved for** (0.0.76 — "pink's many roles" review: a design
review found Load Images, an occasional escape hatch, filled with the SAME
accent as Reply, reading as a second primary action beside it):
- **Selection** — the message list's row fill, the sidebar's full-bleed grey
  is NOT this (DESIGN.md rule 4: the sidebar marks selection by dimming the rest).
  Accent selection is the CapsulePicker thumb / active-segment kind. (The
  sidebar's active row has no fill and no accent — ▸ `SidebarRow`.)
- **Links** — `HoverLinkText` at its default `tint: Theme.accent` (contact
  card addresses, in-message links); a quiet metadata affordance passes
  `tint: .secondary` instead and doesn't count.
- **AI-touched content** — the reader's info-strip family (summary strip
  0.05, reminder strip 0.12, `CalendarInviteCard` 0.10 — deliberately
  different washes so adjacent strips read as distinct surfaces) and the
  assistant's own UI (sparkles glyphs, `ComposeAssistBand`'s Replace/Insert).
  These are backgrounds/washes that say "something automated touched this,"
  never a button competing for the surface's ONE primary action.
- **Compose** — Send, and the format bar's active states.
- **The ONE primary action per surface** — Reply in the reader (never Reply
  All/Forward, which stay text-only borderless beside it), Send in compose,
  Accept in `CalendarInviteCard`'s RSVP row, Undo in a toast. A surface gets
  exactly one; everything else on it is neutral.

Everything else — including every OCCASIONAL action (Load Images, More menu
triggers, secondary toasts/pills) — uses `Color.secondary` low-opacity fills,
even where an earlier pass reached for accent because "it's an action."
`MoreActionsChip`/`TriageButton`/`HoverIconButton`'s existing `secondary`
fills are already this; `loadImagesButton` moved from an accent-filled
`CapsuleActionButton` to a neutral `TextPillButton` to match.

**Summary strip redundancy collapse (0.0.76).** A completed summary whose
headline just restates the subject ("API performance report for Tuesday,
September 15 2026" beside a subject that already said as much) isn't worth a
full headline row. `SummaryRelevance.isRedundant` (`Features/Reader/
SummaryRelevance.swift`) is the pure, tested rule — normalized exact match,
containment either direction, or ≥80% word overlap. When it fires,
`ReaderView.summaryStrip()` drops the headline text in favor of a tiny
`.caption` "Summary" label (still with the disclosure chevron when there's
more than one sentence to show on demand) — one caption-height line, not a
muted sentence explaining that there's nothing to say. Nothing stored or
deleted; this only changes what the collapsed row shows.

**Corner radii are fully tokenized** — there are no hardcoded `cornerRadius:`
literals in the app (re-trued 2026-07-31: a 19-literal drift was swept back to
tokens). Every control uses `Theme.controlRadius` (6); larger container boxes
and floating cards use `Theme.radius` (8); large content cards use
`Theme.cardRadius` (12). Add a new radius value only by adding a named token
here first.

---

## Component catalog

### Buttons & icons

| Component | File | Use it for |
|-----------|------|-----------|
| **`HoverIconButton`** | `UI/HoverIconButton.swift` | Any **icon-only action button** in a toolbar. The default. |
| **`HoverIconMenu`** | `UI/HoverIconMenu.swift` | A **pull-down with the `HoverIconButton` contract** (faint box, hover deepen, hand cursor) so a menu sits flush in a toolbar cluster (search bar save/overflow menus). Gotchas baked in: `.menuStyle(.button)` + `.buttonStyle(.plain)` render the label verbatim, and an explicit `.tint(Color.secondary)` counters the app root's accent tint. |
| **`TriageButton`** | `UI/TriageButton.swift` | **Compact icon actions in a tight cluster** (message triage; the reader's right-side icon row). |
| **`TriageMenu`** | `UI/TriageButton.swift` | A **pull-down with the `TriageButton` contract** (same faint chip, hover deepen, hand cursor) so a menu sits flush in a triage cluster (reader toolbar folding, `CalendarInviteCard` RSVP change). Gotcha baked in: the menu's `.tint` must match `activeTint`. Optional `label:` (0.0.76) adds visible text beside the icon for a menu that needs to be discoverable without a hover — the compose footer's "Schedule" beside the clock (an icon-only schedule-send control read as easy to miss). `nil` (default) keeps the plain icon-only chip everywhere else. |
| **`TextPillButton`** | `UI/TextPillButton.swift` | A **small text pill action** (filled/unfilled variants) — RSVP rows, toasts, settings, and the reader's **label chips** (0.0.74). |
| **`HoverLinkText`** | `UI/HoverLinkText.swift` | An **inline text link** — plain text, no fill/chip; hover = underline + hand cursor. |
| **`MenuChip`** | `UI/MenuChip.swift` | A **labeled pull-down that shows a current state and changes it** — the list header's View menu. Icon + title + disclosure glyph; idle or accent-filled `active`. Opens its content in a transient popover (a `MenuPanel`). |
| **`MenuPanel`** | `UI/MenuPanel.swift` | A **small custom option list in a popover** — rows that toggle or pick and keep the panel open; state = an accent ✓ in a fixed leading check column, hover/keyboard focus = the list's accent tint (no bar). The View menu's panel. |

**`HoverIconButton`** — configurable size (default 34×32), `RoundedRectangle`
`Theme.controlRadius` fill `secondary` 0.08 idle → 0.20 hover, full-frame hit target,
pointing-hand cursor. *Examples: list compose, the View menu's clear-filters ✕,
compose minimize / pop-out.*

**`TriageButton`** — 24×24, `RoundedRectangle` `Theme.controlRadius` fill `secondary` 0.06 →
0.18 hover; `active:` renders the icon in accent; `onAccent:` renders white with a
translucent-white hover (for use on an accent-filled row). Pointer cursor.
*Examples: flag / mark-unread / archive / trash, reader "open in new window".*

> **HoverIconButton vs TriageButton:** both are hover-chip icon buttons with a
> pointer. Use **TriageButton** when it sits in a dense row of sibling icons that
> should read as one cluster (24px, tighter chip). Use **HoverIconButton**
> everywhere else (sizable, slightly larger faint box). Don't introduce a third.

**`HoverLinkText`** — plain `Text` (default `.callout`, tint `Theme.accent`;
pass `tint: .secondary` for quiet metadata affordances), NO background fill —
hover underlines it and shows the pointing-hand cursor; optional `help:`
tooltip. Use where a pill/chip would read as a badge or an identity chip
(field find 2026-07-19: an Unsubscribe pill flowed beside the reader's sender
chip read as a second sender). *Examples: contact-card email links, the
reader header's Unsubscribe beside the sender chip.*

**`MenuChip`** (2026-10-02) — `RoundedRectangle` `Theme.controlRadius`, height
`Theme.headerControlHeight` (28) by default, 9pt horizontal padding: optional leading icon
(`.callout`, `iconColor` or secondary), `.callout` one-line title (tail
truncation), trailing disclosure glyph at 9pt semibold — `chevron.up.chevron.down`
for a **selector** (pick one of N), `chevron.down` for an
**options menu** (the list's View menu). Two states, never a third:
**idle** = `secondary` 0.08 fill (0.18 hover), primary title, secondary glyphs —
a quiet control that must never read as a selected row; **active** =
`Theme.accent` fill (0.85 on hover), white semibold title + glyphs — "something
you turned on is narrowing what you see". `fillsWidth` stretches it to its
container with the glyph pinned trailing; otherwise it hugs its
label (`.fixedSize`). A plain `Button` (`.buttonStyle(.plain)`, so the label
renders verbatim) with `.onHover` deepen + pointing hand (Rule #0). **The content opens in a transient popover**
(arrow up, under the chip), not an NSMenu (owner review 2026-10-02: a native
menu can't draw Vireo's leading selection bar, and its two leading gutters —
icons in the image column, ✓ in the state column — never lined up). Put a
`MenuPanel` in it. Esc / a click outside closes; a click on the chip while open
closes it (`MenuChipToggle`, pure + tested, keeps the dismissing click from
reopening it). Optional `accessibilityID` (on the chip button).
`compactTitle` replaces the visible text in a narrow column ("" = icon only)
while `title` stays the accessibility label.

**`MenuPanel`** (2026-10-02) — the popover body for a `MenuChip` (or any
small custom option list). Data-driven: `[MenuPanelSection]` (title + optional
header `accessory` + `[MenuPanelItem]`: id, title, systemImage, `isActive`)
and one `onSelect(id)`; the caller maps ids to actions (keeps the row set
pure and testable — see `ListViewPanel`). Contract:
- **One leading layout: check → icon → label.** Every row is full-bleed,
  content at ONE inset (`MenuPanelMetrics.inset`, 12): a fixed 12pt **check
  column** (`MenuPanelMetrics.checkColumn`), a fixed 16pt icon column, then the
  `.callout` label. Every row has an icon and every row has the check column —
  an off row keeps the column's space (the ✓ is drawn at opacity 0), so labels
  never shift as rows turn on and off.
- **State = a ✓, owner review 2026-10-02 (revising the bar).** Active rows
  (`MenuPanelItem.showsCheckmark`) show `checkmark` in `Theme.accent`
  (`.caption` bold) in the check column: filters check independently, Sort
  checks exactly one row, the current one. **Leading, not trailing:** it is
  where a macOS menu's state column sits, it reads state-then-name in one
  left-to-right pass, and it stays beside the label instead of floating at
  the far edge of a 228pt panel; the old NSMenu's problem was two gutters that
  didn't line up, which one fixed column in our own layout can't repeat. The
  icon stays `.secondary` and the label regular weight on every row — the ✓ is
  the ONE state signal (an accent icon and a semibold label beside an accent ✓
  were three marks for one bit, and competed with the hover tint).
- **Pink = hover / keyboard focus only, never state.** The highlighted row's
  background is `SelectionLevelBackground(level: .conversation)`
  (`MenuPanelItem.backgroundLevel(highlighted:)`) — the message list's own
  painter at `Theme.selectionContextFillAlpha`, the selected-conversation tint,
  **no leading bar** (no panel row ever draws one). So "checked" (✓) and
  "where the cursor is" (pink) can't be confused. 8pt top/bottom padding
  keeps the first/last row's tint clear of the popover's rounded corners.
- **Section headers** — the sidebar's small-caps style: uppercased
  `.caption2.weight(.semibold)` `.secondary`, at the row inset; a hairline
  `Divider` between sections. A section's `accessory` is a quiet accent
  `.caption` text action in the header's trailing corner (hover/keyboard: faint
  chip + underline, hand cursor) — it lives in the header so showing or hiding
  it never shifts the rows under the pointer.
- **Hover + keyboard are ONE highlight** (like a native menu): the accent
  tint above (the header accessory gets the same tint as a small rounded
  chip), pointing hand (Rule #0). ↑/↓ move it through the
  accessories and rows in visual order, wrapping (`MenuPanelNavigation`, pure +
  tested; with nothing highlighted ↓ lands first, ↑ last); Space/Return pick
  the highlighted stop; Esc dismisses. The panel takes focus on appear (no
  focus ring).
- **A pick keeps the panel open** — toggle several filters, flip the sort.
- **VoiceOver:** each row is one button element labelled with its title (the
  ✓ glyph is hidden from accessibility); checked rows add the `.isSelected`
  trait ("selected"); headers are `.isHeader`.

**`FilterChip` — retired (2026-10-02).** The four quick-filter pills it drew
under the search bar folded into the list header's View menu (now a
`MenuPanel` inside a `MenuChip`; see "List header" below). No call site was
left, so the file is gone; a future toggleable pill starts from a spec here.

**List header (2026-10-02, "reduce toolbar competition").** One row, four
things: the search field (`SearchBarView`, with ONE in-field options menu —
`HoverIconMenu` `ellipsis`: Edit as Raw Query / Back to Chips, Save as Nest… /
Save Changes / Save As New Nest… / Revert, Create Workflow from Search…,
Browse Filters… ⇧⌘F — accent while raw mode, a melted query, or unsaved nest
edits are live), the **View** menu, a quiet **sync** button, and compose. It replaced: three embedded
search icons ({} raw query, the bird save-as-Nest menu, the sliders Browse
Filters) and a second row of four `FilterChip`s + a sort
arrow. The **View** `MenuChip` (`line.3.horizontal.decrease`, `chevron.down`)
opens a `MenuPanel` (`ListViewPanel`, pure + tested): **Show Only** —
Unread / Flagged / Attachments / Multiple-message threads, each toggling with
the panel left open — and **Sort** — Newest First (`arrow.down`) / Oldest First (`arrow.up`),
exactly one active. Active rows show an accent ✓. **Clear
Filters** is the Show Only header's accent accessory and is **hidden** while
no filter is on (a disabled row was a dead keyboard stop, and the chip's
accent + ✕ already signal the zero state); it sits in the header so the
filter rows never jump as the first one turns on. **No sync row** — the sync
button beside the chip carries the spinner, and File ▸ Sync Now ⇧⌘N stays.
Its title and state are `ListViewMenuSummary` (pure + tested): idle
"View" (or "Oldest First" when the sort isn't the default — not a filter, so
never accent); with filters on it is **accent-filled** and names them in
canonical order ("Unread · Flagged", "3 Filters" past two; the chip uses
`ListFilter.chipName`, so Multiple-message threads reads "Multi-message"
there and in full in the tooltip) and a 24pt
`HoverIconButton` ✕ beside it clears them in one click.
**One control height:** the search capsule (`.frame(height:)`, never
padding-derived), the View chip, its ✕, sync and compose (square
`HoverIconButton`s) are all exactly `Theme.headerControlHeight` (28) tall and
sit in a centre-aligned `HStack` — in the single-row header and in the
titlebar strip (narrowToolbarRow) alike — so they share one centre line. Never
a per-view literal; change the token.
The reader's action bar uses the SAME token (2026-10-04): its labeled reply
chips, the `TriageButton` cluster (`side: Theme.headerControlHeight` — the
component's 24pt default is for list rows), More and the inspector toggle
were 24pt beside the list header's 28pt, and the strip read as two rows of
controls that didn't quite line up.
**Sync** (back 2026-10-02): a `HoverIconButton` `arrow.clockwise` in secondary
beside compose — a small `ProgressView` (and disabled) while syncing; its
tooltip names the last failure. The same verb is the menu bar's File ▸ Sync Now **⇧⌘N** (⌘R is Reply); all three take their
wording from `SyncControlCopy` (pure + tested). Below
`ListColumnLayout.compactWidth` (single-row header) the chip drops to its icon
plus the filter count (`compactTitle`); in the two-row header (below
`ListColumnLayout.twoRowWidth`, 410) it moves to the titlebar strip with sync
and compose and keeps its words. Sync progress and failure live in the
footer (`SyncFooter`: spinner / "Sync failed" + Retry; a pass that has stopped
moving shows the same warning triangle with "Sync is stuck. Quit and reopen
Vireo…" and NO Retry pill — a retry would only queue behind it — and that line
outranks a background-pass spinner), otherwise unchanged. Behaviour is
unchanged: the toggles write `state.listFilters` (Unread/Flagged/Attachments
narrow the query via `QueryBuilder.listFilterTerms`; Multiple-message threads
is client-side, `ThreadSummary.total > 1` — a filter that hides
single-message conversations, never a grouping switch; the list is always
one row per conversation),
sort is client-side `sortNewestFirst`, the sync button / ⇧⌘N are
`refreshMail()`.

### Rows (anything in a list)

| Component | File | Use it for |
|-----------|------|-----------|
| **`HoverRow`** | `UI/HoverRow.swift` | Every settings/list row. Full-row hit target, hover bg, hover-revealed trailing controls. |
| **`SidebarRow`** | `Features/Sidebar/SidebarRow.swift` | Sidebar rows (smart mailboxes, accounts, groups). Active/scope by contrast (others dim), full-bleed hover, indent, chevron, ⋯ menu. |
| `ThreadRow` / `ThreadChildRow` / `ThreadShowAllRow` | `Features/MessageList/ThreadRow.swift`, `ThreadChildRow.swift` | Message-list rows, expanded-thread sub-rows, and the compact window's "Show all N messages" row (a `HoverRow`). Feature-local; not for reuse elsewhere. |

### Toasts (transient bottom-of-list capsules)

| Component | File | Use it for |
|-----------|------|-----------|
| **`UndoToast`** | `UI/UndoToast.swift` | The "· Undo" capsule after a reversible triage action (driven by `UndoModel.toast`). Auto-dismisses ~6s. |
| **`NoticeToast`** | `UI/UndoToast.swift` | A failure notice — an op that could NOT be applied (driven by `UndoModel.notice` via `showNotice`). Ops must never end in silence. Orange warning glyph, no action button, auto-dismisses ~9s. |
| **`ScheduledSendToast`** | `UI/SendToast.swift` | The **Send Later booking ceremony** ("Sending later — 5:00 PM"): same capsule chrome as `SendToast`, but its check is a `CheckmarkDraw` that strokes on as the toast lands (the composer closes with no other confirmation). Driven by `AppState.scheduledToast`; auto-dismisses ~2.5s; no action button. |

Both share the capsule treatment: `.regularMaterial` fill, hairline
`separatorColor` stroke, soft shadow, dismiss `HoverIconButton` (Rule #0). They
stack (notice above undo) in the message list's bottom overlay slot.

**`HoverRow`** — `RoundedRectangle` `Theme.controlRadius`; selected = neutral grey
`secondary` 0.30 + semibold content in the caller (DESIGN.md rule 4 — never an
accent fill); hover = `secondary` ~0.12; trailing controls fade in on hover only
(reserve their space); pointer cursor when tappable.

**Message-list selection (0.0.76)** — the NSTableView's native selection
(`BrandSelectionRowView`, below) is a **muted accent wash**, not a solid fill: a
`Theme.accent` fill at `Theme.selectionFillAlpha` (0.12, unfocused) /
`Theme.selectionFillAlphaFocused` (0.18, the table IS key/first-responder —
`isEmphasized`) plus a solid `Theme.accent` bar (`Theme.selectionEdgeBarWidth`,
3pt) on the row's leading edge, so a selection still reads clearly at a glance
even at low alpha. A design pass found the PRIOR solid accent fill dominated the
whole window and competed with every other pink control. Because the fill is a
wash and not an accent-**filled** surface, row text no longer switches to white
on selection — `ThreadRow`'s `senderColor`/`subjectColor` stay their normal
(read/unread-modulated) colors regardless of `selected`. The two alpha levels
are the ONLY thing that distinguishes a keyboard-focused selection from a
selected-but-unfocused one (e.g. after clicking into the reader) — never
introduce a third focus treatment without a token here.

**Two selection levels (2026-10-02)** — the parent row's selection and an
expanded child's highlight used to be two unrelated treatments (the native
wash vs. a SwiftUI accent fill inside the child row) that competed for the eye.
Both now come from ONE drawing path, `BrandSelectionRowView`, at a level the
table coordinator computes per row (`ListSelectionLevel`, pure + tested):
- **`.active`** — the one message the reader is on: the focused child row, or
  the selected parent row itself when no child of it is focused (always the
  case for a COLLAPSED thread, so collapsed selection reads exactly as before).
  The 0.0.76 treatment above: accent wash (0.12 / 0.18 focused) + edge bar.
- **`.conversation`** — the rest of the selected thread's block: its parent
  row while a child is active, every expanded child, and the "Show all" row.
  `Theme.accent` at `Theme.selectionContextFillAlpha` (0.07), **no bar**.
Child rows aren't table-selectable, so their level paints in the row view's
`drawBackground`; the hosted `ThreadChildRow` draws hover only. The level
follows a click immediately (the coordinator re-decorates visible row views on
selection and focus changes — no row rebuild). Never add a selection fill
inside a hosted row again: it can't agree with the row view.

**Expanded threads — compact window + no repeated subjects (2026-10-02)** —
an expanded thread lists its newest **three** messages, then one
`ThreadShowAllRow` ("Show all N messages", `HoverRow` + accent `.callout`
text, indented to the senders); clicking it widens that thread to every
message for the session (`ExpandedThreadWindow`, pure + tested; the state is
`ThreadListModel.showAllThreads`). Threads of ≤3 show everything, no extra
row. The full history lives in the reader — the expanded list is the quick
jump-to-a-message index, and a child-row click jumps the conversation to that
message (it no longer collapses the reader to one message). A child row shows
sender · star/paperclip · date, then its preview; its **subject only when it
differs materially** from the thread's after stripping Re:/Fwd:/Fw:/AW:/WG:/…
prefixes (`ThreadSubject.differsMaterially`). Previews are the message's OWN
words — quoted lines, "On … wrote:" attributions (EN/FR/DE/ES/IT/NL/PT/Nordic),
Outlook "From: … Sent:" blocks and Gmail/Outlook/Yahoo quote containers are
stripped where snippets are made (`PreviewText`, `SnippetStore`), so parent
rows benefit too.

**Thread row anatomy — read vs unread (0.0.76, bold + dot 0.0.85)** — left to
right: `Theme.listRowEdgePadding` (5) · the **dot slot**
(`Theme.listRowDotWidth`, 7 — ALWAYS laid out, painted `Theme.accent` only when
unread, `.clear` when read, so text never shifts) · `Theme.listRowDotGap` (8) ·
the text column (`Theme.listRowLeadingInset` = 20). The text column is the
sender/date line, the subject + marks line, and the two-line preview.
Unread is never font-weight alone:
- **Unread:** **bold sender** (`Theme.listSender(unread: true)`), **semibold
  subject** (one step under the sender, so the person stays the headline), the
  accent dot, full-strength text color.
- **Read:** **regular** sender and subject, no dot, and
  `ListRowUnreadStyle.read.textOpacity` (0.90 — raised from an initial 0.72
  after Matt found read rows too low-contrast; weight carries the distinction,
  opacity is just a nudge) on the sender/subject color — never `Color.secondary`
  (a different hue ramp on some appearances, already spoken for by the row's
  date/status text).
- **Height never moves:** SF's line height is weight-invariant and the table's
  row height is fixed, so bold vs regular can't change a row's height.
- **Immediate:** rows resolve `isUnread` after the optimistic read overlay
  (`state.optimisticallyRead` → `ThreadSummary.markedRead()` per row; cached
  child rows via `syncPreviewReadState`), so marking a row read un-bolds it and
  clears its dot at once, before the tag write lands.
- **Child rows** (`ThreadChildRow`) apply the same rule **per message** — an
  expanded thread bolds only its unread messages; their dot slot sits after
  the thread arrow.
- **Selection bar vs dot:** the 3pt `.active` edge bar paints from the row
  view's leading edge (zero intercell spacing); the dot starts at 5pt, so a
  2pt gap always separates them (pinned by `ListRowUnreadStyleTests`).
The preview/summary line is intentionally MORE muted than either state —
plain `Color.secondary` (`ThreadRow.previewColor`) — so it recedes behind the
subject. Pure policy: unit-tested `ListRowUnreadStyle`
(`Features/MessageList/ListRowUnreadStyle.swift`: `senderWeight`,
`subjectWeight`, `showsDot`, `textOpacity`).

**Message-list scope — the search placeholder (0.0.76)** — the search field's
placeholder names what the list is currently showing: "Search Inbox · All
Accounts", "Search Marketing · All Accounts" — so a folder + account
combination doesn't have to be inferred from the sidebar alone, and the field
says what a search will cover in the same breath. It shipped first as its own
always-on row below the cross-column divider, then briefly as a 10pt caption
stacked above a slimmed field inside `listBar`; neither survived: the row cost
height, and two lines don't fit `Theme.toolbarHeight` (48pt) without the field
touching the divider — and that height is load-bearing for the
reader/assistant-panel divider alignment (see the comment in `listColumnCore`).
The placeholder costs nothing. It is computed WITHOUT the search state
(`SearchBarView.scopeTitle`) because while a query is active the field shows
the query, never the placeholder. Nothing sits directly under the divider now
(the filter/sort row folded into the View menu, 2026-10-02). Text comes from `ListScopeTitle`
(`Features/MessageList/ListScopeTitle.swift`), a pure formatter over state
`AppState` already publishes — no new `@Published` (DESIGN's "AppState stays
spare").

**List bar's sparkle button, removed (0.0.76).** The "Summarize this view"
`HoverIconButton` (`sparkles`, beside the search box) is gone — Matt: "that's
a prime spot used for something that doesn't get used that often." The
capability moved, not disappeared: View ▸ Summarize This View (`ViewMenu.swift`,
gated the same way the button was — `state.llm.isConfigured && state.llm.summaries`)
calls the same `AssistantEngine.summarizeRecent(count:scope:)` with the same
current-view scope. (Settings ▸ Assistant's "Summarize 20 most recent" is a
different, mailbox-wide scope — not a replacement for this.)

**`SidebarRow`** — marked by **contrast, never a fill** (2026-10-02). One pure
resolver for every row, `SidebarRowState.resolve(isSelected:holdsSelection:hasSelection:)`
(`Features/Sidebar/SidebarScope.swift`, tested), passed as `state:`:
- **active** — the ONE row the list is showing (Inbox, Sent, a folder, a nest,
  a nest group, a flock, a smart mailbox, Snoozed…, or an account/group row
  itself). Full-strength primary label, its normal icon colour (a custom icon
  colour stays its colour) — **no fill, no accent icon, no bar**. VoiceOver:
  the `.isSelected` trait.
- **scope** — the row that HOLDS the selection without being it: the account /
  group / All Accounts row whose folders are showing
  (`SidebarRowState.holds(rowScope:currentScope:)`, from
  `SidebarScope.current(in:)`), or a **collapsed** parent hiding the active row
  (a collapsed account group whose member account is the scope, a collapsed
  nest group holding the active nest, a collapsed folder whose subtree holds
  it — `FolderTreeNode.descendantsContain(id:)`), which stands in for it so
  something on the path stays bright. Full strength; VoiceOver "Current scope".
- **inactive** — every other navigable row, in **every** section (ACCOUNTS,
  MAILBOXES/FOLDERS, NESTS, FLOCKS, smart mailboxes), while anything is
  selected: label and icon at `Theme.sidebarInactiveScopeOpacity` (**0.78** —
  above `secondaryLabelColor`, quieter but never "disabled"). Dimming is
  GLOBAL, not per section (owner ruling 2026-10-02): exactly one destination
  is active app-wide, so a nest selection dims every account, mailbox, flock
  and other nest and the active nest alone is bright; an unscoped selection
  (nest, flock, smart mailbox) leaves NO account row bright.
- **none** — nothing selected, or a utility row (Settings, "Show N hidden",
  the FOLDERS sub-header, "Loading folders…"): full strength, never dimmed.

Rules on top of the state: hover lifts any row to full strength
(`SidebarRowState.contentOpacity(state:isHovering:)`) with the hover wash
(`secondary` 0.14) and pointing hand; **counts are never dimmed** — the
trailing count column reads the same on every row, and an unread pill is
information you act on; the drop-target ring (`containerRing`) and the
hidden-row 0.45 fade are separate overlays/modifiers and compose with it.
History: the active row wore a grey `secondary` 0.30 fill + accent icon until
2026-10-02, and the scope an accent bar (before that, a checkmark) — both
retired for this one contrast convention.

**Label weight** (`SidebarRowState.labelWeight(isUnread:isActiveOrScope:)`,
2026-10-02): semibold = unread mail waits there
(`SidebarCountKind.emphasizesLabel`), on any row, active or not; otherwise the
full-strength marks (active, scope) are **medium** and everything else
regular. Weight never changes row height or the count column. Content leads
at 16 + indent, optional disclosure chevron and
hover ⋯ menu, pointer cursor. The disclosure chevron TRAILS the label
("Personal ›", tertiary caption) — never a leading slot — so every row's icon
starts at the same left edge; group members sit one `indent` deeper
(`Theme.sidebarMemberIndent`, 10 — a subtle Notion-style step, not a full
column).

**Sidebar sections & Flocks** — the strip is an ordered, individually-collapsible
set: `accounts`, `folders`, `nests`, `flocks` (`SidebarView.canonicalSections`;
order + collapse persist via `@AppStorage`, tolerant-merged so a new section slots
in without migration). **Flocks** are the AI mail-kind nests — `MailKind.flocks`
rendered as `kind:<slug>` selections over `kind/<slug>` notmuch tags — shown only
when `state.llm.isConfigured`. Each is a plain `SidebarRow` (neutral glyph from
`MailKind.icon`, unread pill from `UnreadCounter.kindUnread`); **no new component**.
Individually hideable from the row's context menu (persisted in
`@AppStorage("hiddenFlocks")`), with a "Show N hidden" reveal row reusing the
Folders `eye`/`eye.slash` pattern. `.other` is never a Flock. Naming: "Flocks" is
a feature-noun (like Nests/Fallen), the product's taxonomy — not the decorative
bird wordplay DESIGN rule 4 bars from everyday copy.

**Section-header tooltips (0.0.76).** "Nests" and "Flocks" give the sidebar
personality, but nothing said how they relate — a Nest looks like a Flock looks
like a smart mailbox. Each collapsible section header (`collapsibleHeader` →
`CollapsibleSectionHeader`) now carries an optional `help:` one-liner from
`SidebarSectionCopy` (same file): ACCOUNTS, NESTS, and FLOCKS each get one crisp
sentence explaining what it is and how it differs from its neighbors. FOLDERS is
deliberately not in scope (self-evident, and it already carries a composite
header with its own `+` button). Add a section's copy to `SidebarSectionCopy`,
never inline a second string at the call site — the header and any future
onboarding step that introduces the sidebar must describe a section identically.

**Sidebar row counts (0.0.76)** — `SidebarRow`'s trailing `badge: Int?` carries
a `badgeKind: SidebarCountKind` (`Features/Sidebar/SidebarCountKind.swift`,
default `.unread` — accounts, groups, Nests and Flocks sum `UnreadCounter`).
`.unread` renders the accent-filled capsule; `.total` renders a plain muted
number — Snoozed, Reminders, Scheduled and Fallen pass it (2026-10-02: they
count what's waiting there, read or not, so they never bold). The two meanings
are never visually interchangeable —
if a future row kind counts something else, it must look different, not just
say so in a tooltip. Every count gets a `.help()` tooltip via
`badgeKind.defaultHelp(count:)` ("89 unread" / "89 messages"); a call site can
override it with `badgeHelp:` for wording specific to that row kind (e.g. a
Nest vs. a Flock). **One count column** (2026-10-02): both kinds use
`.caption2` semibold monospaced digits, 6pt horizontal padding, a
`Theme.sidebarCountMinWidth` (22) slot, and every row ends
`Theme.sidebarCountTrailingInset` (10) from the edge, so pills and muted
numbers right-align on one edge.

**Section-header count caption — retired (2026-10-02).** NESTS and FLOCKS
used to carry a "· unread" aside after the title. The rows say it now (bold
label + accent pill = unread mail waits there) and every count keeps its
"N unread" tooltip, so the caption and its plumbing
(`SidebarCountKind.sectionCaption`, `countCaption:`) are gone.

**Correcting a Flock** — `ChangeFlockItems` (`UI/ChangeFlockItems.swift`, embed in a
`Menu`; cloned from `MoveToFolderItems`, so it takes `state`/inputs explicitly, never
`@EnvironmentObject`) is the "Change Flock" submenu in the reader overflow (`…`) and the
list context menu, gated on `MessageActions.showsChangeFlock`. Picking a Flock re-files
THIS message via `AppState.setMessageKind` — an interactive-lane `kind/<slug>` write
stamped `kind-user`, the ground-truth marker that mirrors `llm-user` (no automatic pass
overwrites it; heal/reset/backfill all respect it). The nested "Always File … Here" writes
a `SenderKindStore` rule that deterministically overrides the model's kind for that sender
on future mail (the kind analog of the spam `SenderRuleStore`). Action icon is
`square.grid.2x2` — never a bird (DESIGN rule 4). Prompt rule: a message is `receipt` only
when it states a specific money amount; an amount-less order/shipping update is `notification`.

### Inputs (forms)

| Component | File | Use it for |
|-----------|------|-----------|
| **`FieldRowHitArea`** (`.fieldRowHitArea`) | `UI/FieldRowHitArea.swift` | Wrap any label-left text-input ROW (compose To/Cc/Bcc/Subject): the whole band — label, padding, trailing space — focuses the field on click, with a row-wide I-beam so the target reads before the click. Apply AFTER the row's padding. Clickable children (pills, buttons) keep precedence and show their own pointing hand. |
| **`LabeledField`** | `UI/LabeledField.swift` | Every form text/secure field. Label-left, input right-justified in a rounded box. |
| **`LabeledPicker`** | `UI/LabeledField.swift` | The dropdown row, matching `LabeledField`'s layout (optional `help:` ⓘ, like `LabeledField`). |
| **`DateTimeForm`** | `UI/DateTimeForm.swift` | The app's ONE pick-a-date-and-time form (Snooze/Remind Me custom, Send Later custom): `CalendarMonthView` day + stepper time field + past-time validation + Cancel/verb footer, 340pt wide, optional footnote. Never build a per-surface date picker. |
| `RecipientTokenField` | `Features/Compose/RecipientTokenField.swift` | Compose To/Cc recipient pills + entry. Compose-local. |
| **`CapsulePicker`** | `UI/CapsulePicker.swift` | **Every few-options mode switch** (Reader/Original, drawer tabs, filter scopes, Trusted/Spam, account type) — the app's replacement for `.pickerStyle(.segmented)`. Never add a new segmented `Picker`. |

**`CapsulePicker`** — a capsule track (`secondary` 0.10) holding one text or icon
segment per option; ONE raised capsule thumb (`controlColor` fill, hairline
`separatorColor` stroke, soft shadow) sits behind the labels and **slides** to
the selected segment on `Theme.spring` (instant under reduced motion). The
slide is measured-frames + animated `.offset` — NOT `matchedGeometryEffect`,
which rendered as an instant swap on AppKit-backed SwiftUI in two different
arrangements (2026-08-03); plain layout properties always interpolate. Selected label = `.primary` semibold;
others `.secondary`, hover = `secondary` 0.12 capsule + pointer cursor
(Rule #0 per segment). Sizes from `@Environment(\.controlSize)` (`.small` =
caption font, tighter padding). `.fixedSize()` by nature — never wraps; fold
the surrounding cluster instead (the reader header contract).

**`LabeledField`** — left label (no bg); input inside `RoundedRectangle` `Theme.controlRadius`
fill `secondary` 0.10 → 0.20 focused, accent border when focused; whole box focuses
the field; I-beam cursor on hover. Input box min-width defaults to 150
(`inputMinWidth`); dense multi-field rows (the template header's Trigger/To/Cc)
pass a smaller floor so the row compresses instead of pushing split-view columns
off-window. Never use a bare `TextField` whose placeholder
doubles as the label.

### Layout & affordances

| Component | File | Use it for |
|-----------|------|-----------|
| **`AttachmentChip`** | `UI/AttachmentChip.swift` | A file attachment (icon + filename + size). Tap opens; context menu Save As; draggable out to the Desktop/Finder/another app (lazy file promise via `AttachmentDragItem`). Hover chip + pointer. Lay out in a `FlowLayout` so they wrap. |
| **`AddressChipMenu`** | `UI/AddressChipMenu.swift` | The **shared right-click verb set for ANY email-address chip** (compose recipient pill, reader header chip): Copy Address / Copy Name and Address / New Message / Filter Mail Involving Them. Surface-specific verbs go AFTER it (compose adds Remove, reader adds Show Contact Card); actions route through the contact card's AppState intents. |
| **`CalendarInviteCard`** | `Features/Reader/CalendarInviteBar.swift` | The reader's calendar EVENT CARD for a message's `text/calendar`/.ics part: date tile + title/when/where/notes + RSVP. Feature-local (one mount, the reader). |
| **`FlowLayout`** | `UI/FlowLayout.swift` | Pills/tokens that should **wrap as whole items** when space is tight (filter chips, recipient tokens, attachment chips). Children keep natural size; text never wraps inside. `fitsWidth: true` (the chip strips) additionally measures children against the container width — so a nested `FlowLayout` "field group" box wraps internally instead of bleeding off the edge — and hugs the used width. Leave it off where a child stretches under a width proposal (the compose header's input field). |
| **`PaneResizeHandle`** | `UI/PaneResizeHandle.swift` | The **drag handle between any two sibling panes**: an AppKit cursor-rect resize view (SwiftUI `onHover` push/pop is unreliable beside a `WKWebView` — the 0.0.37 layout-saga lesson) that writes the persisted size clamped to bounds. `.width` = a right-side panel/column (assistant inspector, template builder, the compact list's Date column; drag left → wider); `.leadingWidth` = a left-side column (the compact list's From column; drag right → wider); `.height` = the pane above a horizontal divider (the message list in the bottom reading-pane layout; drag down → taller). Mount as a zero-layout-size overlay straddling the hand-drawn hairline (12pt band, ±6.5 offset) so the panes sit flush. Reuse for any future resizable pane. |
| **`VireoBirdMark`** | `UI/VireoBird.swift` | The brand bird — the app icon's line art as vector strokes, traced on as one continuous looping stroke (body → wing → legs → twig → leaf; beak/eye fade in mid-trace; hold, fade, repeat). Core Animation (`strokeEnd` in the render server) on purpose — a main-thread Canvas stutters exactly when this shows (launch). Any size (keep ~458:406 aspect), any color, `weight:` <1 for lighter line work, `animated: false` = static mark. Decorative, non-interactive (Rule #0 n/a). Use for long-running waits, not instant ones. |
| **`BirdOnWireEmptyState`** | `UI/BirdOnWire.swift` | **The reader pane's empty state** (nothing selected / multi-select). One per window — the list uses `NestEmptyState` so two panes never show the same art side by side. The perchless brand bird (`VireoBirdMark(perch: false)`, `.secondary`, 42pt) on a 1px wire (`secondary.opacity(0.35)`) that sits in the **bottom fifth** of the pane and runs in from the pane's **right border** — the bird perches near the free end, a **third of the pane** out, with a stroked `Theme.radius` speech bubble (tail over the beak) carrying a short factual `message`; optional `detail` line centered below the wire. Easter egg: hover tints the bird `Theme.accent` + a two-bounce hop (skipped under reduced motion). Decorative, non-interactive (Rule #0 n/a — no pointer cursor). NOT for setup prompts with buttons ("No mail accounts", "AI assistant is off") — those stay `ContentUnavailableView` with actions. Keep bubble copy short and plain; the cuteness is the bird, not the writing. |
| **`NestEmptyState`** | `UI/EmptyNest.swift` | **The message list's empty state** ("No messages", "No matching messages"). A small line-art empty nest (96×60, `NestArt` on a 448×280 grid, 2.4pt round-cap `.secondary` strokes — same vocabulary as the bird), centered in the pane, `message` below it (`Theme.body`, `.secondary`), optional `detail` under that (`.callout`, `.tertiary`). Decorative, non-interactive (Rule #0 n/a). Same carve-out as the bird: setup prompts with buttons stay `ContentUnavailableView` with actions. |
| `LaunchOverlay` | `Features/Launch/LaunchOverlay.swift` | Full-window branded loading screen: the icon gradient (`Theme.iconGradientTop/Bottom`) + white animated `VireoBirdMark` + wordmark. Shown from launch until the first list load commits (`AppState.showLaunchOverlay` / `dismissLaunchOverlayWhenReady()`); reusable over any full surface that needs a branded wait. |
| **`CheckmarkDraw`** | `UI/CheckmarkDraw.swift` | The **stroke-drawn check** for small ceremonies — a moment the user just caused coming back as done ("Copied" in the MCP snippet, a Send Later booking). SwiftUI `Shape` + `.trim` animating 0→1 over `Theme.draw` (instant under reduced motion); round caps, 2pt-class line, tint from the caller. Decorative, non-interactive (Rule #0 n/a). NOT a status indicator — never mount it on state the user didn't just change. |
| `OnboardingView` | `Features/Onboarding/OnboardingView.swift` | Full-window **setup overlay**: the launch splash's icon gradient (`Theme.iconGradientTop/Bottom`) as backdrop — so the splash fades into it on an unchanging canvas — + one centered `Theme.radius` card (max 560pt, inner `ScrollView`) + footer nav (Back `.link` · step dots · Skip/Continue). Navigation lives in the footer; a step's real action (verify account, enable assistant) is a `.borderedProminent` in the pane body. Steps slide trailing→leading with the compose spring; show/hide is an `.opacity` fade like `LaunchOverlay`. Gate: `AppState.showOnboarding`. |
| Step dots | `Features/Onboarding/OnboardingView.swift` | Wizard progress: 6pt circles, 8pt spacing, `Theme.accent` current / `secondary.opacity(0.25)` rest. Decorative, non-interactive (Rule #0 n/a, same category as `VireoBirdMark`). |
| `ShortcutsView` | `Features/Shortcuts/ShortcutsView.swift` | The **Keyboard Shortcuts reference** (Edit ▸ Keyboard Shortcuts…, ⌘/): a fixed-size window rendering `ShortcutCatalog` as quiet-headed sections of two-column rows — action label left (`Theme.body`), key combo right as **plain styled text** (`Theme.body` medium, `.secondary`; no keycap chrome, DESIGN.md sparse rule). Static reference content, so a sectioned VStack in a ScrollView — NOT a data table (the NSTableView rule is for scrollable data lists). Non-interactive rows (Rule #0 n/a). The catalog cites, per entry, the code that implements the binding — keep both in step. |
| `DraftPill` | `Features/Compose/ComposeView.swift` | A minimized compose draft. |
| `OriginalMessagePane` | `Features/Compose/OriginalMessagePane.swift` | The reply/forward composer's **reference pane**: the carried original (`ForwardedOriginal`), read-only and scrollable, LEFT of the compose column — because the slide-in panel covers the reader, and reading what you're answering shouldn't require closing the composer. Reader-mode treatment through the shared `MailWebView` (sanitize, remote images blocked with the standard placeholders + a Load Images escape hatch, `cid:` from the draft's staged bytes, JS off). Quiet header band (subject / from+date), pinned to `Theme.toolbarHeight` so it and the compose top bar read as one continuous bar across the divider. The ONE show/hide control is a sidebar-style `HoverIconButton` (`sidebar.left`, accent-tinted while shown) at the compose top bar's leading edge — a band-level button below the editor proved undiscoverable (owner, 2026-08-07). Show/hide is sticky (`ComposeView.showOriginalKey`). Width arithmetic is PURE (`ComposeOriginalPaneLayout`, tests pin it) and follows the **drawer model**: the compose COLUMN is the stable element — toggling the pane never resizes the editor; the panel widens by exactly pane+divider when the drawer opens and collapses that much back when it closes (column ≥ its 560pt floor, scrim never below 120pt; pop-out windows share their fixed width instead). Melting the quote removes the pane with the band (the melted quote **is** the readable original). |
| `ReaderNoContentView` | `Features/Reader/ReaderNoContentView.swift` | Replaces the Reader-mode web view when sanitization leaves nothing visible (image-only mail, remote images blocked): centered box-free `Theme.body` `.secondary` message + a grey-filled `TextPillButton` ("Show Original"). Feature-local; NOT a bird moment (it carries an action). |
| `TokenBuilderCard` | `Features/Compose/TokenBuilderCard.swift` | Structural editor card for a clicked `{{token}}` in the template editor: name field, type picker, option-list editor (reuses the sidebar insertion-line drag pattern). Feature-local. |
| `TemplateFillBar` | `Features/Compose/TemplateFillBar.swift` | The compose-footer template fill session bar: progress + typed inputs per field kind; Return advances, Back revisits, Esc bows out. Feature-local. |
| `ComposeAssistMenu` | `Features/Compose/ComposeAssistUI.swift` | The composer's **writing-help sparkles menu** beside the paperclip (format-bar row): Draft…, Proofread (its own item — it fixes errors, it is not a tone), Translate ▸ (Apple Translate's language set), then the Rewrite section (Friendlier/Firmer/Shorter/Custom…). Format-bar borderless-menu idiom + pointer cursor. Rendered only when `LLMConfig.isComposeConfigured` (the dormancy gate). Proofread + rewrites resolve their target at CLICK time — selection, else the whole draft — so the menu never goes stale. Feature-local. |
| `ComposeAssistBand` | `Features/Compose/ComposeAssistUI.swift` | The **proposal band** under the editor (metadata-band styling: `secondary.opacity(0.05)`, 24/10 padding). Running = spinner + verb + Cancel; proposal = scrollable preview (max 140pt) + engine·latency caption ("cached" at 0ms — the SQLite result cache answered) + Replace/Insert (accent-tinted) and Discard; failure explains itself + Dismiss. THE contract: assist output is always a proposal — never a silent mutation; Apply is one undoable edit (`applyAssistText` goes through `shouldChangeText`). Feature-local. |
| `TranslationStrip` | `Features/Reader/MessageTranslation.swift` | The slim per-message strip between a block's header and body when that message has a translation: "Translated to X · engine — **Show original**", or after a revert "X translation saved — **Show translation**" — never a dead end. The translation itself renders **inline as the block's body** (a text swap at the `htmlFor` seam — `displayTranslation`/`swappedHTML`; the render pipeline is untouched and the swap is view-only). Stored translations auto-show on any visit, thread view included; reverts are remembered per session. Feature-local. |
| `TranslationBand` | `Features/Reader/MessageTranslation.swift` | The band above the conversation, now TRANSIENT-only: an in-flight translation (spinner + Cancel) or a failure (+ Dismiss). Fed by the toolbar's translate menu (`isTranslateConfigured`-gated). Results persist per (message, language) in `assist.sqlite`. Feature-local. |
| `ComposeAssistPromptSheet` | `Features/Compose/ComposeAssistUI.swift` | The one-field instruction popover for Draft…/Custom… — Return runs, Esc cancels. Feature-local. |
| Thread-count pill | `Features/MessageList/ThreadRow.swift` | The "› N" expand control on a thread row (feature-local one-off). |
| **`ChipActionButton`** | `UI/ChipActionButton.swift` | A LABELED toolbar action with `TriageButton`'s hover contract — faint chip hit area, hover deepen, pointing hand — sized by its label. Promoted to `UI/` at its second use (0.0.76): the compose top bar's "Close" and the footer's demoted "Discard" (see the Compose section below). `iconOnly` collapses to a bare icon chip. Same shape as the reader's `HoverChipButton` (`Features/Reader/ReaderToolbarControls.swift`, its Reply / Reply All / Forward cluster) — named differently because Swift won't allow two top-level types to share a name in one module even when one is `private`, and that file was out of scope for this change. **Follow-up:** migrate `ReaderView`'s `HoverChipButton` call sites onto this shared `ChipActionButton` and delete the private copy. |
| `MoreActionsChip` | `Features/Reader/ReaderToolbarControls.swift` | A LABELED pulldown ("More ⌄") with `TriageMenu`'s hover contract (0.0.76) — text label + chevron, not another anonymous icon, so occasional message actions (open in window, translate, snooze, move, labels, save as, view raw source, print, unsubscribe, report) read as a named destination. The reader toolbar's "More" menu, built from the `MessageActions` oracle; `iconOnly` (compact stage) falls back to a bare "…" glyph — the one place it goes icon-only. Feature-local; promote to `UI/` on second use. |
| Suspected-spam chip ("Spam?") | `Features/MessageList/ThreadRow.swift` | The **heuristic spam question** on an inbox row: a `suspected-spam`-tag-driven orange capsule in `AssistantPill`'s verdict-pill silhouette (9pt semibold text, `.orange.opacity(0.18)` fill, explanation on hover). Independent of the assistant — it shows when the deterministic layers (rules/bogofilter) suspect a message, which by the 0.0.63 posture stays IN the inbox. Decorative, non-interactive (Rule #0 n/a) — the answer verbs are the context menu's spam pair and the reader's suspected-spam banner (`assistantBanner`'s deterministic twin, orange). |
| `AssistantPill` | `Features/MessageList/AssistantBadge.swift` | The mark beside a list row's subject. Three shapes for three categories: a **verdict capsule** (Review / Spam / Error / sparkles, `display.color.opacity(0.18)` fill, evidence-first reason on hover via `VerdictWording`); a **waiting dot** (7pt hollow circle, `secondary.opacity(0.45)` 1pt stroke, no capsule) while the message sits in the assistant's queue; and a **working glyph** (bare pulsing `sparkles`, 0.8s ease-in-out) while a call is in flight. Decorative, non-interactive (Rule #0 n/a). **Only exceptions and live states get a mark** — see `BadgePolicy` below; *done* and *skipped* deliberately render nothing (the summary line is the success signal, and mail past the backlog cap is skipped forever, so a permanent dot on most of a mailbox would be unactionable noise). Precedence lives in `AssistantBadge.forRow`, not in the view. |

**`CalendarInviteCard`** — the reader's event card for a calendar-invite mail
(owner rulings 2026-07-19: an invite is the message's whole point, so it gets
a rich card layout — but as a **full-width flat band** in the strip stack, NOT
a floating inset box: no border, no corner radius, edge-to-edge like the
summary strip). Background `Theme.accent` 0.10 — deliberately stronger than
the summary strip's 0.05 accent wash so the two read as different surfaces in
both light and dark. Content padding `Theme.gutter` horizontal / 10 vertical,
which lands the date tile's left edge exactly under the summary strip's ✳.
Leading **date tile** (44×46): `MMM` month in `.caption2` accent caps over the
`Theme.title` day number, on a `.background` fill (`Theme.controlRadius`,
accent 0.35 hairline) so it reads as a calendar page in both appearances.
Text column: `Theme.subject` title (struck through on a CANCEL), `.callout`
`.secondary` when + where lines (location middle-truncated), 2-line `.callout`
`.tertiary` notes preview, optional `.caption` `.secondary` header line above
the title ("Invitation from Jane Doe" / "Your event" / "Bob accepted" /
"Cancelled"). RSVP row (METHOD:REQUEST, not self-organized): `TextPillButton`s
in a `FlowLayout` — Accept accent-filled, Tentative/Decline grey-filled, Open
in Calendar unfilled; after responding, quiet "Accepted ✓" text + a
`TriageMenu` (ellipsis, 22) to change it. Informational variants keep only the
Open in Calendar pill (grey-FILLED everywhere — unfilled read as floating
text). No bird, no icons in the text column — hierarchy is weight/color only.
While the card shows, the invite's own .ics chip is suppressed from the
attachment bar (the card IS that attachment's presentation; an unparseable
.ics keeps its chip as the fallback). The message LIST marks event-bearing
rows with a small `.caption2` `.secondary` `calendar` glyph beside the
paperclip, driven by the `event` tag (post-index retag pass).


### Folders (0.0.74) — nesting, membership chips

Gmail labels are IMAP folders, so they reuse the folder vocabulary rather than
inventing one.

- **Sidebar nesting.** `SidebarRow` already carries `indent` and a trailing
  chevron, so the folder tree needs no new component: indent by
  `depth * Theme.sidebarMemberIndent`, chevron on any row with children, click
  both selects and toggles — the account-group / nest-group behavior, so
  adjacent sections read identically. A **synthetic parent** (an IMAP
  `\Noselect` container with no maildir of its own) keeps the plain `folder`
  glyph and offers only Expand/Collapse and New Subfolder.
- **Folder-membership pills are COLOURED**, from `NestStyle.palette` (the appearance-aware
  7-colour set Nests already use), tinted 0.22 behind the leaf name. Two grey
  treatments were tried and both read as invisible on a dark row — a 9pt
  capsule has too little area for a subtle tint. This is not a new exception to
  the one-accent rule: Nests, the other user-created organisational object,
  already carry per-object palette colours. The colour comes from
  `NestStyle.stableColor(for:)` — an FNV hash of the label path, NOT
  `hashValue` (Swift seeds that per process, so a folder would change colour on
  every relaunch) — so nothing needs configuring and a folder looks the same in
  the list and the reader. On a SELECTED row the accent fill owns the colour,
  so the pill goes white-on-white rather than fighting it.
- **Only user folders take membership.** `MailFolder.isUserFolder` is the single
  definition: not a role folder (Inbox/Sent/Trash/… are where mail LIVES), and
  not the provider's namespace. That second test is a PREFIX match on
  `[Gmail]`/`[Google Mail]`, which catches malformed siblings like
  `[Gmail]Trash` — and is deliberately not "starts with a bracket", because
  `[Notion]` is a real user folder. It also excludes role-NAMED folders that
  never claimed a role: servers with an INBOX. namespace put their real
  Trash/Sent/Drafts under `INBOX/`, and those are server machinery, not
  labels. Keyed on the LEAF, so a genuine `INBOX/Receipts` still works.
- **The reader's membership chips.** Under `metadataBox`, styled exactly like
  `attachmentBar` (`FlowLayout`, `Theme.gutter`/10 padding,
  `secondary.opacity(0.04)`), rendered ONLY when the message carries a label —
  most mail carries none, and a new band starts from "no". Chips are
  **unfilled `TextPillButton`s**, not a new `LabelChip`: that component is
  already caption-medium text in a capsule with the hover fill and pointing
  hand, so a second one would be duplication. The chip shows the **leaf**, its
  tooltip the full path; removal is on its **context menu** (the most specific
  menu wins) rather than a hover ⨯ — that would mean growing a new affordance
  on a shared component for one caller. If hover-⨯ is ever wanted, add it as an
  optional trailing affordance ON `TextPillButton`, used everywhere.
- **Removal is always offered.** There is no disabled state and no copy-count
  concept in the UI: when unlabelling would expunge a message's only copy,
  `TriageEngine` moves the message to the archive instead. The undo toast
  carries the disclosure ("Removed label Receipts · moved to Archive") — the
  one place it belongs, since it is only interesting for the seconds after.

### Compose footer & top bar (0.0.76) — draft safety, Discard's weight

Design review of 0.0.75: no visible "saved" state, an icon-only close control,
and a loud red Discard sitting at the same visual weight as Send. Fixed
without any layout upheaval — no split view, no resizable sheet (owner
ruling: label the existing pop-out clearly instead).

- **Draft-safety caption.** The top bar, right after the title, shows a quiet
  `.caption` autosave status — "Not saved yet" / "Saving…" / "Saved to
  Drafts · 2m ago" / "Couldn't save this draft — retrying" (the last in
  `Theme.flag`, the app's "worth a glance, not an error" amber). Driven by
  `ComposeSaveStatusModel` (`Features/Compose/ComposeSaveStatus.swift`) — a
  composer-LOCAL view model (DESIGN.md "AppState stays spare": no new
  `@Published` on AppState) that rides the draft's own `objectWillChange` for
  "an edit just landed" and a `.composeDraftDidSave` `NotificationCenter` post
  (from `AppState.observeDraftForAutosave`, the Telemetry crash-flag
  precedent) for "the debounced attempt actually finished, here's whether it
  worked." A resumed draft (reopened pill, a foreign/server draft) seeds
  `.saved` via `markAlreadyOnDisk()` from `ComposeView.onAppear` — the only
  place `AppState`/`DraftStore.exists` is reachable — so it never opens
  lying "Not saved yet" about something that already has a copy.
- **Labeled close-and-keep.** The top-right control that used to be a bare
  `chevron.right` is now `ChipActionButton(title: "Close", …)` — visible
  text, not just a tooltip. It still calls `AppState.minimizeCompose()`
  (minimize-to-pill, unchanged); the tooltip/`.accessibilityLabel` name that
  mechanism ("Close — keeps this draft (Esc)") while the visible word says
  what the user experiences. Safe to label "Close" because saving-on-close is
  already unconditional in `minimizeCompose`/`popOutCompose`/`windowClosed` —
  the caption above is never stale by the time this fires. Escape and the
  pop-out button (`arrow.up.forward.square`, "Open in separate window") both
  carry `.help` + `.accessibilityLabel` now too.
- **Quiet Discard.** Same `ChipActionButton` chrome as Close — muted
  secondary text, no red, no persistent red-tinted chip — at the footer's
  leading edge. Red is reserved for the confirmation dialog's actual
  destructive button (`Button("Discard Draft", role: .destructive)`); the
  trigger itself no longer claims `role: .destructive` since clicking it
  doesn't always destroy (an EMPTY draft discards immediately, same as
  before — only a non-empty one opens the confirm). Send stays the only
  `.borderedProminent` control in the footer.
- **Schedule discoverability.** `TriageMenu`'s new optional `label:` puts the
  word "Schedule" beside the clock icon while nothing is booked — no icon-only
  guessing about what a clock beside Send might mean. Once a draft IS
  scheduled, the footer's "Sends Tue 9:00 AM" text (`SendSchedulePreset.
  sendsLabel`) already carries that job, so the clock's label steps aside
  (`nil`) rather than saying the same thing twice.
- **Editing width.** The **editor body** is capped at
  `Theme.composeContentMaxWidth` (680pt) — a MAX, not a forced width, so the
  560pt editor floor still gets the whole surface. The capped column sits
  **flush left, never centered** (owner ruling 2026-09-16; 0.0.76 shipped it
  centered and it read as two different left margins in one panel, since every
  full-width band around it keeps the leading edge). All the leftover width
  becomes a trailing gutter. Math in `ComposeContentWidthLayout`
  (`Features/Compose/ComposeContentWidth.swift`), pinned by tests, following
  the `ComposeOriginalPaneLayout` precedent.
  **Nothing else is capped.** The header fields (To/Cc/Bcc/Subject) are full
  width: a reading measure is for prose, and these are fields — recipients
  wrap, so a long To list wants every point the panel has. (0.0.76 capped them
  too; same ruling reverted it. Capping them also capped the rules between
  rows, which then didn't meet the full-width chrome divider under Subject.)
  The top bar, format bar, attachment/metadata bands and footer stay full
  width for the same reason: controls, not a line of prose the eye tracks.

---

### Slash command palette (0.0.76) — grouped, searchable, a deliberate trigger

Design review of 0.0.75's palette: no grouping between formatting and
templates, several rows whose subtitle just repeated the title, no visible
way to search once the list got long, and a `/` that could fire mid-sentence
("see notes /projectname").

- **Two groups, small section headers.** `SlashCommand.group`
  (`SlashCommandGroup`, `Editor/SlashCommands.swift`) is `.formatting` or
  `.templates` — display order, each with a `.caption2.weight(.semibold)`
  `.secondary` header (`SlashCommandMenu.groupHeader`, the same weight as the
  sidebar's `SectionHeaderToggle`). Formatting rows are reordered so the
  frequent email actions lead — **Bulleted List, Numbered List, Block quote,
  Heading 1, Heading 2, Code Block, Text**, then **Small** last (least used,
  no longer competing for top-of-menu attention). Templates come from the
  user's own library (`AppState.templates`) and always render after
  Formatting.
- **Search as you type.** Typing after `/` filters by keyword-prefix or
  title-substring, case-insensitive, through the pure `SlashCommandFilter`
  (`Editor/SlashCommandFilter.swift`) — `/bul` matches "Bulleted List" via its
  `bullet`/`bullets`/`ul`/`list` keywords, `/cite` matches **Block quote**,
  `/sales` matches a template named "Sales Follow-up". The first match is
  always highlighted (no empty-handed menu). A command's `subtitle` is `nil`
  when the title already says everything — no "Bulleted List / Unordered
  list" restatements; a template row's subtitle instead shows a short body
  preview (`TemplatePreview`, first ~3 lines, truncated).
- **"Block quote", not "Quote."** The reader labels the quoted history
  "Quoting the original message" — two different words for the same idea
  read as two different features. `FormatBar`'s toolbar menu carries the same
  rename for consistency.
- **Trigger boundary.** `/` only opens the menu at the start of a block — the
  true start of a line, or a line so far made of nothing but whitespace —
  never after a single space mid-sentence. `cd /usr/local` and "see notes
  /projectname" stay plain text; only a `/` that starts what it's typed on
  summons the palette. Pure rule: `SlashTrigger.shouldOpen(textBefore:)`
  (`Editor/SlashCommandFilter.swift`), applied in
  `RichTextController.updateSlashState`.
- **Keyboard contract (unchanged, verified 0.0.76):** ↑/↓ move the highlight,
  Return/Tab apply the highlighted command, Esc dismisses the menu and
  leaves whatever was typed — including the `/` itself — untouched. All
  handled in `RichTextView`'s `doCommandBy`, ahead of every other key
  binding while the menu is open.
- **Template insertion is at-the-cursor, one undo step.** `insertTemplate`
  performs exactly one `NSTextStorage.replaceCharacters` inside `withEdit`,
  so a single ⌘Z removes the whole insertion. Nothing in the composer
  replaces the entire draft from the slash menu today; if that ever changes,
  the command must be named for what it does ("Replace draft with
  template…") and kept separate from plain "Insert."

---

### Assistant verdicts & sender identity (0.0.76) — reduce routine badges, phrase evidence honestly

A design pass on 0.0.75's screenshots found three problems: repeated "Trusted"/"OK"
pills read as noise across a full mailbox; the reader's sender chip hid the actual
address while a warning right below it discussed a domain mismatch; and "Assistant
flagged this as spam" read as a conclusion when the supporting text was really
describing evidence, not a verified fact.

- **`BadgePolicy`** (`Features/MessageList/BadgePolicy.swift`) — the single, pure,
  tested rule for whether an `AssistantBadge.Kind` draws a mark in the message
  list. `.ok`/`.trusted` (routine outcomes) and `.summaryOnly` (never had a
  verdict) show **NO mark** — `AssistantBadge.hasMark` defers to it entirely.
  Everything else (an exception worth flagging, or a live queue/working state)
  keeps its mark. **Never inline this check** — extend `BadgePolicy`, not a
  view's `if`. Default to nothing for a quiet trusted sender; if a future need
  demands SOME indicator, that's a small muted `checkmark.seal` icon + `.help`
  tooltip, never a text capsule.
  - The full verdict is still available **on demand**: the reader's assistant
    strip (`assistantBanner`), and the Assistant panel's per-message detail
    (`AssistantMessageDetailView`, which spells out "Trusted sender (on your
    allowlist)" / "Assistant: looks fine" via `VerdictWording.detailLabel`) and
    activity feed (`AssistantActivityView`'s `ActivityRow`, which keeps its
    short fixed-width pill but adds the same explanation as a `.help` tooltip).
- **`VerdictWording`** (`Features/Assistant/VerdictWording.swift`) — the ONE
  place list/reader/assistant phrasing agrees, so a "Spam"/"Review" pill's
  hover text, the reader banner, and the Assistant panel never say three
  different things about the same verdict:
  - `title(for:from:reason:)` — a hedged headline ("Possible sender mismatch" /
    "Assistant thinks this may be spam" / "Unknown sender"), never a bare
    conclusion like the retired "Assistant flagged this as spam".
  - `evidence(for:from:reason:)` — the supporting line: observed domains when
    `SenderMismatchEvidence` finds a claimed-vs-actual domain pair, else the
    model's own reason text.
  - `explanation(for:)` / `detailLabel(for:)` — the on-demand "why", for
    surfaces with room to spell a verdict out. `.wouldFlag`'s short pill label
    is **"Review"** (0.0.76 — was "Flag?"/"Would flag": neither said what was
    being asked of the user); `detailLabel(for: .wouldFlag)` carries the
    spelled-out form, "Needs review — assistant thinks this may be spam", for
    surfaces with room to say more (`AssistantMessageDetailView`) — the short
    pill and the spelled-out sentence are deliberately different strings, not
    the same one truncated.
  - `SenderMismatchEvidence.detect` is pure and deterministic: it trusts the
    From header for the real sending domain, and only uses the model's
    free-text `reason` to find a SECOND, contrasting domain — never for the
    verdict itself. A lone domain is not evidence of anything.
- **`ContactChip`** (`UI/ContactCardView.swift`) gained `showsAddress: Bool =
  false`. On (the reader's **From** row only — `RecipientRow(..., showsAddress:
  true)`), the chip shows the display name on one line and the **raw address**
  muted beneath it, always visible (not only on hover/click), plus a trailing
  `chevron.down` + `.help` making "click for the full contact card" explicit.
  Off (To/Cc, and every other caller) it's the original single-line chip — a
  row of ten two-line To/Cc chips would be its own noise problem. Whenever a
  warning discusses a sender's domain, the address it's talking about must be
  sitting right there, not one click away.

| Job | Use |
|-----|-----|
| Icon-only action in a toolbar | `HoverIconButton` (or `TriageButton` in a dense triage cluster) |
| Occasional actions collapsed behind one labeled overflow menu | `MoreActionsChip` ("More ⌄") — text label, not an icon; built from the `MessageActions` oracle |
| Toggleable filter / a view option | A `MenuPanel` row inside a `MenuChip` popover (the list's View menu) — active = an accent ✓ in the check column; pink = hover/focus only |
| Show a current state + change it from a menu | `MenuChip` (selector glyph for pick-one-of-N) |
| Primary action in a form/compose | native `Button(...).buttonStyle(.borderedProminent)` (e.g. **Send**, **Save**) |
| Secondary / inline text action | native `Button(...).buttonStyle(.link)` or `.bordered` |
| Alert / sheet / confirmation buttons | native `Button(..., role:)` — system styling, **no** custom component |
| Menu / context-menu items | native `Button` inside `Menu` / `.contextMenu` — system styling |
| Destructive action | confirm first (see DESIGN.md → Destructive actions) before deleting |

Native system buttons (alerts, menus, form Save/Send/Add) are **correct as-is** —
don't wrap them in hover components. The hover-chip components are only for
**icon buttons and pills** that live in our custom chrome.

---

## Cross-component interaction patterns

- **Pointer cursor:** anything that does something on click switches to
  `NSCursor.pointingHand` on hover. Built into every component above. (Text inputs
  use the I-beam instead.) A bare `Button`/`Image` you add yourself won't have it —
  another reason to use a component.
- **Selection:** message list = a **muted** `Theme.accentNSColor` full-width
  fill (`Theme.selectionFillAlpha`/`selectionFillAlphaFocused`) plus a solid
  accent edge bar (`Theme.selectionEdgeBarWidth`), drawn by the NSTableView row
  view (`BrandSelectionRowView`; see ▸ Rows above for the full rationale — 0.0.76),
  at two levels — the selected conversation tinted, the active message barred
  (`ListSelectionLevel`, 2026-10-02). The same drawing (`ListSelectionLevel.paint`
  via `SelectionLevelBackground`) paints a `MenuPanel`'s hover/keyboard
  highlight (as `.conversation`, the tint without a bar — the panel's state is
  a ✓). The sidebar marks its active row and scope by dimming every other
  row (`SidebarRow`), never by this or a fill. Settings/utility rows =
  `HoverRow`'s grey 0.30. One selection highlight per list.
- **Hover background:** subtle `secondary` fill, fading in ~0.12s.
- **Motion (the sweetness-pass doctrine, 0.0.57):** motion is only ever a
  **response to the user's own action** — never ambient, no shimmer/skeletons,
  no morphing transitions (ROADMAP's aesthetic north star). Tokens:
  `Theme.spring` (0.28/0.85 — capsule slide, star pop, toast entry; the
  sidebar chevron's curve promoted app-wide) and `Theme.draw` (0.35s easeOut —
  one-shot stroke draws). Every animation checks
  `accessibilityDisplayShouldReduceMotion` and degrades to the instant state
  (the `BirdOnWire` precedent). Interaction-gating is load-bearing: a re-render
  (selection change, list reload) must never replay a gesture's animation —
  key the trigger to the gesture, not to the state it produced.
- **Narrow list column (compact header):** below `ListColumnLayout.compactWidth`
  (440pt of *column* width, measured on the column — never the window) the list
  header folds: the View menu chip drops to its icon + active-filter count
  (`ListViewMenuSummary.compactTitle`; the tooltip names the filters). The
  search field's options are ONE `HoverIconMenu` at every width (⇧⌘F keeps
  working); below `twoRowWidth` the View menu + compose move to the titlebar
  strip. The search
  field compresses with the column but never below
  `ListColumnLayout.searchFieldMinWidth` (140pt). Nothing in the header may ever
  render wider than the column — an overflowing HStack clips under the sidebar.
- **Narrow reader column (toolbar folding):** the same pattern for the reader's
  action toolbar, through `ReaderColumnLayout` (measured on the reader column —
  never the window). Below `compactWidth` (740pt) the labeled Reply / Reply All /
  Forward buttons go icon-only with `.help` carrying the label (the reply group
  keeps its documented borderless treatment — same buttons, just icon-only;
  Load Images lives in the metadata header, not this toolbar, so it isn't part
  of this fold); below `overflowWidth` (560pt) the file cluster
  (flag/read-unread/archive/trash/spam) folds into the SAME labeled `MoreActionsChip`
  that already holds the occasional actions (0.0.76) — one overflow destination,
  not a second "…". Every label-bearing toolbar control is
  `.fixedSize()` — **nothing in the toolbar may ever wrap onto two lines or
  truncate a label**; fold earlier instead. Thresholds and the no-dead-zone
  arithmetic are pinned in `ReaderColumnLayoutTests`.
- **Drag & drop (reorder):** show an **insertion line** (2px accent capsule) at the
  exact drop slot, plus a **drop-into ring** for whole-container targets. See
  `Features/Sidebar/SidebarDnD.swift` (`AccountReorderDelegate`,
  `ContainerDropDelegate`). Reuse this pattern for any future reorderable list —
  never ship position-less drag with only the system "+" cursor.

---

## Documented exceptions (intentional, not deviations to "fix")

- **Inline search-clear "✕"** in the list search field is a plain `Button`
  (tertiary, lives *inside* the input box) — adding a hover chip there would look
  wrong. Inline field affordances may stay native.
- **Reader reply / reply-all / forward** are borderless **labeled** toolbar buttons
  (text + icon), a deliberately different treatment from the right-side
  `TriageButton` icon cluster. Two groups, two styles, on purpose.

If you add a new exception, list it here with the reason — otherwise it reads as an
accidental inconsistency.

---

## Checklist before adding/merging UI

- [ ] Reused an existing component (didn't inline a button/pill/row/input).
- [ ] If new, its spec is written in this file **and** it's a reusable `View` in `UI/`.
- [ ] Sizes/radii/colors come from `Theme` or match the component's cluster.
- [ ] Clickable → pointer cursor; hover → subtle highlight; selectable → accent.
- [ ] No new one-off that duplicates an existing shape.
