# Backups, the Vault, and Purgatory

**Status:** Phase A **SHIPPED in 0.0.52** ("Mail your server can't lose", 2026-07-23 —
cut 61b5d2b, notarized + appcast live). Phase B **COMPLETE as of 0.0.55** — §2.4's
chunked/resumable DR-scale restore and restore-to-original-folder shipped in 0.0.53;
§2.5's retention pruning + picker shipped in 0.0.55 (see the deviations below).
Phase C not started; its worklist is tracked in the maintainer's implementation log.

### Phase A as-built deviations

Phase A shipped exactly as designed except for the following, all intentional and
all deferred to a later phase per the implementation log's stage notes:

- **Retention picker deferred to Phase B.** §2.5's "keep forever / prune after N
  years" control was left out of the Settings ▸ Backups pane — nothing implemented a
  pruning sweep yet, so the control would have been dead. Since closed: picker + sweep
  shipped in 0.0.55 (see the "Retention pruning + the §2.5 picker" bullet below).
- **Bulk restore is chunked + resumable as of 0.0.53** (§2.4's DR-scale requirement).
  `restoreToInbox` now enqueues into the sidecar's `restore_queue` table and drains it
  `PurgatoryEngine.restoreChunkSize` (500) messages at a time. Three things are worth
  knowing before touching it:
  - **Order within a chunk is hardlink → index → tag flip, and that order is load-bearing.**
    Until the hardlink is *indexed* the message still looks vault-only, and §2.2's
    reconcile sweeps vault-only ids straight back into Purgatory — so a tag-flip-first
    restore races the reconcile for the entire length of the job. Because the flip comes
    last, a failure has nothing to roll back: the id is simply never tagged. This
    replaced Phase A's UI-first-plus-rollback shape (one path now, not two).
  - **Resume indexes before it processes anything.** An interrupted job can leave a file
    hardlinked but unindexed; without that first pass the resume would link a *second*
    copy and the next sync would push a duplicate to the server.
  - **The per-chunk index pass is `AppState.reindexOnly()`, not `reconcileIndex()`** —
    still the one indexer (never a private `notmuch new`), but without the hygiene /
    inbox-adoption / assistant-review cascade, which a 200-chunk job would otherwise run
    200 times and march the model across every restored message. One real
    `reconcileIndex()` runs when the job finishes.

  Progress and a Stop control live in the message-list footer (jobs of ≥25 messages).
  Stop is exactly equivalent to quitting: the queue is durable, so either resumes at
  the next launch.
- **Orphaned-account restore → the destination picker, SHIPPED in 0.0.53** (ruled +
  ratified 2026-07-24). A purgatoried message whose owning account (the vault path's
  account segment) no longer matches any configured account parks durably in the queue
  (`failed = 2`) and raises a confirmationDialog — one button per configured account,
  "Leave in Purgatory" to decline. Deliberately NOT a persistent old→new account
  mapping table: one decision at restore time, no stored mapping to go stale.
  Multi-account batches with LIVE owners route per-message automatically and never see
  the picker; the chosen account is a per-row FALLBACK, and rows keep their own restore
  mode through the retry. An unanswered picker re-offers at the next launch (the rows
  are the state); Cancel drops them and the mail stays safely purgatoried.
- **Restore to original folder SHIPPED in 0.0.53** (§2.4's second verb, all five
  purgatory action surfaces via the `MessageActions` oracle). Rides the same durable
  queue — each row carries its restore MODE (`to_original`), so a quit mid-job resumes
  with the right semantics. Non-inbox destinations do NOT gain `tag:inbox` (Archive
  returns to Archive without surfacing in the inbox); an id with no recorded
  `orig_folder` falls back to Inbox rather than failing.
- **Retention pruning + the §2.5 picker SHIPPED in 0.0.55** (owner rulings
  2026-07-30). As built: the horizon is Forever (default) / 1 / 2 / 5 years — one flat
  label:control Picker row in Settings ▸ Backups. **Age basis is the sidecar's
  `vaulted_at`**, not the message's own Date header (KISS: it's the only datum the
  sidecar has, and for the condemned-aged-out population the two are near-identical).
  The sweep (`VaultRetentionSweeper`, at most daily from `afterSync`'s full pass, and
  it runs even when the vault toggle is OFF — retention governs the existing archive
  independently of whether new links are made) prunes ONLY invisible vault-only
  copies: **Fallen-TAGGED mail is excluded outright** (visible mail never silently
  ages out; Clear Fallen / Delete Forever stay the user's explicit exits), as is
  anything on the restore queue in ANY state and anything with a live file (per-chunk
  vault-only re-check via `fileSets` + a belt-and-braces `st_nlink == 1` stat at
  unlink time). Sidecar rows are dropped immediately after their files, and the
  **zero-file row GC runs on EVERY sweep, Keep Forever included** — it is the
  inode-reuse protection (a stale row makes `knownInodes()` silently skip a future
  message that lands on the recycled inode), not hygiene. No tombstones are written
  and the condemned table is never consulted. UX: **tightening the horizon shows a
  count-bearing confirmation** ("remove up to ~N on the next sweep", counted from
  rows older than the cutoff) before the setting takes effect; Cancel reverts the
  picker; loosening applies immediately.
- **Drafts are excluded from vaulting.** `VaultKeeper` skips Drafts-role folders
  entirely (folder-role override, or a bare "Drafts" path-component fallback) — a
  draft can never become vault-only, so it needs no tombstone or Purgatory handling.
- **The vault-path-staleness fix.** `[maildir] synchronize_flags=true` can rename a
  message's indexed files — including its vault copy — the moment notmuch reconciles
  a bare vault filename against the message's tags, so the sidecar's recorded
  `vault_path` can go stale before it's read. Fix: every filesystem operation
  (restore, delete-forever, tombstone-honoring) resolves the CURRENT vault file live
  via notmuch (`vaultFiles(among:)` / `currentVaultFile(forMessageID:)`), never
  trusting the sidecar path directly. The sidecar path is advisory/lookup-key only.
- **Restore hardlinks from the vault copy itself**, rather than writing a wholly new
  inode — so the restored `INBOX/new` file and the vault copy share one inode. This
  is a stronger, zero-cost variant of §2.4's "restored file... will itself get
  vaulted": the inode-keyed dedup (Stage 1's primary key) already recognizes it as
  known, so no re-vaulting occurs.
- **"Purgatory" vs "Fallen" — RULED: "Fallen", the whole thing (0.0.53, owner ruling
  2026-07-24).** The tag is now `vireo::fallen` and every identifier follows
  (FallenEngine, fallenTag, the "fallen" sidebar id). Pre-rename stores migrate
  automatically: `FallenEngine.migrateLegacyTag` retags `vireo::purgatory` →
  `vireo::fallen` on the first reconcile of each run, `NotmuchClient.excluding`
  keeps the legacy tag hidden until that lands, and a persisted "purgatory"
  sidebar selection remaps at load. The ONE deliberate survivor is the vault
  sidecar's `purgatory_state` TABLE — its 0.0.52 on-disk name stays, because
  renaming it would reset every existing store's sweep watermark. This doc's
  older design prose says "Purgatory" where it's describing that history.
**Origin:** user report — a family IMAP server lost data across FreeBSD upgrades; when
clients re-synced, IMAP semantics deleted a decade of mail from every device. The user
wants (a) the local delete to not happen, (b) an automatic local archive they can dig
through or restore from, and (c) offsite copies for full DR.

---

## 1. Viability assessment

**Highly viable — the architecture makes this almost unfairly easy.** Three properties
of the mbsync → Maildir → notmuch stack do most of the work:

1. **Maildir files are immutable.** mbsync renames files to change flags but never
   rewrites content. An immutable file on APFS can be protected with a **hardlink**:
   zero bytes of extra storage, and when mbsync expunges the original, the linked copy
   keeps the inode (and the bytes) alive. No git, no diffs, no copy-on-write machinery.
2. **notmuch identity is the Message-ID, not the file.** Tags live in the Xapian DB
   keyed by message-id; a message with *any* surviving file under the indexed root stays
   searchable with all its tags intact. So "don't lose the message when the server
   purges it" reduces to "make sure one file survives somewhere notmuch can see."
3. **Nests are saved notmuch queries.** "Purgatory" is one tag plus one built-in nest —
   no new list infrastructure.

**Why not git ("git-diff-esque")?** Version history is the wrong tool for immutable
objects: messages never change, so there are no diffs to store — only presence/absence.
Git would add pack-file bloat, repack pauses on a 10 GB maildir, and an opaque on-disk
format. A hardlink vault gives the same guarantee (nothing ever silently disappears) at
zero marginal cost, in a format that is itself a Maildir — greppable, `notmuch`-indexable,
restorable by hand with `cp` in a disaster. Reject git.

**What already exists** (build on it, don't duplicate):

- `SyncForensics` (Backend/Sync/SyncForensics.swift) already snapshots `.mbsyncstate`
  journals and takes rotated, gzipped `notmuch dump` **tag backups** before syncs, with a
  prompted restore in Settings ▸ Diagnostics. The vault protects *message bytes*; the tag
  dumps protect *tags*. Together they cover the whole store. The offsite bundle (Phase C)
  should carry both.
- The mail-event stream (`AppState.mailEvents`) gives us user-intent signals (trash,
  spam, delete) needed to distinguish "the user deleted this" from "the server lost this."
- `Expunge Near` in MbsyncConfig.swift:100 is the deletion vector this design defuses —
  we deliberately do **not** change sync semantics (see §6, Rejected alternatives).

**Cost:** disk is ~zero until a disaster (hardlinks), then exactly the size of the lost
mail — which is precisely when the user is glad to pay it. Runtime cost is one directory
walk + link pass per sync (fast; incremental by inode).

---

## 2. Design overview

Three layers, shipped in three phases:

| Layer | What it does | Phase |
|---|---|---|
| **The Vault** | Continuous hardlink mirror of every message file, per account, excluded from mbsync, indexed by notmuch | A |
| **Purgatory** | Post-sync reconcile detects messages whose only surviving copy is the vault's, tags them, surfaces them in a built-in nest with Restore | A |
| **Offsite** | Periodic copy of Vault + tag dumps to a user-chosen destination; documented DR flow | C |

### 2.1 The Vault

- **Location:** `~/Mail/Vault/<account-maildir>/<folder-path>/cur/…` — mirrors the
  account's folder structure so "restore to original folder" is possible later. Lives
  under `~/Mail` **by construction** so hardlinks are guaranteed same-volume. Name must
  NOT start with a dot (notmuch skips dotfiles) and MUST be excluded from mbsync:
  add `!Vault*` to the generated channel `Patterns` in MbsyncConfig (alongside the
  existing negatives) so no channel ever pushes or pulls it.
- **When it runs:** a `VaultKeeper` pass immediately **before** each `mbsync` invocation
  (so this sync's expunges can't outrun it) and once after indexing (to catch files that
  arrived in the same tick). Walk each account maildir; any message file whose inode is
  not yet linked into the vault gets `link(2)`'d in.
- **Dedup:** primary key = inode (a flag rename keeps the inode — no re-link needed).
  Secondary key = (message-id, content SHA-256) to avoid doubling storage when a
  UIDVALIDITY reset re-downloads the same mail as new files (the 2026-07-10 failure
  class). Keep the (inode → vault path) and (id+sha → vault path) maps in a small
  SQLite or JSON sidecar in Application Support — never inside `~/Mail`.
- **Vault filenames:** fresh maildir-unique names WITHOUT flag suffixes (the vault is
  not a live mailbox; flags are notmuch's job). Record original folder + original
  filename in the sidecar.
- **Default ON.** The whole point is protection *before* the user knew they needed it,
  and the idle cost is ~0 bytes. Settings can turn it off (see §2.5).
- **The Vault is indexed, so every query must be scoped.** Living under the notmuch
  root is the point (§2.2 reconciles against the index), but it means a message whose
  live files were expunged survives in the index with its tags intact — `unread`,
  `kind/*`, everything. Folder-scoped views are immune for free (`Vault/x/INBOX` is
  not `x/INBOX`); **tag-scoped views are not**, and shipped 0.0.74 badging Flock
  unread counts made entirely of deleted mail over an empty inbox. Any all-mail view
  must narrow through `QueryBuilder.allMailScopeClause`, which requires a file under
  a live account maildir. It must stay a POSITIVE clause: `not path:"Vault/**"` looks
  equivalent and is catastrophic, because the Vault hardlinks nearly every message
  (109,907 of 109,941 in the maintainer's store) — the negation blanks the mailbox.

### 2.2 Reconcile → Purgatory

Runs after each sync + index, from the same code path as the existing post-sync
reconcile work. For each message-id whose **file set has become vault-only** this pass:

0. **Already condemned?** If the id was sitting in a **Trash- or Spam-role folder** at
   the last pre-sync snapshot → the server's own retention sweep collecting it is
   expected housekeeping, not loss. Skip it silently: no tag, no log line, no
   mass-loss count. **Keep the vault copy** — it costs ~48KB and is by then the only
   copy in existence; when it ages out is the §2.5 retention picker's decision, not a
   hardcoded delete on the sync path. (Owner ruling 2026-07-27, after Gmail's 30-day
   Trash purge put 22 auto-screened promos into Fallen: *"we don't want to annoy the
   user by showing them things that they let sit for 30 days in the trash / spam"*.)

   §2.3's tombstones were meant to cover this and can't: they only record
   **Vireo-initiated** deletions, whereas this is the *server* expiring mail on its own
   schedule with no local action to hook.

   **The folder must be captured BEFORE mbsync runs** (wired beside the pre-sync vault
   pass, into the `condemned` sidecar table). By reconcile time the only file left is
   the vault copy, and neither surviving signal can stand in: the vault path records
   where a message was **first** vaulted — an inbox message trashed later keeps its
   `INBOX` path — and the `deleted` tag is written only by Vireo's own trash action, so
   mail filed by the server, the screener, or another client carries none (measured
   2026-07-27: 32 of 60 live Trash messages). The snapshot is rewritten wholesale each
   pass, so a message rescued *out* of Trash stops being condemned on the next tick.

1. **Moved, not lost?** If the id still has any non-vault file *anywhere* (another
   folder, Trash, Spam, All Mail, another account) → do nothing. This is Matt's rule 2:
   the server said it lives elsewhere now; believe it. (With notmuch this is one
   files-list check — dedup by id makes it trivial.)
2. **Tombstoned?** If the id is in the tombstone store (§2.3) → the deletion was
   user-intended. Quietly delete the vault copy too (or keep per retention setting) and
   drop the tombstone. Never show it in Purgatory.
3. **Otherwise → Purgatory.** Add `tag:vireo::purgatory`, remove `tag:inbox` (so inbox
   counts don't include ghosts; keep unread state as-is). The message stays fully
   searchable with all its tags — that's property 2 doing the work.

**Built-in "Purgatory" nest** (query: `tag:vireo::purgatory`), shown in the sidebar
only when non-empty — like a system smart mailbox, not a permanent fixture. Naming:
Matt called it Purgatory; if a bird-themed name is wanted, "Fallen" (out of the nest)
is the obvious candidate — decide at build time, it's one string.

**Mass-loss alarm:** (condemned ids are excluded before this count — 60 promos aging
out of Trash on the same night is routine, not a headline) if a single reconcile sends
more than a threshold to Purgatory
(suggest: >50 messages or >10% of the account, whichever is smaller), post a banner:
*"The server for <account> no longer has N messages. Vireo preserved them in
Purgatory — nothing was deleted locally."* This turns the user's disaster scenario
from silent loss into a headline.

### 2.3 Tombstones (intent tracking)

Without this, every expunged Trash message haunts Purgatory forever. Any
**Vireo-initiated** permanent deletion writes a tombstone (message-id + date + reason):

- Trash expunge / "Delete forever" actions
- Spam purge
- Retention/workflow deletions (the workflows engine's future retention sweeps)
- Account deletion already purges the maildir — also purge that account's vault + sidecar

Store: small append-only table in the sidecar DB, pruned after the id is confirmed gone
(or after ~90 days). Deletions made in *other clients* (Apple Mail on the same account)
can't be tombstoned — those will land in Purgatory. That's the correct bias: a false
"preserved" costs a glance; a false "deleted" costs the mail. Purgatory's own
"Delete forever" (with the standard confirm — DESIGN.md rule) is the escape hatch, and
a "Clear Purgatory…" bulk action keeps other-client-heavy users sane.

### 2.4 Restore

Context menu + toolbar in the Purgatory nest, multi-select capable:

- **Restore to Inbox** — hardlink the vault file into `<account>/INBOX/new/` under a
  fresh maildir name, `notmuch new` (via the existing `reconcileIndex()` single-indexer
  path — the 0.0.37 lesson: never run a private `notmuch new`), re-add `tag:inbox`,
  drop `tag:vireo::purgatory`. The next sync's `Push New` uploads it to the server;
  mbsync `Create Both` (already relied on by workflows) creates missing folders.
- **Restore to original folder** — same, into the folder path recorded in the sidecar.
  (Phase B; needs the folder metadata that Phase A already records.)
- **Keep the vault copy after restore.** It's the backup; the restored file is a new
  inode and will itself get vaulted. The id+sha dedup prevents double-storage.
- **Bulk restore must be batched and resumable** (the DR case is "restore 100k
  messages"): chunk the link pass, one index pass per chunk, progress UI, safe to
  quit mid-way. Route heavy work through `lane: .background` (InteractiveGate).

### 2.5 Settings ▸ Backups pane

Flat label:control rows per the 0.0.44 Appearance ruling — no per-setting prose stacks:

- Vault on/off (default on) · vault size on disk (real bytes, i.e. vault-only inodes,
  not the hardlink-inflated `du`) · message count · Purgatory count
- Retention: Keep forever (default) / prune vault-only messages older than N years —
  SHIPPED in 0.0.55; see the as-built deviation above for the rulings (`vaulted_at`
  age basis, Fallen excluded, zero-file GC always on, tighten-confirm UX)
- Phase C: offsite destination picker, last-backup timestamp, "Back Up Now"
- A short "what is this" footer linking to this doc's user-facing summary

### 2.6 Offsite backup + DR (Phase C)

- **Format: plain files, not a backup tool.** The vault is already a Maildir; the most
  durable offsite format is a copy of it. Bundle = vault mirror (incremental copy by
  sidecar-known filenames — effectively rsync semantics without shelling to rsync) +
  latest SyncForensics tag dump + the sidecar DB + a manifest. Destination = any
  folder the user picks (NAS mount, iCloud Drive, Google Drive folder, USB disk).
  Rejected: bundling restic/borg — more GPL payload, opaque format, and repository
  corruption becomes *our* support burden; a directory of RFC-5322 files cannot rot
  as a format.
- **Schedule:** piggyback on the sync timer (e.g. after sync, at most once per N hours,
  only if the destination is reachable). Never block sync on offsite.
- **DR flow (Matt's scenario 3, verified by design):** new machine/server → install
  Vireo, add the account → copy the offsite vault back to `~/Mail/Vault` + restore
  sidecar → first sync pulls the (empty or partial) server → reconcile finds every
  vault-only id → mass-loss banner → open Purgatory → Select All → Restore to
  Inbox/original folders → `Push New` repopulates the server. 100% of preserved mail
  comes back; tags come back via the bundled `notmuch restore` (prompted, per the
  SyncForensics 2026-07-13 ruling: never automatic).

---

## 3. Edge cases the implementation must pin with tests

- **Flag rename ≠ new file:** mbsync renames on flag change; inode-keyed dedup must not
  re-vault it, and the vault link must survive the rename (it does — same inode; test it).
- **UIDVALIDITY reset / full re-download:** same content, new inodes — id+sha dedup must
  prevent storage doubling; reconcile must NOT purgatory anything (files exist).
- **Bracket-less / synthetic Message-IDs:** use `normalizedNotmuchID` everywhere
  (the 0.0.45 lesson) — a vault keyed on the wrong id form silently no-ops exactly like
  the spam-tag bug did.
- **notmuch must actually index the Vault:** assert the generated notmuch config does
  not `new.ignore` it and the dir name has no leading dot.
- **Folder-scoped queries must not surface vault copies:** audit
  `SearchQueryTranslator` folder clauses; `folder:`/`path:` terms for real folders won't
  match `Vault/**`, but pin it. Purgatory messages must not appear in inbox/unread
  counts (`UnreadCounter`).
- **User deletes in Vireo → never in Purgatory:** trash → expunge → tombstone honored.
- **Other-client delete → Purgatory** (documented, deliberate).
- **Account deletion** purges vault + sidecar + tombstones for that account.
- **Restore round-trip:** vault-only message → Restore → next sync pushes to server →
  message now has live + vault files → not purgatory-tagged, single result in search.
- **Hermetic tests:** bare `AppState()` loads the real config — use
  `supportDirectoryOverride` + `VIREO_DATA_DIR` scratch maildirs (the 0.0.37/0.0.44
  lesson); real `notmuch` binary against a scratch store like the existing suites.

---

## 4. What this does NOT do (scope fences)

- **Does not change sync semantics.** `Expunge Near` stays; the local maildir keeps
  faithfully mirroring the server. Diverging from IMAP truth (e.g. refusing deletes)
  breaks every invariant the app is built on and turns mbsync state into fiction. The
  vault sits *beside* the mirror, not inside it. This directly answers the user's "I
  would want that local delete to not happen" — the delete happens to the *mirror*, but
  no bytes are lost and the message never leaves search.
- **Not versioning.** Messages are immutable; there is nothing to version.
- **Not a sync conflict resolver.** UIDVALIDITY forensics stay in SyncForensics.
- **Offsite is a copy destination, not a hosted service.** No Vireo cloud.

---

## 5. Phasing & rough effort

| Phase | Contents | Est. |
|---|---|---|
| **A (next cut)** | VaultKeeper + sidecar, MbsyncConfig `!Vault*` exclusion, reconcile → Purgatory, tombstones, built-in nest + Restore to Inbox, mass-loss banner, Settings pane (vault stats + on/off), tests | 2–4 focused sessions |
| **B** | Restore to original folder, batched/resumable bulk restore, retention pruning, Purgatory bulk actions | 1–2 sessions |
| **C** | Offsite destination + incremental copy + tag-dump bundling, DR doc, "Back Up Now" | 1–2 sessions |

Phase A alone fully solves the user's core complaint: after a server wipe, nothing is
lost, everything is findable, and one click brings it back.

---

## 6. Rejected alternatives (so they're not re-litigated)

- **Git-backed archive** — no diffs to exploit; pack bloat; opaque. §1.
- **mbsync one-way (`Sync Pull New Flags`, no `Gone`)** — mirror drifts from server
  forever; deleted mail piles into live folders; breaks "the list is the truth."
- **Copy (not hardlink) mirror** — doubles disk for every user always, to protect
  against a rare event hardlinks cover for free.
- **restic/borg for offsite** — format opacity + GPL payload + our support burden. §2.6.
- **Auto-restore on mass loss** — same reasoning as the SyncForensics tag-restore
  ruling (2026-07-13): a wrong automatic replay is worse than a prompted one. Banner +
  one-click, never automatic.
