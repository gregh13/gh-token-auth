#!/usr/bin/env bash
# ~/.claude/hooks/user-prompt-submit.sh
#
# Reads the app registry at ~/.claude/gh-apps.conf and builds per-app trigger
# phrases dynamically. Recognised phrases:
#
#   use-gh-<alias>     — activate app <alias> for this session:
#                          • no token yet    → mint fresh
#                          • token valid      → reuse (repoint only, no API call)
#                          • token expired    → mint fresh (overwrite; no revoke needed,
#                                               an expired token is already invalid)
#                        Always repoints the session pointer at <alias>'s token.
#   revoke-gh-<alias>  — revoke app <alias>'s live token now and delete its files.
#   revoke-gh-all      — revoke every token minted in this session.
#
# Terminology:
#   APP_ALIAS — short registry key, e.g. "myapp" (the part after use-gh-/revoke-gh-)
#
# File layout (per session, per app):
#   /tmp/gh-<alias>-<session_id>.tmp       — token file (GH_TOKEN export + expiry)
#   /tmp/gh-active-token-<session_id>.tmp  — pointer (path to the active token file)
#
# Switching apps (use-gh-other) only moves the pointer; it does NOT revoke the
# previously-active app's token — that stays valid until session end or 1hr expiry.
#
# The prompt is blocked on any recognised phrase so Claude never sees it as text.
# Exit 0 always.

set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# CONFIG — trigger phrase prefixes
#
# These two prefixes are the ENTIRE trigger-phrase vocabulary. The defaults are
# just what the author settled on — change them to whatever you like and the
# whole system follows. Examples:
#   ACTIVATE_PREFIX="gh-on-"   REVOKE_PREFIX="gh-off-"   → gh-on-myapp / gh-off-myapp
#   ACTIVATE_PREFIX="auth:"    REVOKE_PREFIX="deauth:"   → auth:myapp / deauth:myapp
#
# Rules:
#   • Keep them distinct (one must not be a prefix of the other, or "revoke"
#     phrases could match the "activate" check).
#   • "<REVOKE_PREFIX>all" is the reserved revoke-everything phrase.
#   • Avoid characters with special regex meaning; plain text + hyphens is safest.
#   • These are the only place the phrases live — the printed hints in
#     install.sh / keychain-setup.sh are cosmetic and won't auto-update.
# ─────────────────────────────────────────────────────────────────────────────
ACTIVATE_PREFIX="use-gh-"
REVOKE_PREFIX="revoke-gh-"

CONF="$HOME/.claude/gh-apps.conf"
HELPERS="$HOME/.claude/helpers"

# ── Read and parse hook input ────────────────────────────────────────────────
INPUT=$(cat)
PROMPT=$(printf '%s' "$INPUT" | jq -r '.prompt // ""')

[ ! -f "$CONF" ] && exit 0

# ── Fast path: any recognised phrase? ────────────────────────────────────────
if ! printf '%s' "$PROMPT" | grep -qiE "(${ACTIVATE_PREFIX}[a-zA-Z0-9_-]+|${REVOKE_PREFIX}[a-zA-Z0-9_-]+)"; then
  exit 0
fi

# ── Resolve session ID ───────────────────────────────────────────────────────
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // ""')
[ -z "$SESSION_ID" ] && SESSION_ID="${CLAUDE_SESSION_ID:-}"

if [ -z "$SESSION_ID" ]; then
  jq -cn '{"decision":"block","reason":"Session ID unavailable.","hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"Could not determine session ID. Try restarting Claude Code."}}'
  exit 0
fi

POINTER_FILE="/tmp/gh-active-token-${SESSION_ID}.tmp"

# ── REVOKE ALL (check before per-app, since "all" would match the alias loop) ─
if printf '%s' "$PROMPT" | grep -qi "${REVOKE_PREFIX}all\b"; then
  COUNT=0
  for token_file in /tmp/gh-*-"${SESSION_ID}".tmp; do
    [ -e "$token_file" ] || continue
    case "$token_file" in
      /tmp/gh-active-token-*) continue ;;
    esac
    "$HELPERS/revoke-token.sh" "$token_file" 2>/dev/null || true
    COUNT=$((COUNT + 1))
  done
  rm -f "$POINTER_FILE" 2>/dev/null || true
  jq -cn --arg n "$COUNT" \
    '{"decision":"block","reason":("Revoked all session tokens (" + $n + ")."),"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"All GitHub tokens for this session have been revoked. gh commands will not have GitHub authentication until a new token is minted."}}'
  exit 0
fi

# ── Loop over registered apps ────────────────────────────────────────────────
while IFS=: read -r APP_ALIAS _; do
  case "$APP_ALIAS" in
    ''|\#*) continue ;;
  esac
  APP_ALIAS=$(printf '%s' "$APP_ALIAS" | tr -d '[:space:]')
  [ -z "$APP_ALIAS" ] && continue

  TOKEN_FILE="/tmp/gh-${APP_ALIAS}-${SESSION_ID}.tmp"

  # ── USE (activate) ─────────────────────────────────────────────────────────
  if printf '%s' "$PROMPT" | grep -qi "${ACTIVATE_PREFIX}${APP_ALIAS}\b"; then

    # Decide whether we can reuse the existing token or must mint a fresh one
    NEED_MINT=1
    if [ -f "$TOKEN_FILE" ]; then
      if "$HELPERS/token-expired.sh" "$TOKEN_FILE"; then
        NEED_MINT=1   # expired → mint fresh (overwrite; no revoke needed)
      else
        NEED_MINT=0   # valid → reuse
      fi
    fi

    if [ "$NEED_MINT" -eq 1 ]; then
      # Capture stderr in a private, auto-named temp file (mode 600, unpredictable
      # name in $TMPDIR) rather than a fixed predictable /tmp path. Cleaned up on
      # both paths so nothing is left behind to leak or collide across sessions.
      MINT_ERR=$(mktemp "${TMPDIR:-/tmp}/gh-mint-err.XXXXXX")
      MINT_OUTPUT=$("$HELPERS/mint-token.sh" "$APP_ALIAS" 2>"$MINT_ERR") || {
        ERROR=$(head -1 "$MINT_ERR" 2>/dev/null || echo "unknown error")
        rm -f "$MINT_ERR"
        jq -cn --arg err "$ERROR" \
          '{"decision":"block","reason":"Token minting failed.","hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":("GitHub token minting failed: " + $err + ". Check keychain entries (run keychain-setup.sh).")}}'
        exit 0
      }
      rm -f "$MINT_ERR"
      TOKEN=$(printf '%s' "$MINT_OUTPUT" | head -1)
      EXPIRES_AT=$(printf '%s' "$MINT_OUTPUT" | tail -1)
      printf '# EXPIRES: %s\nexport GH_TOKEN=%s\n' "$EXPIRES_AT" "$TOKEN" > "$TOKEN_FILE"
      chmod 600 "$TOKEN_FILE"
      ACTION="minted a new"
    else
      EXPIRES_AT=$(grep "^# EXPIRES:" "$TOKEN_FILE" | sed 's/# EXPIRES: //')
      ACTION="reused the existing"
    fi

    # Repoint the session pointer at this app's token
    printf '%s\n' "$TOKEN_FILE" > "$POINTER_FILE"
    chmod 600 "$POINTER_FILE"

    jq -cn --arg exp "$EXPIRES_AT" --arg app "$APP_ALIAS" --arg act "$ACTION" \
      '{"decision":"block","reason":("Active app set to " + $app + " (" + $act + " token, expires " + $exp + ")."),"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":("The active GitHub app for this session is now \"" + $app + "\". Its token expires at " + $exp + ".")}}'
    exit 0
  fi

  # ── REVOKE one app ─────────────────────────────────────────────────────────
  if printf '%s' "$PROMPT" | grep -qi "${REVOKE_PREFIX}${APP_ALIAS}\b"; then

    # If this app is the currently-pointed one, clear the pointer too
    CLEAR_POINTER=""
    if [ -f "$POINTER_FILE" ] && [ "$(cat "$POINTER_FILE" 2>/dev/null)" = "$TOKEN_FILE" ]; then
      CLEAR_POINTER="$POINTER_FILE"
    fi

    REVOKE_ERR=$(mktemp "${TMPDIR:-/tmp}/gh-revoke-err.XXXXXX")
    "$HELPERS/revoke-token.sh" "$TOKEN_FILE" "$CLEAR_POINTER" 2>"$REVOKE_ERR" || {
      ERROR=$(head -1 "$REVOKE_ERR" 2>/dev/null || echo "unknown error")
      rm -f "$REVOKE_ERR"
      jq -cn --arg err "$ERROR" \
        '{"decision":"block","reason":"Revocation issue.","hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":("GitHub token revocation encountered an issue: " + $err)}}'
      exit 0
    }
    rm -f "$REVOKE_ERR"

    jq -cn --arg app "$APP_ALIAS" \
      '{"decision":"block","reason":("Token revoked for " + $app + "."),"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":("The GitHub token for app \"" + $app + "\" has been revoked.")}}'
    exit 0
  fi

done < "$CONF"

exit 0
