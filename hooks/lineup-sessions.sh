#!/bin/bash
# Lineup sessions: fetches the session uploader and the session runner of a Lineup release
# (https://github.com/robinalexandre/lineup, clients/session_upload) into ~/.claude/hooks, so your
# Claude Code sessions show in the Lineup app and the app can start and drive them. The scripts
# add their own hooks (session_upload.py hooks install); this one only fetches and updates them,
# and never runs as a hook itself.
#
#   bash ~/.claude/hooks/lineup-sessions.sh fetch [vX.Y.Z]   # the latest release by default
#   bash ~/.claude/hooks/lineup-sessions.sh version          # the release fetched last
#   bash ~/.claude/hooks/lineup-sessions.sh python           # the Python command the scripts run with
set -eu

REPO=${LINEUP_SESSIONS_REPO:-robinalexandre/lineup}
API=${LINEUP_SESSIONS_API:-https://api.github.com}
RAW=${LINEUP_SESSIONS_RAW:-https://raw.githubusercontent.com}
DEST=${LINEUP_SESSIONS_DIR:-$HOME/.claude/hooks}
FILES="session_upload.py session_remote.py"
STAMP="$DEST/.lineup-sessions-release"

# A native Python 3.9 or later: on Windows the scripts need Windows' own (py -3), not MSYS's.
python_cmd() {
  local c
  for c in "py -3" python3 python; do
    if $c -c 'import sys; sys.exit(sys.version_info < (3, 9))' > /dev/null 2>&1; then
      printf '%s' "$c"
      return 0
    fi
  done
  echo "lineup-sessions: Python 3.9 or later is needed" >&2
  return 1
}

latest() {
  curl -fsSL "$API/repos/$REPO/releases/latest" | jq -r '.tag_name // empty'
}

fetch() {
  local tag=${1:-} py tmp f
  [ -n "$tag" ] || tag=$(latest) || true
  case "$tag" in
    v[0-9]*.[0-9]*.[0-9]*) ;;
    *)
      echo "lineup-sessions: no release found for $REPO (${tag:-none})" >&2
      return 1
      ;;
  esac
  py=$(python_cmd)
  mkdir -p "$DEST"
  tmp=$(mktemp -d "$DEST/.lineup-sessions.XXXXXX")
  for f in $FILES; do
    if ! curl -fsSL "$RAW/$REPO/$tag/clients/session_upload/$f" -o "$tmp/$f"; then
      echo "lineup-sessions: could not download $f of $tag; nothing changed" >&2
      rm -rf "$tmp"
      return 1
    fi
    if [ ! -s "$tmp/$f" ] ||
      ! $py -I -c 'import ast, sys; ast.parse(open(sys.argv[1], "rb").read())' "$tmp/$f" > /dev/null 2>&1; then
      echo "lineup-sessions: $f of $tag is not a Python script; nothing changed" >&2
      rm -rf "$tmp"
      return 1
    fi
  done
  for f in $FILES; do mv -f "$tmp/$f" "$DEST/$f"; done
  rm -rf "$tmp"
  printf '%s\n' "$tag" > "$STAMP"
  echo "Lineup sessions $tag in $DEST"
}

case "${1:-}" in
  fetch) fetch "${2:-}" ;;
  version) cat "$STAMP" 2> /dev/null || echo "not fetched yet" ;;
  python) python_cmd ;;
  *)
    sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
