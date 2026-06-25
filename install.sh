#!/usr/bin/env bash
# install.sh
#
# Copies hooks and helpers into ~/.claude/ and merges hook configuration
# into ~/.claude/settings.json. No Python venv required — JWT signing uses
# openssl, which ships with macOS.
#
# App credentials are managed separately by keychain-setup.sh, which also
# maintains the app registry at ~/.claude/gh-apps.conf.
#
# Safe to re-run.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo ""
echo "Installing gh-token-auth"
echo "========================"
echo ""

# ── Self-chmod (permissions may not survive tar extraction) ──────────────────
chmod +x \
  "$SCRIPT_DIR/helpers/mint-token.sh" \
  "$SCRIPT_DIR/helpers/revoke-token.sh" \
  "$SCRIPT_DIR/helpers/token-expired.sh" \
  "$SCRIPT_DIR/hooks/user-prompt-submit.sh" \
  "$SCRIPT_DIR/hooks/session-end.sh" \
  "$SCRIPT_DIR/hooks/pre-tool-use.sh" \
  "$SCRIPT_DIR/keychain-setup.sh" \
  "$SCRIPT_DIR/install.sh"

# ── Check dependencies ───────────────────────────────────────────────────────
echo "Checking dependencies..."
MISSING=0
command -v jq       >/dev/null 2>&1 && echo "✓ jq"       || { echo "✗ jq — install: brew install jq"; MISSING=1; }
command -v curl     >/dev/null 2>&1 && echo "✓ curl"     || { echo "✗ curl not found"; MISSING=1; }
command -v openssl  >/dev/null 2>&1 && echo "✓ openssl"  || { echo "✗ openssl not found"; MISSING=1; }
command -v xxd      >/dev/null 2>&1 && echo "✓ xxd"      || { echo "✗ xxd not found"; MISSING=1; }
command -v security >/dev/null 2>&1 && echo "✓ security (macOS Keychain)" || { echo "✗ security — macOS only"; MISSING=1; }

if [ "$MISSING" -eq 1 ]; then
  echo ""
  echo "Missing dependencies — install them and re-run install.sh"
  exit 1
fi

# ── Create directories ───────────────────────────────────────────────────────
echo ""
echo "Installing scripts..."
mkdir -p "$HOME/.claude/hooks" "$HOME/.claude/helpers"

# ── Copy scripts ─────────────────────────────────────────────────────────────
cp "$SCRIPT_DIR/hooks/user-prompt-submit.sh" "$HOME/.claude/hooks/user-prompt-submit.sh"
cp "$SCRIPT_DIR/hooks/session-end.sh"        "$HOME/.claude/hooks/session-end.sh"
cp "$SCRIPT_DIR/hooks/pre-tool-use.sh"       "$HOME/.claude/hooks/pre-tool-use.sh"
cp "$SCRIPT_DIR/helpers/mint-token.sh"       "$HOME/.claude/helpers/mint-token.sh"
cp "$SCRIPT_DIR/helpers/revoke-token.sh"     "$HOME/.claude/helpers/revoke-token.sh"
cp "$SCRIPT_DIR/helpers/token-expired.sh"    "$HOME/.claude/helpers/token-expired.sh"

chmod +x \
  "$HOME/.claude/hooks/user-prompt-submit.sh" \
  "$HOME/.claude/hooks/session-end.sh" \
  "$HOME/.claude/hooks/pre-tool-use.sh" \
  "$HOME/.claude/helpers/mint-token.sh" \
  "$HOME/.claude/helpers/revoke-token.sh" \
  "$HOME/.claude/helpers/token-expired.sh"
echo "✓ Scripts installed"

# ── Ensure registry exists ───────────────────────────────────────────────────
CONF="$HOME/.claude/gh-apps.conf"
if [ ! -f "$CONF" ]; then
  cat > "$CONF" << 'CONFEOF'
# gh-token-auth app registry
# Format: <app_alias>:<keychain_prefix>
# Managed by keychain-setup.sh — one line per GitHub App.
# Trigger phrases for each app: use-gh-<app_alias> / revoke-gh-<app_alias>
CONFEOF
  echo "✓ Created empty registry at $CONF"
else
  echo "✓ Registry already exists at $CONF"
fi

# ── Merge settings.json ──────────────────────────────────────────────────────
SETTINGS_FILE="$HOME/.claude/settings.json"
NEW_HOOKS="$SCRIPT_DIR/.claude/settings.json"

if [ ! -f "$SETTINGS_FILE" ]; then
  cp "$NEW_HOOKS" "$SETTINGS_FILE"
  echo "✓ settings.json created"
else
  # Back up before touching the user's settings — they may already have custom hooks.
  cp "$SETTINGS_FILE" "${SETTINGS_FILE}.bak.$(date +%Y%m%d%H%M%S)"

  # APPEND our hook entries to the existing arrays rather than replacing them.
  # jq's `*` operator replaces arrays wholesale, which would wipe out any
  # hook a user already has on UserPromptSubmit / PreToolUse / SessionEnd.
  # Instead, for each event we use, we strip any prior copy of OUR hooks
  # (so re-running install.sh stays idempotent) and append fresh — leaving
  # every other entry, and every other event type, untouched.
  MERGED=$(jq -s '
    .[0] as $existing | .[1] as $new |
    $existing * {
      "hooks": (
        ($existing.hooks // {}) as $eh |
        reduce ($new.hooks | keys[]) as $event ($eh;
          .[$event] = (
            (($eh[$event] // []) | map(select(
              ((.hooks // []) | any(.command | test("\\.claude/hooks/(user-prompt-submit|session-end|pre-tool-use)\\.sh"))) | not
            )))
            + $new.hooks[$event]
          )
        )
      )
    }
  ' "$SETTINGS_FILE" "$NEW_HOOKS")
  printf '%s\n' "$MERGED" > "$SETTINGS_FILE"
  echo "✓ settings.json merged (existing hooks preserved; backup written alongside)"
fi

# ── Show registered apps ─────────────────────────────────────────────────────
echo ""
APPS=$(grep -vE '^\s*#|^\s*$' "$CONF" | cut -d: -f1 | tr '\n' ' ' || true)
if [ -n "$APPS" ]; then
  echo "Registered apps: $APPS"
  echo "Trigger phrases available: use-gh-<app> / revoke-gh-<app>"
else
  echo "No apps registered yet. Run ./keychain-setup.sh <app_alias> to add one."
fi

echo ""
echo "Installation complete. Start a new Claude Code session to load the hooks."
