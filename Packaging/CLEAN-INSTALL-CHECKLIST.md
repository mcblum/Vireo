# Clean-install checklist

Every serious bug in 0.0.6–0.0.11 was the same shape: **it worked on the dev's Mac
because Homebrew (and a hand-made config) were present, and broke on a clean machine.**
This checklist exists so that never ships again.

Run it before cutting a release. Part A is automated and cheap — run it every time.
Part B needs a live account and a human, so do it before any *wider* distribution or
after touching sync/TLS/accounts.

## A. Automated (run every release) — `Packaging/smoke-test.sh`

Builds nothing on its own; point it at a Release `.app` (or let it use the one
`make-release.sh` produced). It runs the **bundled** `mbsync`/`notmuch` in a
Homebrew-free environment and asserts:

1. Helper binaries are present + executable in `Contents/Helpers/`.
2. No dylib links to `/opt/homebrew` or `/usr/local` (nothing escapes the bundle).
3. Both helpers launch with **no Homebrew on `PATH`** (every dylib resolves).
4. The bundled `notmuch`, with the config the app generates, **indexes a maildir**.
5. No dev-only defaults shipped (no hardcoded account, no private AI server).

```sh
# after a Release build (make-release.sh leaves build/dd-release/…):
Packaging/smoke-test.sh
# or against an arbitrary app:
Packaging/smoke-test.sh /path/to/Vireo.app
```

This is also wired into CI (see `.gitlab-ci.yml`, the `clean-install-smoke` job).

## B. Manual — real account, on a genuinely clean profile

The smoke test can't exercise the GUI, real IMAP auth, or live TLS. Do this the first
time and whenever sync/accounts/TLS change. **Use a fresh macOS user account** (fastest
"clean machine": no Homebrew, no `~/Library/Application Support/Vireo`, no `~/Mail`):

1. Copy the notarized `Vireo.app` (or mount the DMG) into the clean account. Launch it.
2. It opens to **"Add an account"** — no pre-configured account. ✅ (regression: 0.0.10)
3. Add a real IMAP account (ideally a self-hosted / Let's Encrypt server, not just
   Gmail — that's what surfaced the TLS bug). Connection test passes.
4. Sync runs with **no "mbsync not found"** and **no SSL / "unable to get local issuer
   certificate"** error. ✅ (regressions: 0.0.10, 0.0.11)
5. Mail **appears in the list** and is searchable — it doesn't sit forever on
   "Performing initial sync." ✅ (regression: 0.0.12)
6. Open a message: it renders; the window doesn't jump on load.
7. Open the **Inspector ▸ Logs** tab (works even with the AI assistant off) and confirm
   there are no errors.
8. Optional: enable the AI assistant, point it at an Ollama server, confirm summaries /
   spam review work.

If A and B both pass on a clean profile, the build is safe to distribute.
