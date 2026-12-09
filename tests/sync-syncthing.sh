#!/bin/bash
# Syncthing mode: two computers whose ~/.claude-sync folders are carried by Syncthing (copied here
# by `carry`, which leaves .git, .state and .machine alone as .stignore does). Changes reach the
# other computer's ~/.claude without being undone by its next capture, settings changed on both
# merge, conflict copies are merged or listed once, never applied, and sync.sh backup pushes the
# snapshot without ever pulling.
#   bash tests/sync-syncthing.sh
set -u
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
[ -n "${KEEP:-}" ] && echo "work folder kept: $WORK" || trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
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
# carry SRC DST: what Syncthing does between two folders, without its ignored paths.
carry() {
  local f
  (cd "$1" && find . \( -name .git -o -name .state -o -name .machine \) -prune -o -type f -print) | sed 's#^\./##' > "$WORK/carry-src"
  (cd "$2" && find . \( -name .git -o -name .state -o -name .machine \) -prune -o -type f -print) | sed 's#^\./##' > "$WORK/carry-dst"
  while IFS= read -r f; do
    cmp -s "$1/$f" "$2/$f" || { mkdir -p "$(dirname "$2/$f")" && cp -p "$1/$f" "$2/$f"; }
  done < "$WORK/carry-src"
  grep -vxF -f "$WORK/carry-src" "$WORK/carry-dst" | while IFS= read -r f; do rm -f "$2/$f"; done
}
syncthing_mode() {
  local f
  for f in "$1"/machines/*.json; do jq '.syncMode = "syncthing"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"; done
}

git init -q --bare -b main "$WORK/remote.git" 2> /dev/null || { git init -q --bare "$WORK/remote.git" && git -C "$WORK/remote.git" symbolic-ref HEAD refs/heads/main; }
HA="$WORK/ha" A="$WORK/a" HB="$WORK/hb" B="$WORK/b"
computer mac "$A" "$HA"
echo "# Rules" > "$HA/.claude/CLAUDE.md"
mkdir -p "$HA/.claude/skills/demo" "$HA/.claude/skills/old"
echo "first" > "$HA/.claude/skills/demo/SKILL.md"
echo "old" > "$HA/.claude/skills/old/SKILL.md"
echo '{"permissions": {"allow": ["Bash(ls)"]}}' > "$HA/.claude/settings.json"
S "$HA" "$A" init > /dev/null
S "$HA" "$A" now > /dev/null
computer pc "$B" "$HB"
S "$HB" "$B" install > /dev/null
S "$HB" "$B" now > /dev/null
S "$HA" "$A" now > /dev/null

# Both switch to Syncthing.
syncthing_mode "$A"
carry "$A" "$B"
S "$HA" "$A" now > /dev/null
S "$HB" "$B" now > /dev/null
check "the mode shows in status" '[[ "$(S "$HA" "$A" status)" == *"mode:    syncthing"* ]]'
check ".stignore keeps .git, .state and .machine on each computer" 'grep -qx .git "$A/.stignore" && grep -qx .state "$A/.stignore" && grep -qx .machine "$A/.stignore"'
remote_head=$(git -C "$WORK/remote.git" rev-parse main)

echo "second" > "$HA/.claude/skills/demo/SKILL.md"
rm -rf "$HA/.claude/skills/old"
mkdir -p "$(S "$HA" "$A" status | awk '/^memory:/ { print $2 }')"
S "$HA" "$A" now > /dev/null
carry "$A" "$B"
out=$(S "$HB" "$B" poll)
check "a poll sees what Syncthing brought" '[[ "$out" == *"files came in: syncing"* ]]'
check "the change reaches the other computer" 'grep -qx second "$HB/.claude/skills/demo/SKILL.md"'
check "and so does the deletion" '[ ! -e "$HB/.claude/skills/old/SKILL.md" ]'
check "its capture did not undo them" 'grep -qx second "$B/claude/skills/demo/SKILL.md" && [ ! -e "$B/claude/skills/old/SKILL.md" ]'
head=$(git -C "$B" rev-parse HEAD)
out=$(rm -f "$B/.state/poll-at"; S "$HB" "$B" poll)
check "a poll with nothing new only gives the head" '[ "$out" = "head $head" ]'
check "nothing went to the remote" '[ "$(git -C "$WORK/remote.git" rev-parse main)" = "$remote_head" ]'

# Settings changed on both before they meet: both kept.
jq '.permissions.allow += ["Bash(pwd)"]' "$HB/.claude/settings.json" > "$WORK/s" && mv "$WORK/s" "$HB/.claude/settings.json"
S "$HB" "$B" now > /dev/null
jq '.permissions.allow += ["Bash(date)"]' "$HA/.claude/settings.json" > "$WORK/s" && mv "$WORK/s" "$HA/.claude/settings.json"
carry "$B" "$A"
S "$HA" "$A" now > /dev/null
check "settings changed on both computers keep both changes" 'jq -e ".permissions.allow | index(\"Bash(pwd)\") and index(\"Bash(date)\")" "$HA/.claude/settings.json" > /dev/null'
check "in the shared file too" 'jq -e ".permissions.allow | index(\"Bash(pwd)\") and index(\"Bash(date)\")" "$A/settings.shared.json" > /dev/null'

# Conflict copies.
mkdir -p "$A/memory" "$A/knowledge" "$A/pr-watch"
printf '%s\n' '---' 'name: n' '---' 'one' > "$A/memory/n.md"
printf '%s\n' 'k one' > "$A/knowledge/k.md"
echo '{"v": 1}' > "$A/pr-watch/p.json"
S "$HA" "$A" now > /dev/null
printf '%s\n' '---' 'name: n' '---' 'one' 'from here' > "$A/memory/n.md"
printf '%s\n' '---' 'name: n' '---' 'one' 'from there' > "$A/memory/n.sync-conflict-20261208-101010-ABCDEFG.md"
printf '%s\n' 'k one' 'k here' > "$A/knowledge/k.md"
printf '%s\n' 'k zero' 'k there' > "$A/knowledge/k.sync-conflict-20261208-101010-ABCDEFG.md"
echo '{"v": 2}' > "$A/pr-watch/p.json"
touch -t 202601010000 "$A/pr-watch/p.json"
echo '{"v": 3}' > "$A/pr-watch/p.sync-conflict-20261208-101010-ABCDEFG.json"
echo "theirs" > "$A/claude/skills/demo/SKILL.sync-conflict-20261208-101010-ABCDEFG.md"
echo '{"notes": ["assistant/facts/*.md"]}' > "$A/sync.json"
mkdir -p "$A/assistant/facts" "$A/assistant/tasks"
echo "fact here" > "$A/assistant/facts/f.md"
echo "fact there" > "$A/assistant/facts/f.sync-conflict-20261208-101010-ABCDEFG.md"
printf '%s\n' 'status: open' > "$A/assistant/tasks/t.md"
printf '%s\n' 'status: done' > "$A/assistant/tasks/t.sync-conflict-20261208-101010-ABCDEFG.md"
out=$(S "$HA" "$A" start)
check "a folder listed in sync.json's notes merges too" 'grep -qx "fact here" "$A/assistant/facts/f.md" && grep -qx "fact there" "$A/assistant/facts/f.md"'
check "a task with a front matter is never merged, only listed" '[ "$(cat "$A/assistant/tasks/t.md")" = "status: open" ] && [[ "$out" == *"t.sync-conflict-20261208-101010-ABCDEFG.md"* ]]'
S "$HA" "$A" tidy keep assistant/tasks/t.md > /dev/null
check "a memory note keeps both sides" 'grep -qx "from here" "$A/memory/n.md" && grep -qx "from there" "$A/memory/n.md" && [ "$(grep -c "^one$" "$A/memory/n.md")" = 1 ]'
check "a note with no common base keeps both texts, shared lines once" '[ "$(cat "$A/knowledge/k.md" | tr "\n" " ")" = "k one k here k zero k there " ]'
check "the merged copies are gone" '[ ! -e "$A/memory/n.sync-conflict-20261208-101010-ABCDEFG.md" ] && [ ! -e "$A/knowledge/k.sync-conflict-20261208-101010-ABCDEFG.md" ]'
check "JSON: the newer side wins" 'jq -e ".v == 3" "$A/pr-watch/p.json" > /dev/null'
check "the other side is kept as .bak" 'jq -e ".v == 2" "$A/pr-watch/p.json.bak" > /dev/null'
check "a skill's conflict is listed at session start" '[[ "$out" == *"SKILL.sync-conflict-20261208-101010-ABCDEFG.md"* ]] && [[ "$out" == *"tidy keep"* ]]'
out=$(S "$HA" "$A" start)
check "only once" '[[ "$out" != *"SKILL.sync-conflict"* ]]'
S "$HA" "$A" now > /dev/null
check "a conflict copy never reaches ~/.claude" '[ ! -e "$HA/.claude/skills/demo/SKILL.sync-conflict-20261208-101010-ABCDEFG.md" ]'
check "nor the snapshot" '[ -z "$(git -C "$A" ls-files "*.sync-conflict-*" "*.bak")" ]'
S "$HA" "$A" tidy take "claude/skills/demo/SKILL.sync-conflict-20261208-101010-ABCDEFG.md" > /dev/null
check "tidy take puts the copy in place" 'grep -qx theirs "$A/claude/skills/demo/SKILL.md"'
echo "x" > "$A/claude/skills/demo/SKILL.sync-conflict-20261208-111111-ABCDEFG.md"
out=$(S "$HA" "$A" tidy keep claude/skills/demo/SKILL.md)
check "tidy keep drops the copy" '[ ! -e "$A/claude/skills/demo/SKILL.sync-conflict-20261208-111111-ABCDEFG.md" ] && [[ "$out" == *"no conflict copies left"* ]]'

# The backup pushes the snapshot and never pulls.
out=$(S "$HA" "$A" backup)
check "sync.sh backup pushes the snapshot" '[ "$(git -C "$WORK/remote.git" rev-parse main)" = "$(git -C "$A" rev-parse HEAD)" ]'
jq '.gitBackup = true' "$A/machines/mac.json" > "$WORK/m" && mv "$WORK/m" "$A/machines/mac.json"
echo "backed up" > "$HA/.claude/skills/demo/SKILL.md"
S "$HA" "$A" now > /dev/null
check "the gitBackup computer pushes from its own syncs" '[ "$(git -C "$WORK/remote.git" rev-parse main)" = "$(git -C "$A" rev-parse HEAD)" ]'
git clone -q "$WORK/remote.git" "$WORK/stray" 2> /dev/null
git -C "$WORK/stray" commit -q --allow-empty -m stray && git -C "$WORK/stray" push -q origin HEAD:main
echo "third" > "$HA/.claude/skills/demo/SKILL.md"
S "$HA" "$A" now > /dev/null
out=$(S "$HA" "$A" backup)
check "something else pushing stops the backup" '[[ "$out" == *"something else pushes there"* ]] && [ "$(git -C "$WORK/remote.git" log -1 --format=%s main)" = stray ]'
S "$HA" "$A" now > /dev/null
check "the sync itself still works, with a warning" '[[ "$(S "$HA" "$A" status)" == *"warning: the git backup failed"* ]] && [[ "$(S "$HA" "$A" status)" == *"error:   none"* ]]'

# A backup-only node never captures.
jq '.backupOnly = true' "$B/machines/pc.json" > "$WORK/m" && mv "$WORK/m" "$B/machines/pc.json"
out=$(S "$HB" "$B" now)
check "a backup-only node refuses a sync" '[[ "$out" == *"only keeps the git backup"* ]]'

echo "$fails problem(s)"
exit $((fails > 0))
