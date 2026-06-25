#!/usr/bin/env bash
# ~/.claude/helpers/token-expired.sh <token-file>
#
# Checks whether the token in the given file has expired.
# The token file's first line is expected to be: # EXPIRES: <ISO8601>
#
# Exit codes:
#   0 = expired (or file missing, or no expiry line, or unparseable — treat as expired/unusable)
#   1 = still valid (not expired)
#
# Treating "can't determine" as expired is the safe default: it forces a
# fresh mint rather than trusting a token we can't verify.

set -uo pipefail

TOKEN_FILE="${1:-}"

# Missing file = nothing usable = treat as expired
[ -z "$TOKEN_FILE" ] || [ ! -f "$TOKEN_FILE" ] && exit 0

EXPIRES_LINE=$(grep "^# EXPIRES:" "$TOKEN_FILE" 2>/dev/null || true)
[ -z "$EXPIRES_LINE" ] && exit 0   # no expiry info = treat as expired

EXPIRES_AT=$(printf '%s' "$EXPIRES_LINE" | sed 's/# EXPIRES: //')

# Parse ISO 8601 (e.g. 2026-06-05T22:30:00Z) to epoch — macOS date syntax
EXPIRES_EPOCH=$(date -u -jf "%Y-%m-%dT%H:%M:%SZ" "$EXPIRES_AT" +%s 2>/dev/null || echo "0")
NOW_EPOCH=$(date -u +%s)

# Unparseable expiry (epoch 0) = treat as expired
[ "$EXPIRES_EPOCH" -eq 0 ] && exit 0

if [ "$NOW_EPOCH" -gt "$EXPIRES_EPOCH" ]; then
  exit 0   # expired
else
  exit 1   # still valid
fi
