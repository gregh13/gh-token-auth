#!/usr/bin/env bash
# ~/.claude/hooks/session-end.sh
#
# Safety net: revokes all GitHub App tokens minted in this session and cleans
# up session-scoped files. Fires on /exit, Ctrl+D, terminal close, /clear.
#
# Tokens are stored per-app as /tmp/gh-<app>-<session_id>.tmp with a single
# pointer at /tmp/gh-active-token-<session_id>.tmp. We revoke every app token
# file matching this session, then remove the pointer.
#
# Failures are intentionally silent — cleanup should not error at session end.

set -uo pipefail

INPUT=$(cat 2>/dev/null || true)

SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // ""' 2>/dev/null || true)
[ -z "$SESSION_ID" ] && SESSION_ID="${CLAUDE_SESSION_ID:-}"

POINTER_FILE=""
[ -n "$SESSION_ID" ] && POINTER_FILE="/tmp/gh-active-token-${SESSION_ID}.tmp"

if [ -n "$SESSION_ID" ]; then
  # Revoke every per-app token file for this session
  # Pattern: /tmp/gh-<app>-<session_id>.tmp  (excludes the gh-active-token-* pointer)
  for token_file in /tmp/gh-*-"${SESSION_ID}".tmp; do
    # Guard against no-match (glob stays literal) and against matching the pointer
    [ -e "$token_file" ] || continue
    case "$token_file" in
      /tmp/gh-active-token-*) continue ;;
    esac
    ~/.claude/helpers/revoke-token.sh "$token_file" 2>/dev/null || true
  done
  # Remove the pointer last
  rm -f "$POINTER_FILE" 2>/dev/null || true
else
  # No session id — best-effort cleanup of all gh token + pointer files
  rm -f /tmp/gh-*.tmp 2>/dev/null || true
fi

exit 0
