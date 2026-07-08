#!/usr/bin/env bash
# Vireo spike: prove sync + search work before writing any Swift.
set -euo pipefail

EMAIL="${1:-}"
if [[ -z "$EMAIL" ]]; then
  echo "usage: $0 you@gmail.com" >&2
  exit 1
fi

echo "==> Installing isync + notmuch (if missing)"
command -v mbsync  >/dev/null || brew install isync
command -v notmuch >/dev/null || brew install notmuch

echo "==> Storing app password in Keychain for $EMAIL"
echo "    (create one at https://myaccount.google.com/apppasswords)"
security add-generic-password -a "$EMAIL" -s 'mbsync-gmail' -w || true

echo "==> Writing ~/.mbsyncrc (from template, with your address)"
sed "s/you@gmail.com/$EMAIL/g" "$(dirname "$0")/mbsyncrc.template" > "$HOME/.mbsyncrc"
mkdir -p "$HOME/Mail/gmail"

echo "==> First pull (this can take minutes for a large mailbox)"
mbsync gmail

echo "==> notmuch index"
if [[ ! -f "$HOME/.notmuch-config" ]]; then
  echo "    Run 'notmuch setup' once and point database.path at $HOME/Mail"
  notmuch setup
fi
notmuch new

echo
echo "==> Done. Try the search that 'truly works':"
echo "    notmuch search from:someone subject:invoice"
echo "    notmuch address --output=sender '*'   # your contacts feed"
