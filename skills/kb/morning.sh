#!/bin/bash
# Run by the daily-sync skill after the morning sync: updates kb, curates every day not yet
# curated, up to a week back, links the notes that read alike, rebuilds the site, then hands the new
# notes to the sync.
set -u
if [ -f "$HOME/.claude/kb/kb.env" ]; then
  set -a
  . "$HOME/.claude/kb/kb.env"
  set +a
fi
STATE="$HOME/.claude/kb"
LOG="$STATE/curate.log"
mkdir -p "$STATE"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
updated=$([ -f "$HERE/update.sh" ] && bash "$HERE/update.sh" 2>/dev/null </dev/null)
[ -n "$updated" ] && printf '%s %s\n' "$(date '+%F %T')" "$updated" >>"$LOG"
[ "${KB_CURATE:-on}" = off ] && exit 0
kb_bin() {
  local candidate
  for candidate in "${KB_BIN:-}" "$HOME/.claude/kb/venv/bin/kb" "$HOME/.claude/kb/venv/Scripts/kb.exe"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] && { printf '%s' "$candidate"; return; }
  done
  command -v kb 2>/dev/null
}
KB=$(kb_bin)
[ -n "$KB" ] || exit 0

yesterday() {
  date -d "yesterday" +%F 2>/dev/null || date -v-1d +%F
}
day_before() {
  date -d "$1 -1 day" +%F 2>/dev/null || date -j -v-1d -f %F "$1" +%F
}

last=$(cat "$STATE/curated-until" 2>/dev/null)
end=$(yesterday)
days=()
day=$end
for _ in 1 2 3 4 5 6 7; do
  [ -n "$last" ] && [ ! "$day" \> "$last" ] && break
  # macOS's bash 3.2 calls an empty array unbound under set -u.
  days=("$day" ${days[@]+"${days[@]}"})
  day=$(day_before "$day")
done
for day in ${days[@]+"${days[@]}"}; do
  printf '%s curate %s\n' "$(date '+%F %T')" "$day" >>"$LOG"
  if "$KB" curate --day "$day" >>"$LOG" 2>&1; then
    printf '%s\n' "$day" >"$STATE/curated-until"
    rm -f "$STATE/curate-failed"
  else
    # Read by recall.sh, which tells the user at the next session start.
    printf '%s: %s\n' "$day" "$(tail -n 1 "$LOG")" >"$STATE/curate-failed"
    printf '%s curate %s failed\n' "$(date '+%F %T')" "$day" >>"$LOG"
    break
  fi
done
"$KB" index >>"$LOG" 2>&1
if [ "${KB_LINK:-on}" != off ]; then
  "$KB" link --apply >>"$LOG" 2>&1 && "$KB" index >>"$LOG" 2>&1
fi
"$KB" site >>"$LOG" 2>&1
[ -f "$HOME/.claude-sync/sync.sh" ] && bash "$HOME/.claude-sync/sync.sh" bg >/dev/null 2>&1
exit 0
