#!/bin/bash
# pr-watch, handoffs and reminders write straight into the sync repo, also while a rebase runs. A
# file of theirs in a step's way is set aside and brought back, and the sync goes through. A sync
# killed in the middle of its rebase leaves it there: the next one clears it without losing a file.
# A rebase the user started is left alone.
# bash tests/sync-rebase-recover.sh
set -u
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
[ -n "${KEEP:-}" ] && echo "work folder kept: $WORK" || trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1 SYNC_RETRIES=0
git config --global user.email t@example.com
git config --global user.name t
fails=0
check() {
  if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
computer() {
  local name=$1 dir=$2 home=$3
  mkdir -p "$home/.claude" "$home/dev"
  git clone -q "$WORK/remote.git" "$dir" 2> /dev/null
  echo "$name" > "$dir/.machine"
  mkdir -p "$dir/machines"
  printf '{"devDir": "%s"}\n' "$home/dev" > "$dir/machines/$name.json"
  [ -f "$dir/sync.sh" ] || cp "$KIT"/sync/*.sh "$KIT/sync/.gitattributes" "$KIT/sync/.gitignore" "$dir/"
}
S() { HOME="$1" bash "$2/sync.sh" "${@:3}" 2>&1; }
on_remote() { git -C "$WORK/remote.git" cat-file -e "main:$1" 2> /dev/null; }
synced() { ! [ -f "$1/.state/error" ] && [ -z "$(git -C "$1" rev-list -1 origin/main..HEAD)" ]; }
no_rebase() { ! [ -d "$1/.git/rebase-merge" ] && ! [ -d "$1/.git/rebase-apply" ]; }

git init -q --bare -b main "$WORK/remote.git" 2> /dev/null || { git init -q --bare "$WORK/remote.git" && git -C "$WORK/remote.git" symbolic-ref HEAD refs/heads/main; }
HA="$WORK/ha" A="$WORK/a" HB="$WORK/hb" B="$WORK/b"
computer mac "$A" "$HA"
echo "# Rules" > "$HA/.claude/CLAUDE.md"
mkdir -p "$A/pr-watch"
echo '{"n": 1}' > "$A/pr-watch/repo-1.json"
S "$HA" "$A" init > /dev/null
S "$HA" "$A" now > /dev/null
computer pc "$B" "$HB"
S "$HB" "$B" install > /dev/null

# pr-watch writes a new record here, the sync commits it, and pr-watch writes it again while the
# rebase replays that commit (the hook stands in for it, once).
echo '{"n": 2, "checked": "first"}' > "$B/pr-watch/repo-2.json"
echo "from the mac" > "$A/notes.txt"
S "$HA" "$A" now > /dev/null
cat > "$B/.git/hooks/post-checkout" << 'EOF'
#!/bin/sh
[ -f .git/written ] && exit 0
: > .git/written
echo '{"n": 2, "checked": "during the rebase"}' > pr-watch/repo-2.json
EOF
chmod +x "$B/.git/hooks/post-checkout"
out=$(S "$HB" "$B" now)
rm "$B/.git/hooks/post-checkout"
check "a record written during the rebase does not stop the sync" 'synced "$B" && no_rebase "$B"'
check "the record reaches the other computer" 'on_remote pr-watch/repo-2.json'
check "the newest record is kept here" 'grep -q "during the rebase" "$B/pr-watch/repo-2.json"'
check "the hook did run during the rebase" '[ -f "$B/.git/written" ]'
S "$HB" "$B" now > /dev/null
check "and goes out with the next sync" 'git -C "$WORK/remote.git" show main:pr-watch/repo-2.json | grep -q "during the rebase"'

# A sync killed in the middle of its rebase: stopped on a step, its mark and an old index.lock left.
echo "again from the mac" > "$A/notes.txt"
S "$HA" "$A" now > /dev/null
echo '{"n": 3}' > "$B/pr-watch/repo-3.json"
git -C "$B" add -A && git -C "$B" commit -qm "chore(sync): update from pc"
git -C "$B" fetch -q origin
GIT_SEQUENCE_EDITOR='f() { printf "break\n" > "$1.n" && cat "$1" >> "$1.n" && mv "$1.n" "$1"; }; f' \
  git -C "$B" rebase -q -i origin/main > /dev/null 2>&1
check "the test leaves a rebase stopped halfway" '! no_rebase "$B"'
: > "$B/.state/rebasing"
: > "$B/.git/index.lock"
touch -t 202601010000 "$B/.git/index.lock"
echo '{"n": 4}' > "$B/pr-watch/repo-4.json"
out=$(S "$HB" "$B" now)
check "the next sync clears what the stopped one left" 'synced "$B" && no_rebase "$B" && ! [ -e "$B/.git/index.lock" ]'
check "it says so in the log" 'grep -q "cleared a rebase" "$B/.state/log"'
check "the branch is back on main" '[ "$(git -C "$B" symbolic-ref -q HEAD)" = refs/heads/main ]'
check "no file is lost" 'on_remote pr-watch/repo-3.json && on_remote pr-watch/repo-4.json'

# The other computer pushes while this one replays its commits: the push is refused, the sync
# replays on top of that push and pushes again.
cat > "$B/.git/hooks/pre-push" << EOF
#!/bin/sh
[ -f .git/raced ] && exit 0
: > .git/raced
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
git -C "$A" pull -q --rebase origin main
echo raced > "$A/raced.txt"
git -C "$A" add raced.txt && git -C "$A" commit -qm raced && git -C "$A" push -q origin HEAD:main
exit 0
EOF
chmod +x "$B/.git/hooks/pre-push"
echo '{"n": 6}' > "$B/pr-watch/repo-6.json"
out=$(S "$HB" "$B" now)
rm "$B/.git/hooks/pre-push"
check "the other computer did push in between" '[ -f "$B/.git/raced" ] && on_remote raced.txt'
check "a push refused because the other computer pushed goes through on the next try" 'synced "$B" && on_remote pr-watch/repo-6.json'
check "it says so in the log" 'grep -q "replaying on top of it again" "$B/.state/log"'
git -C "$A" pull -q --rebase origin main 2> /dev/null

# A rebase the user started is theirs.
echo "third from the mac" > "$A/notes.txt"
S "$HA" "$A" now > /dev/null
echo '{"n": 5}' > "$B/pr-watch/repo-5.json"
git -C "$B" add -A && git -C "$B" commit -qm "chore(sync): update from pc"
git -C "$B" fetch -q origin
GIT_SEQUENCE_EDITOR='f() { printf "break\n" > "$1.n" && cat "$1" >> "$1.n" && mv "$1.n" "$1"; }; f' \
  git -C "$B" rebase -q -i origin/main > /dev/null 2>&1
head=$(git -C "$B" rev-parse HEAD)
echo "# More rules" >> "$HB/.claude/CLAUDE.md"
out=$(S "$HB" "$B" now)
check "a rebase the user started stops the sync" 'grep -q "a rebase is in progress" "$B/.state/error"'
check "and is left as it was, nothing committed on top" '! no_rebase "$B" && [ "$(git -C "$B" rev-parse HEAD)" = "$head" ]'
git -C "$B" rebase --abort > /dev/null 2>&1

echo "$fails problem(s)"
exit $((fails > 0))
