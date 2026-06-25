#!/usr/bin/env bash
# ~/.claude/helpers/mint-token.sh <app_alias>
#
# Mints a GitHub App installation access token for the named app.
# Looks up the app's keychain prefix from ~/.claude/gh-apps.conf.
# Reads credentials from macOS Keychain, signs the JWT with openssl using
# process substitution — the private key never touches disk.
# Outputs token on line 1, expiry (ISO 8601) on line 2.
#
# Terminology:
#   APP_ALIAS     — short registry key, e.g. "myapp" (used in trigger phrases)
#   GITHUB_APP_ID — the numeric GitHub App ID, e.g. "123456" (a credential)
#   These are different things; keep them distinct.
#
# macOS Keychain note: `security -w` returns multiline values (like PEM keys)
# as a HEX string, not raw text. We detect and decode hex with `xxd -r -p`.
#
# Keychain entries per app (prefix from gh-apps.conf):
#   <prefix>-id            — numeric GitHub App ID
#   <prefix>-private-key   — PEM private key
# Installation entry:
#   github-installation-<app_alias>-id

set -euo pipefail

APP_ALIAS="${1:?Usage: mint-token.sh <app_alias>}"
CONF="$HOME/.claude/gh-apps.conf"

if [ ! -f "$CONF" ]; then
  echo "mint-token: registry not found at $CONF — run keychain-setup.sh" >&2
  exit 1
fi

# ── Resolve keychain prefix for this app from the registry ───────────────────
KEYCHAIN_PREFIX=$(grep -E "^${APP_ALIAS}:" "$CONF" | head -1 | cut -d: -f2)
if [ -z "$KEYCHAIN_PREFIX" ]; then
  echo "mint-token: app '$APP_ALIAS' not found in $CONF" >&2
  exit 1
fi

# ── Decode helper: security -w may return hex for multiline values ───────────
decode_keychain() {
  local raw="$1"
  # Hex if: only hex digits, even length, and reasonably long (PEM is >64 chars)
  if printf '%s' "$raw" | grep -qE '^[0-9a-fA-F]+$' \
     && [ $(( ${#raw} % 2 )) -eq 0 ] \
     && [ "${#raw}" -ge 64 ]; then
    printf '%s' "$raw" | xxd -r -p
  else
    printf '%s' "$raw"
  fi
}

# ── Pull credentials from Keychain ──────────────────────────────────────────
GITHUB_APP_ID=$(security find-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-id" -w 2>/dev/null) || {
  echo "mint-token: keychain entry '${KEYCHAIN_PREFIX}-id' not found" >&2
  exit 1
}
GITHUB_APP_ID=$(decode_keychain "$GITHUB_APP_ID")

PRIVATE_KEY_RAW=$(security find-generic-password -a "$USER" -s "${KEYCHAIN_PREFIX}-private-key" -w 2>/dev/null) || {
  echo "mint-token: keychain entry '${KEYCHAIN_PREFIX}-private-key' not found" >&2
  exit 1
}
PRIVATE_KEY=$(decode_keychain "$PRIVATE_KEY_RAW")

INSTALLATION_ID=$(security find-generic-password -a "$USER" -s "github-installation-${APP_ALIAS}-id" -w 2>/dev/null) || {
  echo "mint-token: keychain entry 'github-installation-${APP_ALIAS}-id' not found" >&2
  exit 1
}
INSTALLATION_ID=$(decode_keychain "$INSTALLATION_ID")

# ── Build JWT ────────────────────────────────────────────────────────────────
NOW=$(date +%s)
IAT=$((NOW - 60))      # 60s in the past to tolerate clock skew (GitHub's recommendation)
EXPIRY=$((NOW + 540))  # ≤10 min after iat (GitHub's max); span here is 600s

HEADER=$(printf '{"alg":"RS256","typ":"JWT"}' | base64 | tr -d '=\n' | tr '+/' '-_')
PAYLOAD=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$IAT" "$EXPIRY" "$GITHUB_APP_ID" \
  | base64 | tr -d '=\n' | tr '+/' '-_')

# Sign with openssl via process substitution — key stays in memory, never on disk
SIGNATURE=$(printf '%s' "$HEADER.$PAYLOAD" \
  | openssl dgst -sha256 -sign <(printf '%s' "$PRIVATE_KEY") 2>/dev/null \
  | base64 | tr -d '=\n' | tr '+/' '-_') || {
  echo "mint-token: JWT signing failed — private key may be malformed" >&2
  exit 1
}

if [ -z "$SIGNATURE" ]; then
  echo "mint-token: JWT signing produced empty signature — check private key" >&2
  exit 1
fi

JWT="$HEADER.$PAYLOAD.$SIGNATURE"

# ── Exchange JWT for installation access token ───────────────────────────────
RESPONSE=$(curl -sf \
  -H "Authorization: Bearer $JWT" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  -X POST \
  "https://api.github.com/app/installations/${INSTALLATION_ID}/access_tokens") || {
  echo "mint-token: GitHub API call failed — check network and installation ID" >&2
  exit 1
}

TOKEN=$(printf '%s' "$RESPONSE" | jq -r '.token // empty')
EXPIRES_AT=$(printf '%s' "$RESPONSE" | jq -r '.expires_at // empty')

if [ -z "$TOKEN" ]; then
  echo "mint-token: GitHub returned no token — check GitHub App ID and private key" >&2
  exit 1
fi

printf '%s\n%s\n' "$TOKEN" "$EXPIRES_AT"
