#!/bin/bash
# sync.json "localCommands": the hooks and the status line a tool installs on each computer by itself
# (with that computer's own interpreter) are never shared, never removed, and each computer keeps its
# own, while everything else in settings.json still syncs.
#   bash tests/sync-local-commands.sh
set -u
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$KIT/sync/jq.sh"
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
edit() { jq "$2" "$1" > "$WORK/s" && mv "$WORK/s" "$1"; }
commands() { jq -r '[.hooks[]?[].hooks[].command] | sort | join("|")' "$1"; }
# tool HOME PYTHON: what the tool's own installer does.
tool() {
  edit "$1/.claude/settings.json" ".hooks.Stop += [{hooks: [{type: \"command\", command: \"$2 $1/.claude/hooks/tool.py live\"}]}]
    | .statusLine = {type: \"command\", command: \"$2 $1/.claude/hooks/tool.py line\"}"
}

git init -q --bare -b main "$WORK/remote.git" 2> /dev/null || { git init -q --bare "$WORK/remote.git" && git -C "$WORK/remote.git" symbolic-ref HEAD refs/heads/main; }
HA="$WORK/ha" A="$WORK/a" HB="$WORK/hb" B="$WORK/b"
computer mac "$A" "$HA"
echo "# Rules" > "$HA/.claude/CLAUDE.md"
echo '{"localCommands": ["hooks/tool.py"]}' > "$A/sync.json"
cat > "$HA/.claude/settings.json" << 'EOF'
{"statusLine": {"type": "command", "command": "bash line.sh"},
 "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "bash mine.sh"}]}]}}
EOF
S "$HA" "$A" init > /dev/null
S "$HA" "$A" now > /dev/null
computer pc "$B" "$HB"
S "$HB" "$B" install > /dev/null
S "$HB" "$B" now > /dev/null
S "$HA" "$A" now > /dev/null

tool "$HB" "py -3"
S "$HB" "$B" now > /dev/null
S "$HA" "$A" now > /dev/null
check "the tool's hook and status line stay out of the shared settings" '! grep -q tool.py "$B/settings.shared.json"'
check "the shared status line is kept" 'jq -e ".statusLine.command == \"bash line.sh\"" "$B/settings.shared.json" > /dev/null'
check "the computer that has them keeps them" 'grep -q "py -3 .*tool.py live" "$HB/.claude/settings.json" && grep -q "py -3 .*tool.py line" "$HB/.claude/settings.json"'
check "the other computer gets neither" '! grep -q tool.py "$HA/.claude/settings.json" && jq -e ".statusLine.command == \"bash line.sh\"" "$HA/.claude/settings.json" > /dev/null'

tool "$HA" python3
S "$HA" "$A" now > /dev/null
edit "$HB/.claude/settings.json" '.hooks.Stop += [{hooks: [{type: "command", command: "bash new.sh"}]}]'
S "$HB" "$B" now > /dev/null
S "$HA" "$A" now > /dev/null
S "$HB" "$B" now > /dev/null
check "each computer keeps its own, and the other hooks still sync" \
  '[ "$(commands "$HA/.claude/settings.json")" = "bash mine.sh|bash new.sh|python3 $HA/.claude/hooks/tool.py live" ] && [ "$(commands "$HB/.claude/settings.json")" = "bash mine.sh|bash new.sh|py -3 $HB/.claude/hooks/tool.py live" ]'
before=$(git -C "$WORK/remote.git" rev-parse main)
S "$HA" "$A" now > /dev/null
S "$HB" "$B" now > /dev/null
check "and then nothing moves any more" '[ "$(git -C "$WORK/remote.git" rev-parse main)" = "$before" ]'

# One that got shared earlier (by an engine without localCommands) reaches nobody.
edit "$A/settings.shared.json" '.hooks.Stop += [{hooks: [{type: "command", command: "py -3 __HOME__/.claude/hooks/tool.py live"}]}]'
git -C "$A" commit -qam leaked && git -C "$A" push -q origin HEAD:main
S "$HA" "$A" now > /dev/null
check "a leaked one is dropped from the shared settings" '! grep -q tool.py "$A/settings.shared.json"'
check "and from this computer's, whose own stays" '[ "$(grep -c "tool.py live" "$HA/.claude/settings.json")" = 1 ] && grep -q "python3 .*tool.py live" "$HA/.claude/settings.json"'

edit "$HA/.claude/settings.json" 'del(.statusLine) | .hooks.Stop |= map(select(.hooks[0].command | contains("tool.py") | not))'
edit "$HA/.claude/settings.json" '.statusLine = {type: "command", command: "bash line.sh"}'
S "$HA" "$A" now > /dev/null
S "$HB" "$B" now > /dev/null
check "uninstalled on one, it stays gone there and stays on the other" '! grep -q tool.py "$HA/.claude/settings.json" && grep -q "py -3 .*tool.py live" "$HB/.claude/settings.json"'

echo "$fails problem(s)"
exit $((fails > 0))
