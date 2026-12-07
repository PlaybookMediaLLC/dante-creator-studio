#!/bin/bash
set -euo pipefail

# One-time maintainer helper to provision Sparkle 2 Ed25519 signing keys
# for Dante for Creators (PlaybookMediaLLC/dante-creator-studio).
#
# Run this on a trusted macOS workstation with `gh` authenticated and Sparkle's
# `generate_keys` binary available (either via PATH or SPM artifacts).

REPO="${GITHUB_REPOSITORY:-PlaybookMediaLLC/dante-creator-studio}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
INFO_PLIST="$ROOT_DIR/Textream/Info.plist"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "This helper must run on macOS (requires Sparkle generate_keys)." >&2
  exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
  echo "GitHub CLI (gh) is required. Install with: brew install gh" >&2
  exit 1
fi

GENERATE_KEYS="${SPARKLE_GENERATE_KEYS:-$(command -v generate_keys || true)}"
if [ -z "$GENERATE_KEYS" ]; then
  echo "Could not find Sparkle's generate_keys tool." >&2
  echo "Download Sparkle 2.10.x from https://github.com/sparkle-project/Sparkle/releases or pass SPARKLE_GENERATE_KEYS=/path/to/generate_keys." >&2
  exit 1
fi

umask 077
TMP_DIR="$(mktemp -d)"
KEY_FILE="$TMP_DIR/sparkle-ed25519.key"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM HUP

echo "🔑 Ensuring Sparkle Ed25519 key pair exists in Keychain…"
"$GENERATE_KEYS" >/dev/null
PUB_KEY="$("$GENERATE_KEYS" -p | tr -d '\r\n')"

# Validate the extracted public key BEFORE uploading any secret or mutating Info.plist.
python3 - "$ROOT_DIR/scripts" "$PUB_KEY" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from generate_appcast import is_valid_ed25519_public_key
if not is_valid_ed25519_public_key(sys.argv[2]):
    sys.exit("generate_keys -p did not return a valid non-zero 32-byte Base64 Ed25519 public key.")
PY

"$GENERATE_KEYS" -x "$KEY_FILE"
chmod 600 "$KEY_FILE"

echo "🔐 Uploading SPARKLE_ED_PRIVATE_KEY to GitHub Actions secrets ($REPO)…"
gh secret set SPARKLE_ED_PRIVATE_KEY -R "$REPO" < "$KEY_FILE"

echo "📝 Writing SUPublicEDKey to $INFO_PLIST…"
plutil -replace SUPublicEDKey -string "$PUB_KEY" "$INFO_PLIST"

python3 "$ROOT_DIR/scripts/generate_appcast.py" check-key-config \
  --info-plist "$INFO_PLIST" \
  --private-key-present

echo ""
echo "✅ Sparkle Ed25519 keys provisioned!"
echo "   Public key (SUPublicEDKey): $PUB_KEY"
echo "   Next steps:"
echo "     1. Back up the Sparkle Ed25519 private key from macOS Keychain into 1Password / encrypted vault."
echo "     2. Commit Textream/Info.plist so future releases verify updates with this key."
