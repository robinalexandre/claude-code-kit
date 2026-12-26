#!/bin/bash
# Sets up kb: its Python environment, the folder of your notes, the semantic search and the morning
# curation. Run it again any time: bash ~/.claude/skills/kb/setup.sh
#   setup.sh upgrade [VERSION]   installs the package again in the existing environment, no questions
set -eu
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../hooks/lib" && pwd)
. "$LIB/jq.sh"
. "$LIB/ask.sh"
. "$LIB/kit.sh"
SK=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STATE="$HOME/.claude/kb"
VENV="$STATE/venv"
ENVFILE="$STATE/kb.env"

python_bin() {
  local candidate
  for candidate in python3.13 python3.12 python3 python; do
    command -v "$candidate" > /dev/null 2>&1 || continue
    "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 12))' 2> /dev/null && { printf '%s' "$candidate"; return; }
  done
  return 1
}
venv_bin() {
  if [ -x "$VENV/bin/$1" ]; then printf '%s' "$VENV/bin/$1"; else printf '%s' "$VENV/Scripts/$1.exe"; fi
}
setting() { sed -n "s/^$1=//p" "$ENVFILE" 2> /dev/null | head -1 | tr -d '\r'; }
plugin_version() {
  jq -r '.plugins[] | select(.name == "kb") | .version // empty' "$SK/../../.claude-plugin/marketplace.json" 2> /dev/null || true
}

# install EXTRA: the package into the virtualenv, made first when missing.
install() {
  local py
  if [ ! -f "$VENV/pyvenv.cfg" ]; then
    py=$(python_bin) || { echo "  kb needs Python 3.12 or newer: install it, then run this setup again."; return 1; }
    mkdir -p "$STATE"
    "$py" -m venv "$VENV"
  fi
  # python -m pip: on Windows, pip.exe cannot replace itself and refuses to run an upgrade; and
  # a Windows python wants D:/… paths, not Git Bash's /d/… (kit_path).
  "$(venv_bin python)" -m pip install -q --upgrade pip
  "$(venv_bin python)" -m pip install -q "$(kit_path "$SK/package")$1"
  printf '%s\n' "${2:-$(plugin_version)}" > "$STATE/version"
}

if [ "${1:-}" = upgrade ]; then
  extra=""
  [ "$(setting KB_EMBED)" = fastembed ] && extra="[embed]"
  install "$extra" "${2:-}"
  exit 0
fi

echo "kb keeps your knowledge as Markdown notes, indexed for text, semantic and link search, and recalls"
echo "them at session start and on each prompt. With daily-sync, it also curates each day's coding"
echo "sessions (Claude Code, Codex, Cursor, Copilot, Gemini CLI, OpenCode) into notes every morning."
default="$HOME/.claude/knowledge"
[ -d "$HOME/.claude-sync/.git" ] && default="$HOME/.claude-sync/knowledge"
notes=$(reply kb.notes "Folder of your notes (in your config sync, every computer gets them):" "$(setting KB_NOTES)")
notes=${notes:-$default}
embed=none
extra=""
if ask kb.embed "Semantic search in any language (downloads a 500 MB model once, local only)?" y; then
  embed=fastembed
  extra="[embed]"
fi
curate=off
model=$(setting KB_CURATE_MODEL)
engine=$(setting KB_CURATE_ENGINE)
key=$(setting KB_ANTHROPIC_API_KEY)
media=$(setting KB_CURATE_MEDIA)
if ask kb.curate "Curate your coding sessions, whichever agent they are with, into notes every morning (daily-sync)?" y; then
  curate=on
  # The subscription when Claude Code is signed in here; the API for a computer without it.
  if [ -z "$engine" ]; then
    engine=subscription
    command -v claude > /dev/null 2>&1 || engine=api
  fi
  default_answer=y
  [ "$engine" = api ] && default_answer=n
  if ask kb.curateSubscription "Run it on your Claude subscription (claude -p, your login)? No: the API, billed per call" "$default_answer"; then
    engine=subscription
    key=""
  else
    engine=api
    # Read here, hidden and never recorded with the other answers.
    if kit_tty && [ -z "${KIT_INSTALL_ANSWERS:-}" ]; then
      read -rs -p "Anthropic API key (kept in $ENVFILE, this computer only; empty: keep it, or \$ANTHROPIC_API_KEY): " key < /dev/tty || key=""
      echo >&2
    fi
    key=${key:-$(setting KB_ANTHROPIC_API_KEY)}
  fi
  model=$(reply kb.curateModel "Claude model for the curation (sonnet, haiku, opus):" "${model:-sonnet}")
  media_default=y
  [ "$media" = off ] && media_default=n
  media=on
  ask kb.curateMedia "Keep the useful pictures you paste in your sessions too, described by Claude?" "$media_default" || media=off
fi
# A setting with no question, written in kb.env by hand: kept as it was.
media_kept=""
for kept in KB_MEDIA_MAX_MB; do
  value=$(setting "$kept")
  if [ -n "$value" ]; then media_kept="$media_kept$kept=$value"$'\n'; fi
done

# A server with the whole index (a hub in front of kb serve) for a computer that cannot run the
# semantic model; the token is read hidden and kept in its own file, never with the answers.
remote_url=$(reply kb.remote "A server to search when this computer cannot (your hub's base URL, https://…/hub/v1; empty: none):" "$(setting KB_REMOTE_URL)")
remote_space=$(setting KB_REMOTE_SPACE)
remote_mode=$(setting KB_REMOTE_MODE)
remote_token_file=$(setting KB_REMOTE_TOKEN_FILE)
remote_token=""
# Settings with no question, kept as they were: a token written in kb.env by hand, a timeout.
remote_kept=""
for kept in KB_REMOTE_TOKEN KB_REMOTE_TIMEOUT; do
  value=$(setting "$kept")
  if [ -n "$value" ]; then remote_kept="$remote_kept$kept=$value"$'\n'; fi
done
if [ -n "$remote_url" ]; then
  remote_space=$(reply kb.remoteSpace "Notes it may send here: all, pro or perso (pro keeps personal notes off a work computer):" "${remote_space:-all}")
  remote_mode=$(reply kb.remoteMode "When to ask it: fallback (only when the model or the index is missing here), always or off:" "${remote_mode:-fallback}")
  remote_token_file=${remote_token_file:-$STATE/remote-token}
  if kit_tty && [ -z "${KIT_INSTALL_ANSWERS:-}" ]; then
    read -rs -p "App token from your hub (kept in $remote_token_file, this computer only; empty: keep the one there): " remote_token < /dev/tty || remote_token=""
    echo >&2
  fi
fi

echo "  Installing kb in ${VENV}…"
install "$extra"
mkdir -p "$notes"
umask 077
if [ -n "$remote_token" ]; then
  mkdir -p "$(dirname "$remote_token_file")"
  printf '%s\n' "$remote_token" > "$remote_token_file"
  chmod 600 "$remote_token_file" 2> /dev/null || true
fi
{
  printf 'KB_NOTES=%s\n' "$notes"
  printf 'KB_EMBED=%s\n' "$embed"
  printf 'KB_CURATE=%s\n' "$curate"
  [ -n "$model" ] && printf 'KB_CURATE_MODEL=%s\n' "$model"
  [ -n "$engine" ] && printf 'KB_CURATE_ENGINE=%s\n' "$engine"
  [ -n "$key" ] && printf 'KB_ANTHROPIC_API_KEY=%s\n' "$key"
  [ -n "$media" ] && printf 'KB_CURATE_MEDIA=%s\n' "$media"
  printf '%s' "$media_kept"
  if [ -n "$remote_url" ]; then
    printf 'KB_REMOTE_URL=%s\n' "$remote_url"
    printf 'KB_REMOTE_SPACE=%s\n' "${remote_space:-all}"
    printf 'KB_REMOTE_MODE=%s\n' "${remote_mode:-fallback}"
    printf 'KB_REMOTE_TOKEN_FILE=%s\n' "$remote_token_file"
    printf '%s' "$remote_kept"
  fi
} > "$ENVFILE"
chmod 600 "$ENVFILE" 2> /dev/null || true
echo "  Indexing ${notes}…"
KB_NOTES=$notes KB_EMBED=$embed "$(venv_bin kb)" index || echo "  The first index failed; the next session start tries again."
echo "  Saved in $ENVFILE. Ask Claude \"what do you know about…\" or \"note this for good\"."
kit_setup_mark kb done
