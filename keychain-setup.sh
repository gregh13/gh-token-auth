#!/usr/bin/env bash
# keychain-setup.sh <app_alias>
#
# Stores GitHub App credentials in macOS Keychain for the named app and
# registers it in ~/.claude/gh-apps.conf.
#
# Terminology:
#   APP_ALIAS     — short registry key you choose, e.g. "myapp" or "otherapp".
#                   Becomes the trigger phrase suffix: use-gh-<alias> / revoke-gh-<alias>
#   GITHUB_APP_ID — the numeric GitHub App ID from GitHub (a credential, prompted below)
#
# Usage:
#   ./keychain-setup.sh myapp        # set up app with alias "myapp"
#   ./keychain-setup.sh otherapp     # later, add a second app
#
# Keychain entries created:
#   github-app-<alias>-id            (stores the numeric GitHub App ID)
#   github-app-<alias>-private-key   (stores the PEM)
#   github-installation-<alias>-id   (stores the installation ID)
# Registry line added to ~/.claude/gh-apps.conf:
#   <alias>:github-app-<alias>

set -euo pipefail

APP_ALIAS="${1:-}"

if [ -z "$APP_ALIAS" ]; then
  echo "Usage: ./keychain-setup.sh <app_alias>"
  echo "  e.g. ./keychain-setup.sh myapp"
  exit 1
fi

# Validate alias: lowercase alphanumeric, hyphens, underscores only
if ! printf '%s' "$APP_ALIAS" | grep -qE '^[a-z0-9_-]+$'; then
  echo "Error: app_alias must be lowercase alphanumeric, hyphens, or underscores only"
  exit 1
fi

# "all" is reserved for the revoke-gh-all phrase
if [ "$APP_ALIAS" = "all" ]; then
  echo "Error: 'all' is reserved (used by revoke-gh-all). Choose a different alias."
  exit 1
fi

KEYCHAIN_PREFIX="github-app-${APP_ALIAS}"

echo ""
echo "GitHub App Keychain Setup — alias: $APP_ALIAS"
echo "=============================================="
echo ""

# ── GitHub App ID (the numeric credential) ───────────────────────────────────
read -rp "GitHub App ID (numeric, e.g. 123456): " GITHUB_APP_ID
if ! printf '%s' "$GITHUB_APP_ID" | grep -qE '^[0-9]+$'; then
  echo "Error: GitHub App ID must be numeric" >&2
  exit 1
fi
security add-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-id" -w "$GITHUB_APP_ID" -U 2>/dev/null \
  || security add-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-id" -w "$GITHUB_APP_ID"
echo "✓ GitHub App ID stored"

# ── Installation ID ───────────────────────────────────────────────────────────
read -rp "Installation ID (numeric, e.g. 78901234): " INSTALL_ID
if ! printf '%s' "$INSTALL_ID" | grep -qE '^[0-9]+$'; then
  echo "Error: Installation ID must be numeric" >&2
  exit 1
fi
security add-generic-password -a "$USER" -s "github-installation-${APP_ALIAS}-id" -w "$INSTALL_ID" -U 2>/dev/null \
  || security add-generic-password -a "$USER" -s "github-installation-${APP_ALIAS}-id" -w "$INSTALL_ID"
echo "✓ Installation ID stored"

# ── Private key PEM ───────────────────────────────────────────────────────────
read -rp "Path to PEM file (e.g. ~/Downloads/app.private-key.pem): " PEM_PATH
PEM_PATH="${PEM_PATH/#\~/$HOME}"
if [ ! -f "$PEM_PATH" ]; then
  echo "Error: PEM file not found at $PEM_PATH" >&2
  exit 1
fi
PEM_CONTENTS=$(cat "$PEM_PATH")
security add-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-private-key" -w "$PEM_CONTENTS" -U 2>/dev/null \
  || security add-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-private-key" -w "$PEM_CONTENTS"
echo "✓ Private key stored"

# ── Verify round-trip (decode hex if needed, then validate with openssl) ─────
echo ""
echo "Verifying keychain entries..."

decode_keychain() {
  local raw="$1"
  if printf '%s' "$raw" | grep -qE '^[0-9a-fA-F]+$' \
     && [ $(( ${#raw} % 2 )) -eq 0 ] && [ "${#raw}" -ge 64 ]; then
    printf '%s' "$raw" | xxd -r -p
  else
    printf '%s' "$raw"
  fi
}

STORED_APP_ID=$(decode_keychain "$(security find-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-id" -w)")
STORED_INST=$(decode_keychain "$(security find-generic-password -a "$USER" -s "github-installation-${APP_ALIAS}-id" -w)")
STORED_KEY=$(decode_keychain "$(security find-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-private-key" -w)")

[ "$STORED_APP_ID" = "$GITHUB_APP_ID" ] && echo "✓ GitHub App ID verified"
[ "$STORED_INST" = "$INSTALL_ID" ] && echo "✓ Installation ID verified"

# Validate the private key actually parses as a real key
if printf '%s' "$STORED_KEY" | openssl pkey -check -noout >/dev/null 2>&1 \
   || printf '%s' "$STORED_KEY" | openssl rsa -check -noout >/dev/null 2>&1; then
  echo "✓ Private key verified (valid PEM)"
else
  echo "✗ Private key did NOT validate — minting will fail. Check the PEM file."
fi

# ── Register the app in gh-apps.conf ─────────────────────────────────────────
mkdir -p "$HOME/.claude"
CONF="$HOME/.claude/gh-apps.conf"
touch "$CONF"

if grep -qE "^${APP_ALIAS}:" "$CONF"; then
  TMP=$(mktemp)
  grep -vE "^${APP_ALIAS}:" "$CONF" > "$TMP" || true
  printf '%s:%s\n' "$APP_ALIAS" "$KEYCHAIN_PREFIX" >> "$TMP"
  mv "$TMP" "$CONF"
  echo "✓ Registry entry updated in $CONF"
else
  printf '%s:%s\n' "$APP_ALIAS" "$KEYCHAIN_PREFIX" >> "$CONF"
  echo "✓ Registry entry added to $CONF"
fi

# ── Offer to delete PEM ───────────────────────────────────────────────────────
echo ""
read -rp "Delete the PEM file from disk now? (y/N): " DELETE_PEM
if [ "$(printf '%s' "$DELETE_PEM" | tr '[:upper:]' '[:lower:]')" = "y" ]; then
  rm -f "$PEM_PATH"
  echo "✓ PEM file deleted — credentials are now keychain-only"
else
  echo "⚠  Remember to delete the PEM file manually: $PEM_PATH"
fi

echo ""
echo "Setup complete for app alias '$APP_ALIAS'."
echo "Trigger phrases: use-gh-${APP_ALIAS} / revoke-gh-${APP_ALIAS}"
echo "Run ./install.sh to install hooks (if not already done)."
