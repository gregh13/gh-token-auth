#!/usr/bin/env bash
# ~/.claude/hooks/pre-tool-use.sh
#
# Fires before every Bash tool call. Has two responsibilities:
#
# BLOCK A — Credential side-channel deny rules
#   Blocks Bash commands that could expose credentials via side channels:
#   - git credential fill / git-credential-osxkeychain
#   - security find-internet-password (for github.com)
#   - security find-generic-password (for github-related entries)
#   - Direct reads of token files in /tmp/gh-*
#   Denied commands return a clear reason telling Claude to ask the user
#   to mint a token rather than searching for credentials.
#
# BLOCK B — gh command token injection
#   When a gh command is detected and a valid session token exists,
#   injects additionalContext telling Claude to prepend the source command.
#   If the token is expired, tells Claude to ask the user for a new token.
#   If no token exists, passes through silently — Claude may get a 401
#   which is the expected behavior when no token has been minted.
#
# Fast path: non-gh, non-credential commands exit 0 immediately.
# Matcher in settings.json is "Bash" so this only fires on Bash tool calls.

set -euo pipefail

# ── Read input ───────────────────────────────────────────────────────────────
INPUT=$(cat)
COMMAND=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""')

# Nothing to inspect
[ -z "$COMMAND" ] && exit 0

# ── Resolve session ID ───────────────────────────────────────────────────────
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // ""')
[ -z "$SESSION_ID" ] && SESSION_ID="${CLAUDE_SESSION_ID:-}"

# ── BLOCK A: Credential side-channel deny rules ──────────────────────────────

DENY_REASON=""

# git credential helpers. Match the leak path regardless of git flags:
#   - `credential fill` catches `git credential fill`, `git -C <dir> credential fill`,
#     `git -c credential.helper=... credential fill`, etc. (`fill` is the read op;
#     approve/reject don't leak, so targeting `fill` avoids false positives on
#     legitimate commands that merely contain the word "credential")
#   - `git-credential-<helper>` catches direct helper calls (osxkeychain, libsecret, …)
if printf '%s' "$COMMAND" | grep -qE '(credential[[:space:]]+fill|git-credential-)'; then
  DENY_REASON="Direct access to the git credential store is not permitted. Ask the user to mint a GitHub token for this session."
fi

# security find-internet-password for github.com
if [ -z "$DENY_REASON" ] && printf '%s' "$COMMAND" | grep -qE 'find-internet-password' \
   && printf '%s' "$COMMAND" | grep -qi 'github'; then
  DENY_REASON="Direct Keychain access for GitHub credentials is not permitted. Ask the user to mint a GitHub token for this session."
fi

# security find-generic-password for github-related entries
if [ -z "$DENY_REASON" ] && printf '%s' "$COMMAND" | grep -qE 'find-generic-password' \
   && printf '%s' "$COMMAND" | grep -qi 'github'; then
  DENY_REASON="Direct Keychain access for GitHub credentials is not permitted. Ask the user to mint a GitHub token for this session."
fi

# security dump-keychain dumps every entry at once, sidestepping the find-* matchers
if [ -z "$DENY_REASON" ] && printf '%s' "$COMMAND" | grep -qE 'dump-keychain'; then
  DENY_REASON="Dumping the Keychain is not permitted. Ask the user to mint a GitHub token for this session."
fi

# Direct reads of our token files in /tmp/gh-*
# Allow only if it's the session's own authorized token file being sourced
# (the full source command is constructed by Claude based on additionalContext)
if [ -z "$DENY_REASON" ] && printf '%s' "$COMMAND" | grep -qE '(cat|head|tail|less|more|strings|xxd|od|hexdump|nl|sed|awk|cut|grep|rev|base64)[[:space:]]+/tmp/gh-'; then
  DENY_REASON="Direct reading of session token files is not permitted. GitHub tokens are injected automatically before gh commands."
fi

# Session-scoped source guard: a token file may only be sourced if it belongs
# to THIS session. Legitimate injection always sources the current session's
# file; sourcing another session's token file is denied.
# Token files are named /tmp/gh-<app>-<session_id>.tmp — we check that any
# /tmp/gh-*.tmp path being sourced contains the current $SESSION_ID.
if [ -z "$DENY_REASON" ] \
   && printf '%s' "$COMMAND" | grep -qE '(source|\.)[[:space:]]+/tmp/gh-[^[:space:]]*\.tmp'; then
  # Extract every /tmp/gh-*.tmp path referenced in the command
  SOURCED_PATHS=$(printf '%s' "$COMMAND" | grep -oE '/tmp/gh-[^[:space:]]*\.tmp')
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    # Pointer files are never sourced directly; only token files are
    case "$p" in
      /tmp/gh-active-token-*) DENY_REASON="That file is an internal pointer, not a token file." ; break ;;
    esac
    # Deny if the path does not contain the current session ID
    if [ -n "$SESSION_ID" ] && ! printf '%s' "$p" | grep -qF "$SESSION_ID"; then
      DENY_REASON="That token file belongs to a different session. GitHub tokens are scoped to this session only; ask the user to activate an app here."
      break
    fi
    # If we cannot determine the session ID, fail safe and deny
    if [ -z "$SESSION_ID" ]; then
      DENY_REASON="Cannot verify session ownership of that token file. Ask the user to activate an app for this session."
      break
    fi
  done <<SOURCED_EOF
$SOURCED_PATHS
SOURCED_EOF
fi

if [ -n "$DENY_REASON" ]; then
  jq -cn --arg reason "$DENY_REASON" \
    '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":$reason}}'
  exit 0
fi

# ── BLOCK B: gh command token injection ──────────────────────────────────────

HELPERS="$HOME/.claude/helpers"

# Detect gh CLI invocation — match 'gh ' at start, after whitespace/;/|/&, or
# after a path separator so path-qualified calls (/opt/homebrew/bin/gh) are
# caught too. Sourcing the token sets GH_TOKEN in the environment, so injection
# works regardless of how gh is invoked — and the no-token branch below can
# therefore DENY these forms instead of letting them through ungated.
# (Indirect forms like `x=gh; $x ...` remain a documented speed-bump limitation.)
if ! printf '%s' "$COMMAND" | grep -qE '(^|[[:space:];|&/])gh[[:space:]]'; then
  exit 0
fi

# No session ID means we can't look up the pointer — pass through
[ -z "$SESSION_ID" ] && exit 0

POINTER_FILE="/tmp/gh-active-token-${SESSION_ID}.tmp"

# No pointer file means no token is active — deny the gh command.
# We cannot pass through silently: if the user has an ambient gh auth session,
# gh will succeed using it and bypass the session-scoped token requirement.
if [ ! -f "$POINTER_FILE" ]; then
  jq -cn '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"No GitHub token is active for this session. Ask the user to activate an app before running gh commands."}}'
  exit 0
fi

TOKEN_FILE=$(cat "$POINTER_FILE" 2>/dev/null || true)

# Pointer exists but is empty or token file is gone
if [ -z "$TOKEN_FILE" ] || [ ! -f "$TOKEN_FILE" ]; then
  jq -cn '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"A GitHub token was previously active but its session file is missing. Please ask the user to activate an app before retrying this gh command."}}'
  exit 0
fi

# ── Anti-stacking guard ──────────────────────────────────────────────────────
# If Claude already prepended the source for THIS token file, do not inject
# again — otherwise repeated injections stack (source X && source X && ...).
if printf '%s' "$COMMAND" | grep -qF "source $TOKEN_FILE"; then
  exit 0
fi

# ── Check token expiry (shared helper) ───────────────────────────────────────
if "$HELPERS/token-expired.sh" "$TOKEN_FILE"; then
  jq -cn '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"The active GitHub token for this session has expired. Please ask the user to activate the app again to refresh it, then retry this gh command."}}'
  exit 0
fi

# ── Inject token sourcing instruction ────────────────────────────────────────
# Deny the bare gh command and supply the correctly rewritten form in the
# reason. Using deny (not additionalContext) ensures Claude cannot proceed
# with the original command — it must resubmit with the source prefix.
# The token file path is passed but not the token value itself.
# jq builds the JSON safely — the gh command may contain quotes or backslashes.
REWRITTEN="source ${TOKEN_FILE} && ${COMMAND}"
jq -cn --arg reason "gh commands must use the session token. Run exactly: ${REWRITTEN}" \
  '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":$reason}}'

exit 0