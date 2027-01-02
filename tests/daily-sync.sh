#!/bin/bash
# Checks the daily sync at several times of the day, in a throwaway home with stand-ins for the
# system's schedulers: sync.sh daily runs every skill's morning.sh once a day and again.sh after
# that; kb's again.sh works only when the morning did not; schedule.sh writes and reads several
# times, for macOS and Linux, and its PowerShell for Windows. bash tests/daily-sync.sh
set -u
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fails=0
check() {
  if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}

export HOME="$T/home" SYNC_DIR="$T/home/.claude-sync"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset CLAUDE_CONFIG_DIR
git config --global user.email t@t && git config --global user.name t
S=$SYNC_DIR
mkdir -p "$HOME/.claude/skills/one" "$HOME/.claude/skills/two" "$HOME/dev" "$S/machines" "$S/claude"
cp "$KIT"/sync/*.sh "$KIT/sync/.gitignore" "$KIT/sync/.gitattributes" "$S/"
echo '{}' > "$HOME/.claude/settings.json"
echo '{"devDir": "~/dev"}' > "$S/machines/pc.json"
echo pc > "$S/.machine"
git init -q --bare "$T/remote.git"
git -C "$S" init -q -b main && git -C "$S" add -A && git -C "$S" commit -q -m first
git -C "$S" remote add origin "$T/remote.git" && git -C "$S" push -q -u origin main

echo "echo one-morning >> '$T/ran'" > "$HOME/.claude/skills/one/morning.sh"
echo "echo two-morning >> '$T/ran'" > "$HOME/.claude/skills/two/morning.sh"
echo "echo two-again >> '$T/ran'" > "$HOME/.claude/skills/two/again.sh"
ran() {
  : > "$T/ran"
  bash "$S/sync.sh" "$1" < /dev/null > /dev/null 2>&1
  sort "$T/ran" | tr '\n' ' '
}
check "daily: the first run of the day is the morning one" '[ "$(ran daily)" = "one-morning two-morning " ]'
check "daily: the next one only runs again.sh" '[ "$(ran daily)" = "two-again " ]'
check "morning: asked for, it runs in full" '[ "$(ran morning)" = "one-morning two-morning " ]'
echo 2020-01-01 > "$S/.state/morning-day"
check "daily: a new day starts over" '[ "$(ran daily)" = "one-morning two-morning " ]'

# kb: nothing once yesterday is curated, the morning's work when it is not.
yesterday=$(date -d "yesterday" +%F 2> /dev/null || date -v-1d +%F)
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$T/calls" > "$T/fake-kb" && chmod +x "$T/fake-kb"
mkdir -p "$HOME/.claude/kb"
again() { : > "$T/calls"; KB_UPDATE=off KB_BIN="$T/fake-kb" bash "$KIT/skills/kb/again.sh"; cat "$T/calls"; }
echo "$yesterday" > "$HOME/.claude/kb/curated-until"
check "kb again.sh: nothing when the morning worked" '[ -z "$(again)" ]'
echo 2020-01-01 > "$HOME/.claude/kb/curated-until"
check "kb again.sh: curates when it did not" '[[ "$(again)" == *"curate --day $yesterday"* ]]'

# schedule.sh, on each system.
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "$FAKE_OS"\n' > "$T/bin/uname"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/launchctl"
printf '#!/bin/sh\n[ "$1" = -l ] && { cat "%s" 2>/dev/null; exit 0; }\ncat > "%s.new" && mv "%s.new" "%s"\n' \
  "$T/cron" "$T/cron" "$T/cron" "$T/cron" > "$T/bin/crontab"
printf '#!/bin/sh\nfor last; do :; done\nprintf "%%s\\n" "$last" >> "%s"\n' "$T/ps" > "$T/bin/powershell.exe"
printf '#!/bin/sh\nfor last; do :; done\nprintf "%%s\\n" "$last"\n' > "$T/bin/cygpath"
chmod +x "$T/bin"/*
schedule() { FAKE_OS=$1 PATH="$T/bin:$PATH" bash "$KIT/skills/daily-sync/schedule.sh" "${@:2}" 2>&1; }
plist="$HOME/Library/LaunchAgents/com.claude-sync.morning.plist"

schedule Darwin on 21:00 07:30 14:00 > /dev/null
check "macOS: three times, in order" '[[ "$(schedule Darwin status)" == "on, every day at 07:30, 14:00, 21:00"* ]]'
check "macOS: they run sync.sh daily" 'grep -q "sync.sh\" daily</string>" "$plist"'
command -v plutil > /dev/null && check "macOS: a valid plist" 'plutil -lint -s "$plist"'
schedule Darwin on 08:05 > /dev/null
check "macOS: one time, as before" '[[ "$(schedule Darwin status)" == "on, every day at 08:05"* ]] && grep -q "sync.sh\" morning</string>" "$plist"'

echo '5 5 * * * other' > "$T/cron"
schedule Linux on 07:30 14:00 > /dev/null
check "Linux: two times, the user's own lines kept" '[[ "$(schedule Linux status)" == "on, every day at 07:30, 14:00"* ]] && grep -q "^5 5 .* other$" "$T/cron" && [ "$(grep -c "sync.sh\" daily" "$T/cron")" = 2 ]'
schedule Linux on 09:00 > /dev/null
check "Linux: set again, the old times go" '[ "$(grep -c "# claude-sync-morning$" "$T/cron")" = 1 ] && grep -q "^0 9 .* morning" "$T/cron"'
schedule Linux off > /dev/null
check "Linux: off removes them all" '[ "$(cat "$T/cron")" = "5 5 * * * other" ]'

schedule MINGW64_NT on 07:30 14:00 > /dev/null
check "Windows: one trigger for each time" "grep -qF \"@((New-ScheduledTaskTrigger -Daily -At '07:30'), (New-ScheduledTaskTrigger -Daily -At '14:00'))\" '$T/ps'"

check "a wrong time changes nothing" '! schedule Linux on 07:30 25:00 > /dev/null && [ "$(cat "$T/cron")" = "5 5 * * * other" ]'
grep -v '^  daily) ' "$S/sync.sh" > "$T/old" && cp "$T/old" "$S/sync.sh"
check "an older engine is told to update first" '[[ "$(schedule Linux on 07:30 14:00)" == *"too old"* ]] && [ "$(cat "$T/cron")" = "5 5 * * * other" ]'

echo "$fails failure(s)"
[ "$fails" -eq 0 ]
