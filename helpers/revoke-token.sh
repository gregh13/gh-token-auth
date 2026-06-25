#!/usr/bin/env bash
# ~/.claude/helpers/revoke-token.sh
#
# Revokes a GitHub App installation token via DELETE /installation/token.
# Once revoked the token is immediately invalid.
#
# Usage: revoke-token.sh <token-file-path> [pointer-file-path]
#   token-file-path   — session-scoped token file e.g. /tmp/gh-<app>-<session_id>.tmp
#   pointer-file-path — session pointer file e.g. /tmp/gh-active-token-<session_id>.tmp
#                       (optional; deleted alongside token file if provided)
#
# Both files are deleted after revocation regardless of API outcome.
# Exit codes: 0 = revoked, already expired, or nothing to revoke
#             1 = unexpected API response (files still deleted)

set -euo pipefail

TOKEN_FILE="${1:-}"
POINTER_FILE="${2:-}"

# No file path provided or file doesn't exist — nothing to revoke
if [ -z "$TOKEN_FILE" ] || [ ! -f "$TOKEN_FILE" ]; then
  echo "revoke-token: no token file found — nothing to revoke" >&2
  rm -f "$POINTER_FILE" 2>/dev/null || true
  exit 0
fi

# Read the token from the file
TOKEN=$(grep -oE 'ghs_[A-Za-z0-9]+' "$TOKEN_FILE" 2>/dev/null || true)

if [ -z "$TOKEN" ]; then
  echo "revoke-token: token file exists but contains no valid token" >&2
  rm -f "$TOKEN_FILE" "$POINTER_FILE"
  exit 0
fi

# Call GitHub revocation endpoint
HTTP_STATUS=$(curl -sf -o /dev/null -w "%{http_code}" \
  -X DELETE \
  -H "Authorization: Bearer $TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/installation/token") || true

# Always delete both files regardless of API outcome
rm -f "$TOKEN_FILE" "$POINTER_FILE"

# 204 = revoked, 401 = already expired/invalid — both are acceptable
if [ "$HTTP_STATUS" = "204" ] || [ "$HTTP_STATUS" = "401" ]; then
  exit 0
else
  echo "revoke-token: unexpected HTTP $HTTP_STATUS from GitHub revocation endpoint" >&2
  exit 1
fi
