#!/bin/bash
# Sets up lineup-sessions: fetches the session uploader and runner of Lineup's latest release,
# pairs this computer with your Lineup server and adds the uploader's hooks. Run it again any
# time (it also updates the scripts):
#   bash ~/.claude/hooks/setup/lineup-sessions.sh
set -eu
LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)
. "$LIB/jq.sh"
. "$LIB/ask.sh"
. "$LIB/kit.sh"
H=${LINEUP_SESSIONS_DIR:-$HOME/.claude/hooks}

# secret KEY PROMPT: a pairing code, asked like reply but never recorded in kit-answers.txt.
secret() {
  local answer=""
  if [ -n "${KIT_INSTALL_ANSWERS:-}" ]; then
    answer=$(kit_answer_in_file "$1")
  elif kit_tty; then
    read -r -p "$2 " answer < /dev/tty || answer=""
  fi
  printf '%s' "$answer"
}

if ! bash "$H/lineup-sessions.sh" fetch; then
  echo "  The scripts could not be fetched; run this setup again later."
  exit 0
fi
py=$(bash "$H/lineup-sessions.sh" python)

url=$(reply lineup-sessions.url "Your Lineup server's hub address (https://<server>/hub/v1), blank to pair later:" "")
if [ -n "$url" ]; then
  code=$(secret lineup-sessions.code "An uploader pairing code from the Lineup app (Settings › Devices), blank to skip:")
  if [ -n "$code" ]; then
    $py -I "$H/session_upload.py" pair --url "$url" --code "$code" || echo "  Pairing failed; pair later: $py -I $H/session_upload.py pair --url $url --code <CODE>"
  fi
fi
$py -I "$H/session_upload.py" hooks install

if [ -n "$url" ] && ask lineup-sessions.runner "Let the Lineup app start and drive sessions on this computer too?"; then
  rcode=$(secret lineup-sessions.runner-code "A runner pairing code from the Lineup app:")
  if [ -n "$rcode" ] && $py -I "$H/session_remote.py" pair --url "$url" --code "$rcode"; then
    $py -I "$H/session_remote.py" on
    $py -I "$H/session_remote.py" service install || echo "  Start it by hand: $py -I $H/session_remote.py run"
    echo "  Allow each folder the app may start sessions in: $py -I $H/session_remote.py allow <folder>"
  else
    echo "  Runner not paired; later: $py -I $H/session_remote.py pair --url $url --code <CODE>"
  fi
fi
echo "  Update the scripts to a newer Lineup release any time: bash $H/lineup-sessions.sh fetch"
kit_setup_mark lineup-sessions done
