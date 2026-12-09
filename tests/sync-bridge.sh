#!/bin/bash
# Bridge: a Mac on Syncthing, a PC that can only use git, and an always-on node that is both
# (sync.sh bridge). What one side changes reaches the other, changes made on both sides at once
# merge, pr-watch's modify/delete conflicts end as in git mode, and a real conflict stops the bridge
# without ever writing a half-merged file into the folder Syncthing carries.
#   bash tests/sync-bridge.sh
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
  [ -f "$dir/machines/$name.json" ] || printf '{"devDir": "%s"}\n' "$home/dev" > "$dir/machines/$name.json"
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
set_json() { jq "$2" "$1" > "$1.tmp" && mv "$1.tmp" "$1"; }

git init -q --bare -b main "$WORK/remote.git" 2> /dev/null || { git init -q --bare "$WORK/remote.git" && git -C "$WORK/remote.git" symbolic-ref HEAD refs/heads/main; }
HA="$WORK/ha" A="$WORK/a" HP="$WORK/hp" P="$WORK/p" HV="$WORK/hv" V="$WORK/v"
computer mac "$A" "$HA"
echo "# Rules" > "$HA/.claude/CLAUDE.md"
mkdir -p "$HA/.claude/skills/demo" "$HA/.claude/skills/other"
echo "first" > "$HA/.claude/skills/demo/SKILL.md"
echo "other" > "$HA/.claude/skills/other/SKILL.md"
echo '{"permissions": {"allow": ["Bash(ls)"]}}' > "$HA/.claude/settings.json"
S "$HA" "$A" init > /dev/null
S "$HA" "$A" now > /dev/null
computer pc "$P" "$HP"
S "$HP" "$P" install > /dev/null
S "$HP" "$P" now > /dev/null
S "$HA" "$A" now > /dev/null

# The Mac moves to Syncthing; the node joins as the bridge; the PC stays on git.
computer vps "$V" "$HV"
set_json "$A/machines/mac.json" '.syncMode = "syncthing"'
mkdir -p "$A/pr-watch"
echo '{"pr": 1, "state": "open"}' > "$A/pr-watch/one.json"
S "$HA" "$A" now > /dev/null
carry "$A" "$V"
printf '{"devDir": "%s", "syncMode": "syncthing", "backupOnly": true}\n' "$HV/dev" > "$V/machines/vps.json"
out=$(S "$HV" "$V" bridge)
check "the bridge pushes what the Mac changed" '[ "$(git -C "$WORK/remote.git" rev-parse main)" = "$(git -C "$V" rev-parse HEAD)" ] && git -C "$WORK/remote.git" cat-file -e main:pr-watch/one.json'
carry "$V" "$A"
S "$HA" "$A" now > /dev/null
S "$HP" "$P" now > /dev/null
check "the PC stays in git mode" '[[ "$(S "$HP" "$P" status)" == *"mode:    git"* ]]'
head_before=$(git -C "$V" rev-parse HEAD)
out=$(S "$HV" "$V" now)
check "a node that bridges refuses a sync" '[[ "$(S "$HV" "$V" status)" == *"only keeps the git backup"* ]]'
check "and captures nothing" '[ "$(git -C "$V" rev-parse HEAD)" = "$head_before" ] && [ -f "$V/claude/skills/demo/SKILL.md" ]'

# Mac -> PC.
echo "from the mac" > "$HA/.claude/skills/demo/SKILL.md"
S "$HA" "$A" now > /dev/null
carry "$A" "$V"
S "$HV" "$V" bridge > /dev/null
S "$HP" "$P" now > /dev/null
check "a change on the Mac reaches the PC's ~/.claude" 'grep -qx "from the mac" "$HP/.claude/skills/demo/SKILL.md"'

# PC -> Mac.
echo "from the pc" > "$HP/.claude/skills/other/SKILL.md"
S "$HP" "$P" now > /dev/null
before=$(git -C "$V" rev-parse HEAD)
S "$HV" "$V" bridge > /dev/null
check "the bridge brings the PC's change into the folder" 'grep -qx "from the pc" "$V/claude/skills/other/SKILL.md"'
check "with a fast-forward when only git moved" '[ "$(git -C "$V" rev-parse HEAD)" = "$(git -C "$WORK/remote.git" rev-parse main)" ] && [ "$(git -C "$V" rev-list --count "$before..HEAD")" -ge 1 ]'
carry "$V" "$A"
S "$HA" "$A" now > /dev/null
check "and Syncthing to the Mac's ~/.claude" 'grep -qx "from the pc" "$HA/.claude/skills/other/SKILL.md"'

# Both sides at once, different files: one merge.
echo "mac again" > "$HA/.claude/skills/demo/SKILL.md"
S "$HA" "$A" now > /dev/null
echo "pc again" > "$HP/.claude/skills/other/SKILL.md"
S "$HP" "$P" now > /dev/null
carry "$A" "$V"
out=$(S "$HV" "$V" bridge)
check "changes made on both sides merge" 'grep -qx "mac again" "$V/claude/skills/demo/SKILL.md" && grep -qx "pc again" "$V/claude/skills/other/SKILL.md"'
check "in a merge commit, pushed" '[ "$(git -C "$V" rev-list --parents -1 HEAD | wc -w | tr -d " ")" = 3 ] && [ "$(git -C "$WORK/remote.git" rev-parse main)" = "$(git -C "$V" rev-parse HEAD)" ]'
check "the folder is left clean" '[ -z "$(git -C "$V" status --porcelain)" ]'
carry "$V" "$A"
S "$HA" "$A" now > /dev/null
S "$HP" "$P" now > /dev/null
check "both computers end with both changes" 'grep -qx "pc again" "$HA/.claude/skills/other/SKILL.md" && grep -qx "mac again" "$HP/.claude/skills/demo/SKILL.md"'

# pr-watch: an active record ended on one side (deleted) and rewritten on the other.
rm "$A/pr-watch/one.json"
S "$HA" "$A" now > /dev/null
carry "$A" "$V"
echo '{"pr": 1, "state": "open", "seen": 2}' > "$P/pr-watch/one.json"
git -C "$P" commit -qam "pr-watch refresh" && git -C "$P" push -q origin HEAD:main 2> /dev/null
S "$HV" "$V" bridge > /dev/null
check "a pr-watch record ended on one side stays ended" '[ ! -e "$V/pr-watch/one.json" ] && ! git -C "$WORK/remote.git" cat-file -e main:pr-watch/one.json 2> /dev/null'
S "$HP" "$P" now > /dev/null
carry "$V" "$A"
S "$HA" "$A" now > /dev/null

# A real conflict: the same line of the same file on both sides.
echo "mac wins?" > "$HA/.claude/skills/demo/SKILL.md"
S "$HA" "$A" now > /dev/null
echo "pc wins?" > "$HP/.claude/skills/demo/SKILL.md"
S "$HP" "$P" now > /dev/null
carry "$A" "$V"
head_before=$(git -C "$V" rev-parse HEAD)
out=$(S "$HV" "$V" bridge)
check "a real conflict stops the bridge and names the file" '[[ "$(S "$HV" "$V" status)" == *"claude/skills/demo/SKILL.md"* ]]'
check "without writing conflict markers into the folder" '[ "$(cat "$V/claude/skills/demo/SKILL.md")" = "mac wins?" ] && ! grep -rq "^<<<<<<<" "$V/claude"'
check "nor merging or pushing" '[ "$(git -C "$V" rev-list --parents -1 HEAD | wc -w | tr -d " ")" = 2 ] && [ "$(git -C "$WORK/remote.git" log -1 --format=%s main)" = "chore(sync): update from pc" ]'

# A file Syncthing brings while the bridge runs is taken in by the next run, never overwritten.
git -C "$V" reset -q --hard "$head_before"
echo "pc wins?" > "$V/claude/skills/demo/SKILL.md"
S "$HV" "$V" bridge > /dev/null
echo "late" > "$V/claude/skills/other/SKILL.md"
S "$HV" "$V" bridge > /dev/null
check "a late Syncthing file is committed and pushed" 'git -C "$WORK/remote.git" show main:claude/skills/other/SKILL.md | grep -qx late'

check "the bridge refuses in git mode" '[[ "$(S "$HP" "$P" bridge)" == *"is for a Syncthing node"* ]]'

# A git computer encrypts a folder the Syncthing side doesn't know of yet: nothing of it is
# committed here, so nothing goes out in clear.
S "$HV" "$V" bridge > /dev/null
S "$HP" "$P" now > /dev/null
printf '%s\n%s\n' '# encrypted folders (sync.sh crypt): everything below is kept by sync.sh' 'private/** filter=git-crypt diff=git-crypt' >> "$P/.gitattributes"
git -C "$P" commit -qam "encrypt private/" && git -C "$P" push -q origin HEAD:main 2> /dev/null
check "the PC's encryption reached the remote" 'git -C "$WORK/remote.git" show main:.gitattributes | grep -q "^private/\*\* filter=git-crypt"'
mkdir -p "$V/private" && echo "secret note" > "$V/private/n.md"
S "$HV" "$V" bridge > /dev/null
check "a folder the git side encrypts is never committed in clear" '! git -C "$V" cat-file -e HEAD:private/n.md 2> /dev/null && ! git -C "$WORK/remote.git" cat-file -e main:private/n.md 2> /dev/null'
check "and the bridge says how to take the encryption in" '[[ "$(S "$HV" "$V" status)" == *"the git computers encrypt private"* ]]'
if [ "$fails" -gt 0 ]; then
  echo "--- debug: origin/main's .gitattributes as the bridge sees it"
  MSYS2_ARG_CONV_EXCL='*' git -C "$V" show origin/main:.gitattributes | tail -3
  echo "--- debug: the bridge's status and log"
  S "$HV" "$V" status | tail -8
fi

echo "$fails problem(s)"
[ "$fails" -eq 0 ]
