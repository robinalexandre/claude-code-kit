#!/bin/bash
# Brings this computer's kb up to date by itself, from the clone of the kit it was installed
# from: morning.sh runs it. A plugin needs none of this: Claude Code updates it, and the next
# session start installs its package. Quiet, and a failed update leaves the kb there as it is.
# KB_UPDATE=off stops it; KB_KIT names the clone when install.sh did not record it.
set -u
STATE="$HOME/.claude/kb"
VENV="$STATE/venv"
PACKAGE=skills/kb/package
[ "${KB_UPDATE:-on}" = off ] && exit 0
[ -f "$VENV/pyvenv.cfg" ] || exit 0
command -v git > /dev/null 2>&1 || exit 0

kit=${KB_KIT:-}
if [ -z "$kit" ] && [ -f "$HOME/.claude/kit-install.json" ]; then
  kit=$(sed -n 's/^ *"kit": *"\(.*\)",\{0,1\}$/\1/p' "$HOME/.claude/kit-install.json" | head -1 | tr -d '\r')
fi
# kit-update-check.sh off: no more checks on this computer, this one included.
grep -q '^ *"check": *false' "$HOME/.claude/kit-install.json" 2> /dev/null && exit 0
[ -n "$kit" ] || kit="${CLAUDE_DEV_ROOT:-$HOME/dev}/claude-code-kit"
git -C "$kit" rev-parse --git-dir > /dev/null 2>&1 || exit 0

GIT_TERMINAL_PROMPT=0 git -C "$kit" fetch -q origin 2> /dev/null || exit 0
latest=$(git -C "$kit" rev-parse -q --verify 'refs/remotes/origin/HEAD^{commit}' 2> /dev/null ||
  git -C "$kit" rev-parse -q --verify 'refs/remotes/origin/main^{commit}' 2> /dev/null) || exit 0
tree=$(git -C "$kit" ls-tree "$latest" "$PACKAGE" | cut -f1 | cut -d' ' -f3)
[ -n "$tree" ] || exit 0
[ "$(cat "$STATE/package-tree" 2> /dev/null)" = "$tree" ] && exit 0

# The clone's own files are left alone: the package is taken out of the commit.
tmp=$(mktemp -d) || exit 0
trap 'rm -rf "$tmp"' EXIT
git -C "$kit" archive "$latest" "$PACKAGE" | tar -x -C "$tmp" || exit 0
source="$tmp/$PACKAGE"
command -v cygpath > /dev/null 2>&1 && source=$(cygpath -m "$source")
if [ -x "$VENV/bin/python" ]; then python="$VENV/bin/python"; else python="$VENV/Scripts/python.exe"; fi
extra=""
"$python" -c 'import fastembed' 2> /dev/null && extra="[embed]"
# The keys of kb.env are none of pip's business.
env -u KB_ANTHROPIC_API_KEY -u ANTHROPIC_API_KEY -u KB_OPENAI_API_KEY -u OPENAI_API_KEY -u KB_REMOTE_TOKEN \
  "$python" -m pip install -q "$source$extra" > /dev/null 2>&1 || {
  echo "kb: update to ${latest:0:7} failed, the version here stays"
  exit 0
}
printf '%s\n' "$tree" > "$STATE/package-tree"
echo "kb: updated to the kit's ${latest:0:7}"
