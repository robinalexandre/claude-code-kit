#!/bin/bash
# Checks hooks/lineup-sessions.sh against a fake GitHub on disk (file:// URLs): the latest release
# fetched, a chosen tag fetched, a file that is not a Python script refused with nothing changed,
# a missing release refused, the release kept. bash tests/lineup-sessions.sh
set -u
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
S="$KIT/hooks/lineup-sessions.sh"
fails=0

check() {
  if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}

release() {
  local tag=$1 body=$2 dir="$T/raw/o/r/$1/clients/session_upload"
  mkdir -p "$dir"
  printf '#!/usr/bin/env python3\n%s\n' "$body" > "$dir/session_upload.py"
  printf '#!/usr/bin/env python3\n%s\n' "$body" > "$dir/session_remote.py"
}
latest_is() {
  mkdir -p "$T/api/repos/o/r/releases"
  printf '{"tag_name": "%s"}\n' "$1" > "$T/api/repos/o/r/releases/latest"
}

export LINEUP_SESSIONS_REPO=o/r LINEUP_SESSIONS_API="file://$T/api" LINEUP_SESSIONS_RAW="file://$T/raw"
export LINEUP_SESSIONS_DIR="$T/hooks"
D=$LINEUP_SESSIONS_DIR

release v1.0.0 'VERSION = "1.0.0"'
release v1.1.0 'VERSION = "1.1.0"'
latest_is v1.1.0

check "a Python is found" '[ -n "$(bash "$S" python)" ]'
check "nothing fetched yet" '[ "$(bash "$S" version)" = "not fetched yet" ]'
bash "$S" fetch > /dev/null 2>&1
check "the latest release fetched" 'grep -q "1.1.0" "$D/session_upload.py" && grep -q "1.1.0" "$D/session_remote.py"'
check "its tag kept" '[ "$(bash "$S" version)" = v1.1.0 ]'
bash "$S" fetch v1.0.0 > /dev/null 2>&1
check "a chosen tag fetched" 'grep -q "1.0.0" "$D/session_upload.py" && [ "$(bash "$S" version)" = v1.0.0 ]'

mkdir -p "$T/raw/o/r/v2.0.0/clients/session_upload"
echo "<html>not found</html>" > "$T/raw/o/r/v2.0.0/clients/session_upload/session_upload.py"
printf '#!/usr/bin/env python3\nx = 1\n' > "$T/raw/o/r/v2.0.0/clients/session_upload/session_remote.py"
check "a page that is not a script refused" '! bash "$S" fetch v2.0.0 > /dev/null 2>&1'
check "nothing changed after a refusal" 'grep -q "1.0.0" "$D/session_upload.py" && [ "$(bash "$S" version)" = v1.0.0 ]'
check "no temporary folder left" '[ -z "$(ls -A "$D" | grep "^\.lineup-sessions\.")" ]'

release v3.0.0 'def broken(:'
check "a script that does not parse refused" '! bash "$S" fetch v3.0.0 > /dev/null 2>&1 && grep -q "1.0.0" "$D/session_upload.py"'
check "a missing tag refused" '! bash "$S" fetch v9.9.9 > /dev/null 2>&1'
check "a tag that is not a version refused" '! bash "$S" fetch "../../etc" > /dev/null 2>&1'
latest_is ""
check "no latest release refused" '! bash "$S" fetch > /dev/null 2>&1'
check "the usage on no command" '! bash "$S" > /dev/null 2>&1'

# The setup: fetches, pairs with the code given, adds the hooks, never records the code.
export HOME="$T/home"
mkdir -p "$HOME/.claude"
release v4.0.0 "import sys; open('$T/calls', 'a').write(' '.join(sys.argv[1:]) + '\n')"
latest_is v4.0.0
printf 'lineup-sessions.url=https://lineup.example/hub/v1\nlineup-sessions.code=CODE-123\nlineup-sessions.runner=n\n' > "$T/answers"
cp "$KIT/hooks/lineup-sessions.sh" "$D/lineup-sessions.sh"
mkdir -p "$T/setup/hooks/setup" && cp "$KIT/hooks/setup/lineup-sessions.sh" "$T/setup/hooks/setup/" && cp -R "$KIT/hooks/lib" "$T/setup/hooks/lib"
KIT_INSTALL_ANSWERS="$T/answers" bash "$T/setup/hooks/setup/lineup-sessions.sh" > /dev/null 2>&1
check "setup paired the uploader" 'grep -qx "pair --url https://lineup.example/hub/v1 --code CODE-123" "$T/calls"'
check "setup added the hooks" 'grep -qx "hooks install" "$T/calls"'
check "setup left the runner alone" '! grep -q "^on$" "$T/calls"'
check "the pairing code is not recorded" '! grep -q CODE-123 "$HOME/.claude/kit-answers.txt" 2> /dev/null'
check "the hub address is recorded" 'grep -q "lineup-sessions.url=https://lineup.example" "$HOME/.claude/kit-answers.txt"'

echo "$fails problem(s)"
[ "$fails" -eq 0 ]
