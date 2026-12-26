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
  # This copy may be older than what update.sh installed: it looks again next time.
  rm -f "$STATE/package-tree"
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
openai_key=$(setting KB_OPENAI_API_KEY)
openai_url=$(setting KB_OPENAI_URL)
media=$(setting KB_CURATE_MEDIA)
if ask kb.curate "Curate your coding sessions, whichever agent they are with, into notes every morning (daily-sync)?" y; then
  curate=on
  # The first agent signed in here, on its own plan; an API for a computer without one.
  before=$engine
  if [ -z "$engine" ]; then
    engine=openai
    for found in claude codex gemini copilot; do
      command -v "$found" > /dev/null 2>&1 && { engine=$found; break; }
    done
    [ "$engine" = claude ] && engine=subscription
  fi
  engine=$(reply kb.curateEngine "Who writes the notes: subscription (Claude Code), codex, gemini, copilot, opencode (each on your own login), api (Anthropic's), or openai (any service with OpenAI's API, Ollama included):" "$engine")
  case "$engine" in
    claude) engine=subscription ;;
    subscription | codex | gemini | copilot | opencode | api | openai) ;;
    *) echo "  \"$engine\" is not one of them: the first agent found here will do it."; engine="" ;;
  esac
  [ -n "$before" ] && [ "$engine" != "$before" ] && model=""
  hidden=""
  case "$engine" in
    api) hidden="Anthropic API key" ;;
    openai) hidden="API key of that service (none for a local one)" ;;
  esac
  if [ "$engine" = openai ]; then
    url_before=$openai_url
    openai_url=$(reply kb.openaiUrl "Its address:" "${openai_url:-https://api.openai.com/v1}")
    # A key belongs to one service: a new address starts without one.
    [ -n "$url_before" ] && [ "$openai_url" != "$url_before" ] && openai_key=""
  fi
  # Read here, hidden and never recorded with the other answers.
  if [ -n "$hidden" ] && kit_tty && [ -z "${KIT_INSTALL_ANSWERS:-}" ]; then
    read -rs -p "$hidden (kept in $ENVFILE, this computer only; empty: keep the one there): " typed < /dev/tty || typed=""
    echo >&2
    if [ "$engine" = api ]; then key=${typed:-$key}; else openai_key=${typed:-$openai_key}; fi
  fi
  case "$engine" in
    subscription | api) model=$(reply kb.curateModel "Claude model for the curation (sonnet, haiku, opus):" "${model:-sonnet}") ;;
    *) model=$(reply kb.curateModel "Model for the curation (empty: the agent's own; openai needs one):" "$model") ;;
  esac
  if [ "$engine" = openai ] && [ -z "$model" ]; then
    echo "  No model named: the curation stays off. Run this setup again once you have one."
    curate=off
  fi
  media_default=y
  [ "$media" = off ] && media_default=n
  media=on
  ask kb.curateMedia "Keep the useful pictures you paste in your sessions too, described by that model?" "$media_default" || media=off
fi
# Settings with no question, written in kb.env by hand: kept as they were.
media_kept=""
for kept in KB_MEDIA_MAX_MB KB_CURATE_AGENTS KB_CURATE_MAX KB_LINK KB_LINK_MIN KB_BIN KB_UPDATE KB_KIT; do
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
  [ -n "$openai_url" ] && printf 'KB_OPENAI_URL=%s\n' "$openai_url"
  [ -n "$openai_key" ] && printf 'KB_OPENAI_API_KEY=%s\n' "$openai_key"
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
echo "  Saved in $ENVFILE. Ask your agent \"what do you know about…\" or \"note this for good\"."
kit_setup_mark kb done
