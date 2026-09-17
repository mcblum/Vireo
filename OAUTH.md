# OAuth (Gmail XOAUTH2)

Vireo can authenticate Gmail with OAuth instead of an app password. **Vireo
ships no Google OAuth client of its own**, so OAuth means registering your own
client (free, a few minutes) and pasting it into Vireo. This doc covers that,
and what shipping a client with the app would instead require.

## How auth resolves

Each account has an **auth method** (`password` or `oauth`). For OAuth, the
client credentials are resolved in this order:

1. The **Gmail server**'s client (`Settings → Servers → Gmail → Client ID /
   Client secret`), if set. One Gmail server, shared by every Gmail account.
2. Otherwise an **embedded default** bundled at `Vireo/Resources/oauth-client.json`
   — gitignored, and absent from source builds *and* from the public releases
   (since 0.0.78; `make-release.sh` refuses to package one). It exists only for
   someone distributing their own builds.

The OAuth flow itself is Authorization Code + **PKCE** with a loopback redirect
(`OAuthService.swift`) — the redirect listener binds 127.0.0.1 only, and the
authorization request carries a `state` nonce the redirect must echo (login-CSRF
defense). The refresh token is stored in Keychain
(`Vireo-oauth-refresh`); access tokens are minted on demand for SMTP and
written to a token file mbsync reads before each sync.

## Set up your own client

1. **Create a Google OAuth client** (one-time):
   - console.cloud.google.com → new project.
   - **OAuth consent screen** → External → add scope `https://mail.google.com/`
     → add your Gmail under **Test users**.
   - **Publishing status: flip to "In production" (unverified).** Do NOT stay in
     Testing: external Testing-mode apps get refresh tokens that **expire every
     7 days** when Gmail scopes are requested — sync would silently die weekly
     and look like a Vireo bug. Unverified-production costs only the
     "Google hasn't verified this app" interstitial (Advanced → continue) and a
     lifetime cap of 100 users — fine for personal/family use.
   - **Credentials → Create OAuth client ID → Desktop app** → copy the
     **Client ID** and **Client Secret**.

2. **Paste it into Vireo.** Adding a Gmail account with **Sign in with Google**
   selected shows *Client ID* and *Client secret* fields — fill them in there.
   They are saved on the **Gmail server**, so later accounts just pick the
   sign-in method, and you can edit them any time in
   `Settings → Servers → Gmail`.

3. **Save.** There is no separate sign-in button: saving the account opens your
   browser for Google's consent screen, then verifies IMAP and SMTP with a real
   XOAUTH2 token. You'll see an "unverified app" warning — expected for your own
   client (Advanced → proceed). If sign-in fails the account form stays open
   with the reason, and nothing is saved.

### Embedding a client at build time instead

Only useful if you distribute your own builds to other people:

```bash
cp Vireo/Resources/oauth-client.example.json Vireo/Resources/oauth-client.json
# edit oauth-client.json — paste your clientID + clientSecret
xcodegen generate    # so the new resource is bundled
```

`oauth-client.json` is gitignored and has never been committed. Leaving it
absent (the normal case) simply means every user brings their own client.

## Notes & limits

- **The "client secret" isn't truly secret** for a desktop app — Google says
  native apps can't keep one, and PKCE provides the security. Embedding it is
  standard (Thunderbird, mutt, etc. all do).
- **Unverified apps** (production or testing) are capped at **100 users over the
  project's lifetime** for restricted scopes, and show the unverified-app
  warning at consent. Fine for personal/family use; no verification needed.
- **Testing mode specifically** also expires refresh tokens after **7 days**
  (Gmail scopes aren't in the exemption list) — use unverified-production
  instead, per the setup steps above.
- **SMTP (sending) over OAuth is fully implemented here** and works once signed
  in. **IMAP (sync) over OAuth goes through `mbsync`**, which does SASL auth via
  the system libsasl2 — Vireo bundles the `cyrus-sasl-xoauth2` plugin and points
  `SASL_PATH` at it when spawning mbsync (the system plugin dir is
  SIP-protected; see `Packaging/sasl-xoauth2/README.md`). The generated mbsyncrc
  uses `AuthMechs XOAUTH2` + a `PassCmd` that reads the access token the app
  refreshes before each sync. App passwords remain the fallback.

## Public release

Full IMAP/SMTP needs the **restricted** `https://mail.google.com/` scope, so a
public release that lets *anyone* (not just test users) sign in requires:

- **Google OAuth verification** — brand verification (app name/logo, a publicly
  reachable homepage on an owned domain, and a privacy policy URL stating
  Limited Use compliance; ~2–3 business days) plus the restricted-scope review
  (scope justification — "it's an IMAP client" is Google's designated use for
  `mail.google.com` — and an English **demo video** of the consent flow with the
  client ID visible and each scope's feature in use), **and**
- a **CASA Tier 2** annual security assessment. This got dramatically cheaper:
  since Google moved CASA to a self-serve model with approved labs (TAC
  Security, DEKRA, …) running an automated DAST scan + questionnaire, it's
  typically **$540–$1,800/year**, reverified annually (12 months from the
  Letter of Validation date, full re-assessment at roughly year-one cost) —
  viable for an indie app, no longer a five-figure toll.
  (Checked 2026-07; re-verify pricing at release time.)
- **A local-only architecture does NOT exempt an app from CASA.** Google
  extended the requirement to desktop clients in 2024: Mimestream (fully
  local, Gmail API) completed CASA Tier 2 via TAC Security in June 2024, and
  K-9 Mail / Thunderbird for Android did likewise. No servers likely
  *simplifies* the assessment; do not plan on skipping it unless Google says
  so in writing.
- **First-time timeline is 4–12 weeks end to end.** Start verification before
  any public beta: the unverified-production **100-user cap is a lifetime cap
  that never resets**, so a public link posted before verification can burn
  the project's cap permanently.

Open-source-friendly alternatives that skip the toll:

- **Bring-your-own credentials** — each user creates their own Google client and
  pastes it into `Settings → Servers → Gmail` (or bundles their own
  `oauth-client.json`). **This is what Vireo does.**
- **App passwords** — no OAuth at all; works today with 2FA enabled.
