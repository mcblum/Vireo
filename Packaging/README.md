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

## Scripted pipeline (done)

The manual steps above are now wired into one-shot scripts. A full release is:

```bash
# 1. bump MARKETING_VERSION + CURRENT_PROJECT_VERSION in project.yml, then:
SIGN_ID="Developer ID Application: Matthew Blum (NLJAPE8842)" \
  NOTARY_PROFILE="Apple Developer" bash Packaging/make-release.sh
# → Vireo-<version>.dmg at the repo root (signed, notarized, stapled — app + DMG)

# 2. publish to the public GitLab releases project + Sparkle appcast:
bash Packaging/gitlab-release.sh Vireo-<version>.dmg
```

- `make-release.sh` — Release build → `build-helpers.sh` (bundle universal
  `mbsync`/`notmuch` + dylibbundler) → `sign-and-notarize.sh` (steps 3–4, inside-out
  sign + notarize + staple) → build/sign/notarize the DMG.
- `gitlab-release.sh` — upload the DMG to the `vireo/releases` package registry,
  regenerate + EdDSA-sign `appcast.xml`, push it to the feed branch, create the Release.
  Needs a GitLab api token in the keychain (`security … -s gitlab-token`) and the
  cached Sparkle tools in `.sparkle-tools/`.

### TODO

- [ ] CI (GitHub Actions / local runner) to produce a release artifact on tag.
- [ ] Universal (arm64 + x86_64) helper binaries — today's bundle is arm64-only.
