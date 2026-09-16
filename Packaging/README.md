# Packaging Vireo for direct download

Goal: a single notarized `Vireo.app` the user **drags into /Applications**.
No Homebrew, no Terminal, no `notmuch`/`mbsync` on their system. We bundle the
helper binaries and their dylibs inside the app.

This is GPL-compliant for direct distribution: we ship GPL binaries and publish
their source + these build scripts. (We deliberately do **not** target the Mac
App Store — GPL + sandbox make that impossible. See README.)

## Bundle layout

```
Vireo.app/
└── Contents/
    ├── MacOS/Vireo            # the Swift app
    ├── Helpers/                  # bundled CLI tools (resolved by BundledTools.swift)
    │   ├── mbsync
    │   └── notmuch
    └── libs/                     # vendored dylibs, @executable_path-relative
        ├── libxapian.*.dylib
        ├── libgmime*.dylib
        ├── libglib*.dylib
        └── … (openssl, sasl, talloc, zlib, etc.)
```

The app never relies on PATH. `BundledTools.path(for:)` resolves
`Contents/Helpers/<tool>` and passes an app-managed config so we don't touch the
user's `~/.mbsyncrc` or global notmuch config.

## Pipeline (one-time to set up, scripted thereafter)

1. **Build the tools from source** with `Packaging/build-tools-src.sh` (pinned
   versions, cached in `~/Code/Vireo/.tools/`, resumable per-package).

   **Never copy binaries from Homebrew.** Homebrew targets the *build machine's*
   OS: in 0.0.37–0.0.46 that shipped `minos 26.0` helpers inside a
   `LSMinimumSystemVersion 14.0` app, and on macOS 15 xapian's query parser
   called a libc++ symbol that OS doesn't have — a NULL jump on every
   range-bearing notmuch query (the 2026-07-16 crash storm). The script builds
   everything with `MACOSX_DEPLOYMENT_TARGET=14.0`; both `build-helpers.sh` and
   `make-release.sh` verify `minos` on every staged binary and refuse to ship
   otherwise. (Still arm64-only; Intel would add a second slice + `lipo` here.)

2. **Vendor + relink dylibs** with `dylibbundler`:
   ```bash
   brew install dylibbundler
   for tool in mbsync notmuch; do
     dylibbundler -of -cd -b \
       -x "Vireo.app/Contents/Helpers/$tool" \
       -d "Vireo.app/Contents/libs/" \
       -p "@executable_path/../libs/"
   done
   ```
   `dylibbundler` copies every non-system dependency into `libs/` and rewrites
   the install names. Verify with `otool -L Contents/Helpers/notmuch` — nothing
   should point at `/opt/homebrew` or `/usr/local`.

3. **Code-sign** everything inside-out (helpers + libs first, app last), hardened
   runtime on:
   ```bash
   codesign --force --options runtime --timestamp \
     --sign "Developer ID Application: <you>" \
     Vireo.app/Contents/libs/*.dylib \
     Vireo.app/Contents/Helpers/* \
     Vireo.app
   ```

4. **Notarize + staple**:
   ```bash
   ditto -c -k --keepParent Vireo.app Vireo.zip
   xcrun notarytool submit Vireo.zip --keychain-profile "AC" --wait
   xcrun stapler staple Vireo.app
   ```

5. **Package** as a `.dmg` with an /Applications symlink (the drag target), e.g.
   via `create-dmg`.

## First-run UX (in-app, no Terminal)

On launch with no accounts configured, the app:
1. Writes `notmuch-config` + per-account `mbsyncrc` under
   `~/Library/Application Support/Vireo/`.
2. Creates the Maildir there.
3. Prompts for account + password (→ Keychain), runs the first `mbsync` + `notmuch new`
   behind a progress UI.

The user never sees a config file or a shell.

## How a release happens

CI cuts it. Merging a version bump to `main` builds, signs, notarizes, staples,
uploads and publishes the appcast on the self-hosted macOS runner — the same
`vireo-ci` Tart VM Shrike releases from. Merging anything else does not.

```bash
Packaging/bump-version.sh          # patch bump (0.0.75 → 0.0.76)
Packaging/bump-version.sh 0.1.0    # or explicit
# add a ReleaseNote for the new version in Vireo/Features/WhatsNew/ReleaseNotes.swift
# open the MR, get CI green, merge — the release job does the rest
```

`bump-version.sh` moves BOTH version keys. That is its whole reason to exist:
`MARKETING_VERSION` is what people read, `CURRENT_PROJECT_VERSION`
(CFBundleVersion) is what Sparkle compares, and a release that moves only the
first is invisible to every installed copy. 0.0.34 shipped that way; 0.0.75
nearly did, on two adjacent lines with the rule written in the comment between
them.

"Has this version shipped?" is answered by the published appcast, not by git
tags — Sparkle reads the appcast, the repo carries no `v*` tags, and a tag can be
force-pushed away while a shipped version cannot be unshipped.
`scripts/ci/release-needed.sh` makes that call and is the reason an ordinary
merge passes through the release job in a second.

### Cutting by hand

Still supported, and the fallback when the runner VM is down (app releases only
happen while the Mac hosting it is awake):

```bash
Packaging/preflight-release.sh     # ~2s — every prerequisite, all failures at once
SIGN_ID="Developer ID Application: Matthew Blum (NLJAPE8842)" \
  NOTARY_PROFILE="Vireo" bash Packaging/make-release.sh
bash Packaging/gitlab-release.sh Vireo-<version>.dmg
```

Run the preflight first. Without it, a stale credential or an unbumped build
number surfaces only after 20 minutes of building and waiting on Apple — which
is exactly how 0.0.75 burned a full notarization pass.

- `preflight-release.sh` — toolchain, signing identity, notary profile (telling a
  missing keychain item apart from an Apple outage), Sparkle key, OAuth client,
  upload host, GitLab token, and whether the version has actually moved.
- `make-release.sh` — Release build → `build-helpers.sh` (bundle universal
  `mbsync`/`notmuch` + dylibbundler) → `sign-and-notarize.sh` (steps 3–4, inside-out
  sign + notarize + staple) → build/sign/notarize the DMG.
- `gitlab-release.sh` — upload the DMG to the `vireo/releases` package registry,
  regenerate + EdDSA-sign `appcast.xml`, push it to the feed branch, create the Release.
  Token from `VIREO_GITLAB_TOKEN` (how CI supplies it) or the keychain
  (`security … -s gitlab-token`); cached Sparkle tools in `.sparkle-tools/`.

The notarytool keychain profile is named **`Vireo`** on both dev Macs and the
runner VM. Earlier docs said `"Apple Developer"` — that profile exists but its
credentials are stale, and following the old name gets a confusing 401.

### TODO

- [ ] Universal (arm64 + x86_64) helper binaries — today's bundle is arm64-only.
