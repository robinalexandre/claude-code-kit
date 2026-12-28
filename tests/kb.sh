#!/bin/bash
# Checks skills/kb in a throwaway home: the package installs in a virtualenv and passes its own
# tests, notes are indexed and found, and the recall hook says which notes match a prompt or a
# repository. bash tests/kb.sh   (needs Python 3.12+, jq and the network for pip)
set -u
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
mkdir -p "$HOME/.claude"
fails=0
check() {
  if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}

py=""
for candidate in python3.13 python3.12 python3 python; do
  command -v "$candidate" > /dev/null 2>&1 || continue
  "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 12))' 2> /dev/null && { py=$candidate; break; }
done
[ -n "$py" ] || { echo "FAIL Python 3.12 or newer is missing"; exit 1; }

"$py" -m venv "$T/venv" || { echo "FAIL venv"; exit 1; }
if [ -x "$T/venv/bin/python" ]; then BIN="$T/venv/bin"; else BIN="$T/venv/Scripts"; fi
"$BIN/python" -m pip install -q --upgrade pip > /dev/null
PKG="$KIT/skills/kb/package"
command -v cygpath > /dev/null 2>&1 && PKG=$(cygpath -m "$PKG")
"$BIN/python" -m pip install -q "$PKG[dev]" || { echo "FAIL pip install"; exit 1; }
KB=$(ls "$BIN"/kb "$BIN"/kb.exe 2> /dev/null | head -1)
check "kb installed" '[ -x "$KB" ]'

(cd "$KIT/skills/kb/package" && "$BIN/pytest" -q tests > "$T/pytest.log" 2>&1)
passed=$?
check "the package's own tests pass" '[ "$passed" -eq 0 ]'
[ "$passed" -eq 0 ] || grep -E "^(E  |FAILED|ERROR)" "$T/pytest.log"

# Python on Windows takes its home from USERPROFILE, not from this HOME: name the folders.
NOTES="$HOME/.claude/knowledge"
mkdir -p "$NOTES" "$HOME/.claude/kb"
win() { if command -v cygpath > /dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
export KB_EMBED=none KB_BIN=$KB KB_NOTES="$(win "$NOTES")" KB_DB="$(win "$HOME/.claude/kb/index.sqlite")"
cat > "$NOTES/acme-accountant.md" << 'EOF'
---
name: acme-accountant
title: Acme Books is the accounting firm
type: fact
trust: user
topics: [accounting, my-company]
---

Mails from Acme Books concern [[my-company]].
EOF
cat > "$NOTES/my-company.md" << 'EOF'
---
name: my-company
title: My Company, the repository and the business
type: project
source: "curator, session:abcd"
---

The my-company repository holds the shop; its main branch deploys.
EOF
out=$("$KB" index 2>&1)
check "kb index: two notes" '[[ "$out" == *"2 notes"* ]]'
check "kb search --text finds the accountant" '[ "$("$KB" --json search --text accounting firm | jq -r ".[0].name")" = acme-accountant ]'
check "kb related: the link both ways" '"$KB" --json related my-company | jq -e ".nodes | map(.name) | index(\"acme-accountant\")" > /dev/null'
check "kb check: nothing to report" '"$KB" check | grep -q "nothing to report"'

# The smallest PNG there is: one pixel.
"$BIN/python" -c 'import base64, sys; open(sys.argv[1], "wb").write(base64.b64decode(sys.argv[2]))' \
  "$(win "$T/rack.png")" iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==
"$KB" add "$(win "$T/rack.png")" --title "Plan of the network rack" --text "Switch in U2, router in U3." > /dev/null
check "kb add: the file is next to the notes" '[ -f "$NOTES/media/plan-of-the-network-rack.png" ]'
check "kb search --media finds it by its words" '[ "$("$KB" --json search --text --media router | jq -r ".[0].media[0].kind")" = image ]'
check "kb check: a picture that is there is no problem" '"$KB" check | grep -q "nothing to report"'

out=$(echo '{"prompt":"who is the accounting firm we use for the books"}' | bash "$KIT/skills/kb/recall.sh" prompt)
check "recall prompt: names the note" '[[ "$out" == *"acme-accountant [fact, user]"* ]]'
out=$(echo '{"prompt":"/help"}' | bash "$KIT/skills/kb/recall.sh" prompt)
check "recall prompt: quiet on a slash command" '[ -z "$out" ]'
mkdir -p "$HOME/dev/my-company"
out=$(echo "{\"cwd\":\"$HOME/dev/my-company\"}" | CLAUDE_DEV_ROOT="$HOME/dev" bash "$KIT/skills/kb/recall.sh" start)
check "recall start: the note of this repository, marked as the curator's" '[[ "$out" == *"my-company [project, by the curator]"* ]]'
check "recall start: says to search before guessing" '[[ "$out" == *"search \"<question>\"\` before guessing"* ]]'
out=$(echo '{}' | bash "$KIT/skills/kb/recall.sh" start)
check "recall start: the rule even outside a repository" '[[ "$out" == "Knowledge base: whenever"* ]]'
printf '#!/bin/sh\nexec sleep 30\n' > "$T/slow-kb" && chmod +x "$T/slow-kb"
began=$(date +%s)
out=$(echo '{"prompt":"who is the accounting firm we use for the books"}' | KB_BIN="$T/slow-kb" KB_RECALL_BUDGET=1 bash "$KIT/skills/kb/recall.sh" prompt)
check "recall prompt: a search past its budget is dropped" '[ -z "$out" ] && [ $(( $(date +%s) - began )) -lt 6 ]'
cat > "$T/server-kb" << 'EOF'
#!/bin/sh
printf '[{"name":"deploy-window","title":"waits %ss","type":"decision","trust":null,"path":null,"remote":true}]\n' "$KB_REMOTE_TIMEOUT"
EOF
chmod +x "$T/server-kb"
out=$(echo '{"prompt":"when do we deploy the shop to production"}' | KB_BIN="$T/server-kb" bash "$KIT/skills/kb/recall.sh" prompt)
check "recall prompt: a server hit says so, and leaves time for the search here" '[[ "$out" == *"- deploy-window [decision]: waits 2s · from the server"* ]]'
out=$(echo '{"prompt":"nothing matches here"}' | KB_BIN=/nowhere/kb bash "$KIT/skills/kb/recall.sh" prompt)
check "recall: silent when kb is not installed" '[ -z "$out" ]'

printf 'KB_CURATE=off\n' > "$HOME/.claude/kb.env.test"
mkdir -p "$HOME/.claude/kb" && mv "$HOME/.claude/kb.env.test" "$HOME/.claude/kb/kb.env"
out=$(bash "$KIT/skills/kb/morning.sh" 2>&1)
check "morning.sh: quiet when the curation is off" '[ -z "$out" ] && [ ! -f "$HOME/.claude/kb/curate.log" ]'

rm "$HOME/.claude/kb/kb.env"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$T/calls" > "$T/fake-kb" && chmod +x "$T/fake-kb"
curated() { : > "$T/calls"; KB_BIN="$T/fake-kb" bash "$KIT/skills/kb/morning.sh"; grep -c '^curate --day' "$T/calls"; }
check "morning.sh: a week back the first time" '[ "$(curated)" = 7 ]'
check "morning.sh: nothing twice" '[ "$(curated)" = 0 ]'

# A curation that stopped is said at session start.
start() { echo '{}' | KB_BIN="$T/fake-kb" bash "$KIT/skills/kb/recall.sh" start; }
stopped() { [[ "$(start)" == *"morning curation is not writing notes"* ]]; }
check "recall start: quiet while the curation works" '! stopped'
printf '#!/bin/sh\n[ "$1" = curate ] && { echo "no agent here"; exit 1; }\nexit 0\n' > "$T/broken-kb" && chmod +x "$T/broken-kb"
echo 2020-01-01 > "$HOME/.claude/kb/curated-until"
check "recall start: says when no run finished for days" 'stopped && [[ "$(start)" == *"no run finished"* ]]'
KB_BIN="$T/broken-kb" bash "$KIT/skills/kb/morning.sh"
check "recall start: says why the last run failed" 'stopped && [[ "$(start)" == *"no agent here"* ]]'
check "recall start: quiet when the curation is off" '! KB_CURATE=off stopped'
curated > /dev/null
check "recall start: quiet again once a run works" '! stopped'

# update.sh, on a clone of a kit whose package moves; pip is a stand-in that notes its calls.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
git init -q -b main "$T/kit" && mkdir -p "$T/kit/skills/kb/package"
echo one > "$T/kit/skills/kb/package/a" && git -C "$T/kit" add . && git -C "$T/kit" commit -q -m one
git clone -q "$T/kit" "$T/clone"
mkdir -p "$HOME/.claude/kb/venv/bin" && : > "$HOME/.claude/kb/venv/pyvenv.cfg"
printf '#!/bin/sh\n[ "$1" = -c ] && exit 1\nfor last; do :; done\ncat "$last/a" >> "%s"\n[ ! -f "%s" ]\n' "$T/pip" "$T/pip-fails" > "$HOME/.claude/kb/venv/bin/python"
chmod +x "$HOME/.claude/kb/venv/bin/python"
update() { KB_KIT="$T/clone" bash "$KIT/skills/kb/update.sh"; }
check "update.sh: installs the kit's kb" '[[ "$(update)" == "kb: updated"* ]] && [ "$(cat "$T/pip")" = one ]'
check "update.sh: quiet when nothing moved" '[ -z "$(update)" ]'
echo two > "$T/kit/skills/kb/package/a" && git -C "$T/kit" commit -q -am two
check "update.sh: KB_UPDATE=off stops it" '[ -z "$(KB_UPDATE=off update)" ]'
: > "$T/pip-fails"
check "update.sh: a failed install is tried again" '[[ "$(update)" == *failed* ]] && rm "$T/pip-fails" && [[ "$(update)" == "kb: updated"* ]]'
check "update.sh: the clone's own files are left alone" '[ "$(cat "$T/clone/skills/kb/package/a")" = one ]'

echo
echo "$fails problem(s)"
exit $((fails > 0))
