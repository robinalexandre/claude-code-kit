#!/bin/bash
# Run by the daily-sync skill at the later times of the day: the morning run once more when it did
# not curate yesterday (no network at that hour, say), and nothing at all when it did.
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
last=$(cat "$HOME/.claude/kb/curated-until" 2>/dev/null)
yesterday=$(date -d "yesterday" +%F 2>/dev/null || date -v-1d +%F)
[ -n "$last" ] && [ ! "$yesterday" \> "$last" ] && exit 0
exec bash "$HERE/morning.sh"
