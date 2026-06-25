# gh-token-auth

On-demand, multi-app GitHub App token minting for Claude Code sessions.

Type a per-app trigger phrase in any prompt to activate GitHub authentication for that app. Works in both the Claude Code CLI and the desktop GUI. Supports multiple GitHub Apps through a simple registry.

---

## ⚠️ Before you install — read this

This system installs **global** hooks into `~/.claude/settings.json`. They affect **every Claude Code session on your machine**, not just one project — but they only ever gate what **Claude** does. Nothing you run yourself is touched. Understand these consequences first:

- **It gates Claude's own `gh` commands — not yours.** The `PreToolUse` hook fires only on Claude Code's tool calls, and denies every `gh` invocation **Claude** makes (in any project) unless a token has been minted for that session. This is deliberate — it stops Claude from silently falling back on an ambient `gh auth login`. Two things follow: (1) if you rely on `gh auth login` for Claude's GitHub work today, Claude's `gh` commands will stop working until you type a `use-gh-<app>` phrase (or remove these hooks); (2) **`gh` you run yourself in a terminal is never affected** — even a terminal open during a Claude session, and even your normal `gh auth login`. The gate applies to Claude, not to you.
- **It blocks GitHub credential side-channels — for Claude.** When **Claude** tries to run `git credential fill`, `git-credential-osxkeychain`, or `security find-*-password` lookups for GitHub entries, those are denied in all sessions. Again, this constrains Claude's tool calls only; your own shell is untouched.
- **macOS only.** It depends on the `security` Keychain CLI and macOS `date`/`xxd` syntax.
- **It modifies `~/.claude/settings.json`.** The installer appends to your existing hook config and writes a timestamped `.bak` backup alongside it before making changes (see [Setup](#setup)). It will not clobber hooks you already have.
- **Requires Claude Code ≥ v2.1.9** (when `additionalContext` was added to `PreToolUse`).

If any of that isn't what you want, read the scripts before running `install.sh` — they're short and commented.

---

## How it works

Each registered app gets its own trigger phrases derived from its app id:

| Trigger phrase | What happens |
|---|---|
| `use-gh-<app>` | Activates `<app>` for the session: mints a token if none exists, reuses the existing one if still valid, or refreshes it if expired. Sets `<app>` as the active app for `gh` commands. |
| `revoke-gh-<app>` | Immediately revokes that app's active token |
| `revoke-gh-all` | Revokes every token minted in this session |
| Session end | All session tokens auto-revoked on exit, terminal close, or `/clear` |

For example, an app registered with alias `myapp` responds to `use-gh-myapp` and `revoke-gh-myapp`.

### Switching between apps

`use-gh-<app>` is the single verb for activating any app. If you have multiple apps:

```
use-gh-myapp      # myapp is now the active app
use-gh-otherapp   # otherapp is now active; myapp's token stays valid (not revoked)
use-gh-myapp      # back to myapp — reuses its existing token, no new mint
```

Switching apps only moves the pointer — it never revokes the app you switched away from. That token stays valid until session end or its 1-hour expiry. Re-activating an app reuses its token if still valid, so no wasteful re-minting.

### Token injection

After minting, `gh` commands automatically receive the token via a `PreToolUse` hook that tells Claude to prepend `source <token-file> &&`. You never source anything manually.

### Multi-app support

Apps are listed in `~/.claude/gh-apps.conf`:
```
# app_id : keychain_prefix
myapp:github-app-myapp
otherapp:github-app-otherapp
```

Within a session you can mint tokens for different apps. The most recently minted app's token is the one injected into `gh` commands (tracked via a session pointer file).

### Session files

| File | Purpose |
|---|---|
| `/tmp/gh-<app>-<session_id>.tmp` | Per-app token file (GH_TOKEN export + expiry) |
| `/tmp/gh-active-token-<session_id>.tmp` | Pointer to the currently active token file |

All deleted on revoke and session end.

### Credential protection

A `PreToolUse` hook denies common side-channel routes to credentials:
- `git credential fill` (in any flag form, e.g. `git -C <dir> credential fill`) and `git-credential-*` helpers — blocked
- `security find-internet-password` / `find-generic-password` for GitHub, and `security dump-keychain` — blocked
- `gh` commands when no session token is active — denied, including path-qualified forms like `/opt/homebrew/bin/gh`, so Claude can't fall back on ambient `gh auth login`
- Direct reads of `/tmp/gh-*` token files via common tools (`cat`, `head`, `xxd`, `sed`, …) — blocked

Blocked commands tell Claude to ask you to mint a token instead. These are **speed bumps against an eager Claude, not hard walls** — see [Threat model & limitations](#threat-model--limitations).

---

## Architecture

```
~/.claude/gh-apps.conf              ← app registry (one line per GitHub App)

Keychain (per app, long-lived, never leaves Keychain)
  github-app-<app>-id
  github-app-<app>-private-key      ← PEM, signed in-memory via openssl
  github-installation-<app>-id

~/.claude/helpers/
  mint-token.sh <app>               ← reads registry, decodes hex, signs JWT (openssl), calls GitHub
  revoke-token.sh <file> [pointer]  ← DELETE /installation/token, deletes session files
  token-expired.sh <file>           ← shared expiry check (used by hook + activate logic)
~/.claude/hooks/
  user-prompt-submit.sh             ← reads registry, dispatches use-gh-<app> / revoke-gh-<app> / revoke-gh-all
  pre-tool-use.sh                   ← injects token before gh commands; blocks credential side-channels
  session-end.sh                    ← revokes all session tokens on exit
~/.claude/settings.json             ← hook configuration
```

No Python venv required — JWT signing uses openssl, which ships with macOS.

### macOS Keychain hex note

`security find-generic-password -w` returns multiline values (like PEM keys) as a **hex string**, not raw text. The scripts detect and decode this with `xxd -r -p`. This was the root cause of earlier signing failures.

---

## Threat model & limitations

This system is designed to keep an **eager, well-meaning Claude** from quietly acquiring standing GitHub access — not to stop a **determined adversary**. Be clear-eyed about what it does and doesn't do:

**What it gives you**
- No ambient standing access: Claude has no GitHub credentials until you activate an app, and tokens are short-lived (1-hour install token, 9-minute signing JWT) and revoked at session end.
- The private key never leaves the Keychain in plaintext on disk — it's signed in-memory via `openssl`.
- The deny rules close the *obvious* side channels an eager agent reaches for first (git credential helpers, Keychain lookups, reading the token file, ambient `gh`).

**What it does not do**
- **The deny rules are speed bumps, not walls.** They are regex matchers over command strings. A determined agent (or a determined human) can evade them — reading the token file with a tool not on the list, assigning `gh` to a shell variable, decoding the key through a language runtime, etc. The agent runs *as you*, so anything you can ultimately read, it can too. The real backstop is **short token lifetime + revocation**, not the regexes.
- **It does not harden against other local users.** Session token files live in `/tmp`. On a shared/multi-user machine, hardening against another local user racing or symlink-baiting those files is explicitly out of scope — this assumes a single-user developer machine.
- **It does not fail closed on hook crashes.** If a hook errors before emitting its decision, Claude Code treats it as non-blocking and the command proceeds. Failing closed globally would risk bricking *all* Bash commands on any hook bug, which is a worse trade for a single-user tool.

If your threat model includes a deliberately adversarial agent or a hostile multi-user host, this is not the right tool on its own.

---

## Prerequisites

- macOS (uses Keychain via `security` CLI)
- `jq`, `curl`, `openssl`, `xxd` — all standard on macOS except `jq` (`brew install jq`)

---

## Setup

### Step 1 — Install hooks (once)

```bash
chmod +x install.sh
./install.sh
```

Copies scripts into `~/.claude/`, appends the hook config to your existing `~/.claude/settings.json` (writing a timestamped `.bak` backup first, and preserving any hooks you already have), and creates an empty registry. Safe to re-run.

### Step 2 — Register an app

```bash
chmod +x keychain-setup.sh
./keychain-setup.sh myapp
```

Prompts for App ID, Installation ID, and PEM path. Stores them in Keychain, validates the key with openssl, and adds the app to `gh-apps.conf`.

> **Don't have a GitHub App yet?** See GitHub's docs:
> [Registering a GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app) ·
> [Installing your own GitHub App](https://docs.github.com/en/apps/using-github-apps/installing-your-own-github-app) ·
> [Generating a private key](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps).
> The App needs whatever repository permissions you want the minted tokens to carry (e.g. Contents, Pull requests), and must be installed on the account or org whose repos you'll access.

**Where to find each value:**
- **App ID** — GitHub → Settings → Developer Settings → GitHub Apps → your app → "App ID"
- **Installation ID** — the number in `github.com/settings/installations/XXXXXXXX`
- **PEM file** — downloaded from the GitHub App settings page (the private key)

### Step 3 — Start a new Claude Code session

Hooks load at session start.

---

## Adding more apps later

```bash
./keychain-setup.sh otherapp
```

That's it — no code changes. The new app immediately responds to `use-gh-otherapp` / `revoke-gh-otherapp` in new sessions.

---

## Usage

**Activate an app:**
```
use-gh-myapp
```
Mints a token if needed, reuses a valid one, or refreshes an expired one. Sets it as the active app.

**Revoke one app's token mid-session:**
```
revoke-gh-myapp
```

**Revoke all session tokens:**
```
revoke-gh-all
```

**Refresh (approaching 1-hour expiry):** `use-gh-<app>` again — if expired, it mints fresh; if still valid, it reuses.

---

## Customizing the trigger phrases

`use-gh-` and `revoke-gh-` are just the defaults the author settled on — they are not special. They live as two variables at the top of `~/.claude/hooks/user-prompt-submit.sh`:

```bash
ACTIVATE_PREFIX="use-gh-"
REVOKE_PREFIX="revoke-gh-"
```

Change them to whatever phrasing you prefer and the whole system follows — for example:

```bash
ACTIVATE_PREFIX="gh-on-"    REVOKE_PREFIX="gh-off-"    # → gh-on-myapp  / gh-off-myapp
ACTIVATE_PREFIX="auth:"     REVOKE_PREFIX="deauth:"    # → auth:myapp   / deauth:myapp
```

A few rules:
- Keep the two distinct — neither should be a prefix of the other.
- `<REVOKE_PREFIX>all` is the reserved "revoke everything" phrase (e.g. `revoke-gh-all`).
- Stick to plain text and hyphens; avoid regex metacharacters.
- These variables are the only place the phrases live. The example phrases printed by `install.sh` and `keychain-setup.sh` are cosmetic and won't update automatically — edit them too if you want the hints to match.

---

## Troubleshooting

**`app '<id>' not found in gh-apps.conf`**
Run `./keychain-setup.sh <id>` to register it.

**`JWT signing failed — private key may be malformed`**
The PEM in Keychain may be corrupt. Re-run `./keychain-setup.sh <id>` — it validates the key with openssl during setup.

**`keychain entry not found`**
Run `./keychain-setup.sh <id>`. Ensure you're the same user that set up the entries.

**`GitHub returned no token`**
App ID or private key mismatch. Verify: `security find-generic-password -a "$USER" -s "github-app-<id>-id" -w`

**Hook not firing after install**
Restart Claude Code — hooks load at session start, not mid-session.

**`gh` commands failing after mint**
Requires Claude Code ≥ v2.1.9 (when `additionalContext` was added to `PreToolUse`).

**Manually inspect what's stored (with hex decode):**
```bash
security find-generic-password -a "$USER" -s "github-app-myapp-private-key" -w | xxd -r -p | openssl pkey -check -noout && echo "valid"
```

---

## License

[MIT](LICENSE) — free to use, modify, and distribute.
