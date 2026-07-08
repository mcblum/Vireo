# cyrus-sasl-xoauth2 — bundled SASL plugin for Gmail OAuth

Vendored source of the XOAUTH2 mechanism plugin for Cyrus SASL, from
https://github.com/moriyoshi/cyrus-sasl-xoauth2 (commit `36aabca`, MIT — see
COPYING). Only the sources needed to build the client plugin are kept;
autotools files are dropped because we compile directly with clang against the
macOS SDK's own SASL headers (`build-plugin.sh`).

## Why it exists

mbsync does IMAP auth through the **system** libsasl2
(`/usr/lib/libsasl2.2.dylib`), whose plugin directory `/usr/lib/sasl2` is
SIP-protected — no way to install an XOAUTH2 mechanism there. libsasl2 honors
the `SASL_PATH` environment variable, though, so Vireo compiles this plugin,
ships it inside the app, and points `SASL_PATH` at it when spawning mbsync
(see `BundledTools.childEnvironment`). Password accounts are unaffected:
`AuthMechs LOGIN` uses mbsync's built-in IMAP LOGIN, never SASL.

Verified empirically (2026-07-04): with `SASL_PATH` set, `AuthMechs XOAUTH2`
reaches Gmail's `AUTHENTICATE XOAUTH2` and gets `[AUTHENTICATIONFAILED]` for a
dummy token — the mechanism loads and the round-trip works. Without it, SASL
fails before ever talking to the server.

## Where it's built

- **Dev builds**: an XcodeGen post-build script compiles it next to the app
  (`$BUILT_PRODUCTS_DIR/sasl2/`) so Debug runs get OAuth sync too.
- **Release**: `build-helpers.sh` compiles it into
  `Vireo.app/Contents/libs/sasl2/`, and `sign-and-notarize.sh` signs it with
  the same Developer ID as the helpers (hardened-runtime library validation
  accepts same-team plugins).
