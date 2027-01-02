#!/bin/bash
# Keeps the portable part of ~/.claude in sync with this git repo.
#   start    SessionStart hook: reports open handoffs and sync errors, then syncs in the background
#   bg       Stop / SessionEnd hook: syncs in the background; on Windows, says when syncs keep failing
#   now      syncs right away and says what happened
#   fresh    syncs and waits for it, unless a sync already succeeded today
#   morning  the scheduled daily run: syncs, then runs each ~/.claude/skills/*/morning.sh
#   daily    the same, scheduled at several times: the first of the day is morning, the others sync
#            and run each skill's again.sh (what the morning could not do)
#   poll     asks the remote whether main moved; syncs only when it did (panes call it every minute)
#   status   shows this machine's sync state
#   pause    stops every sync on this computer until resume (pause [why])
#   resume   lets the syncs run again
#   install  first run on a machine: backs up ~/.claude, then copies the repo's config into it
#   init     first run ever: copies this machine's config into an empty repo
#   crypt    encrypted folders (git-crypt): crypt status | on <folder>… | export <key file> | unlock <key file>
#   tidy     Syncthing's conflict copies: merges what is safe, lists the rest (tidy | list | keep <file> | take <copy>)
#   backup   syncthing mode: commits the folder as it is and pushes it, git being a backup only
#   stignore syncthing mode: writes .stignore, what Syncthing must leave on each computer
#   bridge   syncthing mode, on an always-on node: carries changes both ways between Syncthing and
#            the git remote, for the computers that can only use git
# machines/<name>.json "syncMode" picks how the files travel: "git" (default: a remote every
# computer pulls and pushes) or "syncthing" (Syncthing carries the folder; git keeps a local
# snapshot here, and one place may push it as a backup with sync.sh backup).
set -u

SYNC=${SYNC_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
STATE="$SYNC/.state"
# Git Bash on Windows sometimes fails to start a process ("add_item ... failed"), which stops a sync
# halfway or before it begins. There a failed sync is tried again, a background sync that never
# finishes is noticed, and the user hears of it in the session only when it keeps failing.
case "${OSTYPE:-}" in msys* | cygwin*) RETRIES=${SYNC_RETRIES:-2} ;; *) RETRIES=${SYNC_RETRIES:-0} ;; esac
RETRY_SEC=${SYNC_RETRY_SEC:-5}
PENDING_MIN=15
# Each run keeps its scratch files apart: two runs sharing one would write a file's content into
# another file.
TMP="$STATE/tmp/$$"
# The lock holds the pid of the run that owns it, which a run can keep long (Windows: a rebase that
# decrypts file by file, with its retries, lasts more than half an hour). It is taken over once that
# run is gone; past LOCK_MAX_MIN, also when its pid now runs something else than a sync (reused);
# past LOCK_HUNG_MIN in any case. A lock without a pid (from an older sync.sh) after 3 minutes.
# Taken over from a run still going, two syncs ran together and broke each other's rebase.
LOCK_MAX_MIN=30
LOCK_HUNG_MIN=240

lock_stale() {
  local pid cmd
  pid=$(cat "$STATE/lock/pid" 2> /dev/null)
  if [ -z "$pid" ]; then
    [ -n "$(find "$STATE/lock" -maxdepth 0 -mmin +3 2> /dev/null)" ]
    return
  fi
  kill -0 "$pid" 2> /dev/null || return 0
  [ -z "$(find "$STATE/lock" -maxdepth 0 -mmin +"$LOCK_HUNG_MIN" 2> /dev/null)" ] || return 0
  [ -n "$(find "$STATE/lock" -maxdepth 0 -mmin +"$LOCK_MAX_MIN" 2> /dev/null)" ] || return 1
  if [ -r "/proc/$pid/cmdline" ]; then
    cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline")
  else
    cmd=$(ps -p "$pid" -o command= 2> /dev/null)
  fi
  [ -n "$cmd" ] && [[ $cmd != *sync.sh* ]] && [[ $cmd != *.state/run-*.sh* ]]
}

spawn() {
  mkdir -p "$STATE"
  [ "$RETRIES" -eq 0 ] || [ -f "$STATE/pending" ] || : > "$STATE/pending"
  (nohup bash "$SYNC/sync.sh" run "${1:-}" >> "$STATE/log" 2>&1 < /dev/null &)
}

# tell: prints a Stop hook's systemMessage, once per problem, when the last sync failed every try
# or no background sync has finished for PENDING_MIN minutes.
tell() {
  local key msg
  [ "$RETRIES" -gt 0 ] || return 0
  if [ -f "$STATE/error" ]; then
    key=$(cat "$STATE/error")
    msg="failed $((RETRIES + 1)) times in a row: $key"
  elif [ -f "$STATE/pending" ] && [ -n "$(find "$STATE/pending" -mmin +"$PENDING_MIN" 2> /dev/null)" ] &&
    { [ ! -d "$STATE/lock" ] || lock_stale; }; then
    key=pending
    msg="has not finished a background sync for $PENDING_MIN minutes (Git Bash may have failed to start it); it keeps trying, see bash ~/.claude-sync/sync.sh status"
  else
    rm -f "$STATE/told"
    return 0
  fi
  [ "$(cat "$STATE/told" 2> /dev/null)" = "$key" ] && return 0
  printf '%s\n' "$key" > "$STATE/told"
  msg=$(printf '%s' "⚠️ Claude config sync $msg" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\t' '  ')
  printf '{"systemMessage": "%s"}\n' "$msg"
}

# sync_mode: this computer's syncMode, read without jq: the poll runs before any setup.
sync_mode() {
  local m mode
  m=$(tr -d '[:space:]' < "$SYNC/.machine" 2> /dev/null)
  mode=$(grep -o '"syncMode"[[:space:]]*:[[:space:]]*"[a-z]*"' "$SYNC/machines/$m.json" 2> /dev/null | sed 's/.*"\([a-z]*\)"$/\1/')
  echo "${mode:-git}"
}
# poll_head: what a poll answers, origin/main in git mode, the local snapshot in syncthing mode.
poll_head() {
  if [ "$(sync_mode)" = syncthing ]; then
    git -C "$SYNC" rev-parse -q --verify HEAD 2> /dev/null
  else
    git -C "$SYNC" rev-parse -q --verify refs/remotes/origin/main 2> /dev/null
  fi
}

# A paused computer neither pulls nor pushes until `resume`; SYNC_FORCE=1 runs one sync anyway.
case "${1:-}" in
  pause)
    mkdir -p "$STATE"
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M')" "${2:-}" > "$STATE/paused"
    echo "sync paused on this computer: bash ~/.claude-sync/sync.sh resume to start again"
    exit 0
    ;;
  resume)
    rm -f "$STATE/paused"
    echo "sync resumed on this computer"
    exit 0
    ;;
  bg | start | poll | fresh | morning | daily | run | now | install | backup | bridge)
    if [ -f "$STATE/paused" ] && [ -z "${SYNC_FORCE:-}" ]; then
      case "$1" in
        poll) echo "head $(poll_head)" ;;
        start | now) echo "Claude config sync is paused on this computer since $(cat "$STATE/paused") (bash ~/.claude-sync/sync.sh resume)" ;;
      esac
      exit 0
    fi
    ;;
esac

case "${1:-}" in
  bg)
    # Runs after every reply, so it hands off before any setup.
    input=""
    [ -t 0 ] || input=$(cat)
    # Only a Stop hook's message reaches the user; at SessionEnd it would be lost.
    [[ $input =~ \"hook_event_name\"[[:space:]]*:[[:space:]]*\"Stop\" ]] && tell
    spawn
    exit 0
    ;;
  fresh)
    [ "$(cat "$STATE/fresh-day" 2> /dev/null)" = "$(date +%Y-%m-%d)" ] && exit 0
    ;;
  poll)
    # One light request before any setup, one check per POLL_EVERY_SEC for the whole computer
    # (every open session asks): a sync runs only when another computer pushed, and pulls without
    # the forced scans. Each caller gets `head <commit>` so it notices a pull another session made.
    POLL_EVERY_SEC=50
    mkdir -p "$STATE"
    now=$(date +%s)
    last=$(cat "$STATE/poll-at" 2> /dev/null)
    known=$(poll_head)
    if [ $((now - ${last:-0})) -lt "$POLL_EVERY_SEC" ]; then
      echo "head $known"
      exit 0
    fi
    echo "$now" > "$STATE/poll-at"
    # Syncthing writes the other computers' changes straight into the folder: a sync runs when the
    # folder differs from the last snapshot, and the snapshot it commits is the new head.
    if [ "$(sync_mode)" = syncthing ]; then
      if [ -n "$(git -C "$SYNC" status --porcelain 2> /dev/null | head -1)" ]; then
        echo "files came in: syncing"
        bash "$SYNC/sync.sh" run pull
      fi
      echo "head $(poll_head)"
      exit 0
    fi
    remote=$(GIT_TERMINAL_PROMPT=0 GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=10 \
      git -C "$SYNC" ls-remote origin refs/heads/main 2> /dev/null | cut -f1)
    if [ -z "$remote" ] || [ "$remote" = "$known" ]; then
      echo "head $known"
      exit 0
    fi
    echo "main moved: syncing"
    bash "$SYNC/sync.sh" run pull
    echo "head $(git -C "$SYNC" rev-parse -q --verify refs/remotes/origin/main 2> /dev/null)"
    exit 0
    ;;
esac
case "${1:-}" in
  # A pull can rewrite sync.sh while bash is still reading it, so the commands
  # that pull run from a private copy.
  run | now | install | fresh | morning | daily | backup | bridge)
    if [ -z "${SYNC_DIR:-}" ]; then
      mkdir -p "$SYNC/.state"
      find "$SYNC/.state" -maxdepth 1 -name 'run-*.sh' -mmin +60 -exec rm -f {} + 2> /dev/null
      cp "$SYNC/sync.sh" "$SYNC/.state/run-$$.sh" && SYNC_DIR=$SYNC exec bash "$SYNC/.state/run-$$.sh" "$@"
    fi
    case "${BASH_SOURCE[0]}" in */.state/run-*.sh) rm -f "${BASH_SOURCE[0]}" 2> /dev/null ;; esac
    ;;
esac

CLAUDE="$HOME/.claude"
CLAUDE_JSON="$HOME/.claude.json"
PATHS="CLAUDE.md statusline-command.sh keybindings.json reminders.json hooks mods skills agents commands output-styles"
AGENT_FILES="CLAUDE.md CLAUDE.local.md AGENTS.md .mcp.json"
MAX_FILE_KB=1024
PRUNE=(-name node_modules -o -name .build -o -name DerivedData -o -name Pods -o -name .venv -o -name vendor -o -name dist -o -name build)
FETCH_EVERY_MIN=2
SCAN_EVERY_MIN=2
NET_TIMEOUT=20
MAX_DELETES=10
MCP_RETRY_MIN=60
SECRET_RE='sk-ant-[A-Za-z0-9_-]{20,}|xkeysib-[A-Za-z0-9-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----'
# A quick case-insensitive search that finds at least everything redact_str and
# redact_keys would replace, so files without a match skip jq.
BROAD_RE='-----begin [a-z ]*private key|sk-ant-|xkeysib-|gh[pousr]_|github_pat_|akia[0-9a-z]{16}|eyj[a-z0-9_-]{10,}\.|(sk|pk|rk)_(live|test)_|xox[abprs]-|aiza|://[^/[:space:]:@]+:[^@[:space:]/]+@|authorization *:|(bearer|basic|token) +[a-z0-9._~+/=-]{8}|sshpass +-p|(password|passwd|pass|pwd|passphrase|token|secret|api[_-]?key|apikey|access[_-]?key|private[_-]?key|client[_-]?secret|credentials?)"? *[=:]|"[^"]*(key|token|secret|pass|pwd|auth|cred|cookie|session|private)[^"]*" *:'
export GIT_TERMINAL_PROMPT=0
. "$SYNC/jq.sh"

case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*)
    PATH="/usr/bin:$PATH"
    HOME_FWD=$(cygpath -m "$HOME")
    native_path() { cygpath -w "$1"; }
    unix_path() { cygpath -u "$1"; }
    # Claude Code keys ~/.claude.json projects by folder; match its spelling of this one.
    project_key() {
      local m
      m=$(cygpath -m "$1")
      claude_json | jq -r --arg m "$m" \
        '[(.projects // {}) | keys[] | select(ascii_downcase | gsub("\\\\"; "/") == ($m | ascii_downcase))][0] // $m'
    }
    ;;
  *)
    # Hooks and launchd start with a bare PATH that misses Homebrew, where git-crypt lives,
    # and ~/.local/bin, where claude lives (the morning curation needs it).
    for d in /opt/homebrew/bin /usr/local/bin /home/linuxbrew/.linuxbrew/bin "$HOME/.local/bin"; do
      if [ -d "$d" ]; then case ":$PATH:" in *":$d:"*) ;; *) PATH="$PATH:$d" ;; esac; fi
    done
    HOME_FWD=$HOME
    native_path() { printf '%s' "$1"; }
    unix_path() { printf '%s' "$1"; }
    project_key() { (cd "$1" && pwd -P); }
    ;;
esac

cd "$SYNC" || exit 1
mkdir -p "$STATE"
MACHINE=$(tr -d '[:space:]' < .machine 2>/dev/null)
if [ -z "$MACHINE" ] || [ ! -f "machines/$MACHINE.json" ]; then
  echo "sync: unknown machine; run install.sh first" >&2
  exit 1
fi
MCONF="machines/$MACHINE.json"
SYNC_MODE=$(jq -r '.syncMode // "git"' "$MCONF")
case "$SYNC_MODE" in
  git | syncthing) ;;
  *)
    echo "sync: syncMode in $MCONF is \"$SYNC_MODE\"; it takes git or syncthing" >&2
    exit 1
    ;;
esac
EXCLUDES=$(jq -r '.exclude[]?' "$MCONF")
MCP_EXCLUDE=$(jq -c '.mcpExclude // []' "$MCONF")
LOCAL_COMMANDS=$(jq -c '[.localCommands[]? | strings | select(. != "")]' sync.json 2> /dev/null)
LOCAL_COMMANDS=${LOCAL_COMMANDS:-[]}
DEV_DIR=$(jq -r '.devDir // "~/dev"' "$MCONF")
DEV_DIR=${DEV_DIR/#\~/$HOME}
# memory_dir DIR: where Claude Code keeps the memory of sessions started in DIR.
memory_dir() { printf '%s/projects/%s/memory' "$CLAUDE" "$(native_path "$1" | sed 's/[^A-Za-z0-9]/-/g')"; }
MEMORY=$(memory_dir "$DEV_DIR")
CHANGED=0
MCP_FAILED=""
KEPT=""

# Settings are stored with __HOME__ in place of the home folder, split into
# settings.shared.json and the machine's "settings" overlay.
# merge: overlay wins on scalars, arrays are unioned. unmerge undoes it, keeping
# the shared values the overlay hides.
# Secrets are stored as __SECRET__: redact for MCP servers, redact_any for repo
# and folder JSON files. fill and fill_any put this machine's own values back.
JQ_LIB='
def at($k): if type == "object" then .[$k] else null end;
def container: type == "object" or type == "array";
def merge($o):
  if type == "object" and ($o | type) == "object" then
    reduce ($o | keys_unsorted[]) as $k (.; .[$k] = (if has($k) then .[$k] | merge($o[$k]) else $o[$k] end))
  elif type == "array" and ($o | type) == "array" then . + ($o - .)
  else $o end;
def unmerge($o; $old):
  if type == "object" and ($o | type) == "object" then
    . as $cur
    | reduce keys_unsorted[] as $k ({};
        $cur[$k] as $v | ($o | at($k)) as $ov | ($old | at($k)) as $pv
        | if ($o | has($k)) | not then .[$k] = $v
          elif ($v | type) == ($ov | type) and ($v | container) then
            ($v | unmerge($ov; $pv)) as $nv
            | if ($nv | length) == 0 and $pv == null then . else .[$k] = $nv end
          elif $pv != null then .[$k] = $pv
          else . end)
  elif type == "array" and ($o | type) == "array" then
    map(. as $x | select((any($o[]; . == $x) | not) or ($old | type == "array" and any(.[]; . == $x))))
  else . end;
# sync.json "localCommands": a hook or a status line whose command contains one of these belongs to
# a tool that installs it on each computer by itself. drop_local leaves it out of what is shared
# (the status line the others share stays), keep_local puts back the ones this computer has.
def is_local($l): type == "string" and (. as $s | any($l[]; . as $p | $s | contains($p)));
def pick_hooks(f):
  if (.hooks | type) == "object" then
    .hooks |= (map_values(if type == "array" then
        map(if (at("hooks") | type) == "array" then .hooks |= map(select(f)) else . end | select(at("hooks") != []))
      else . end) | with_entries(select(.value != [])))
  else . end;
def drop_local($l; $old):
  if $l == [] then . else
    pick_hooks(at("command") | is_local($l) | not)
    | if (at("statusLine") | at("command") | is_local($l)) then
        ($old | at("statusLine")) as $s | if $s == null then del(.statusLine) else .statusLine = $s end
      else . end
  end;
def keep_local($l; $loc):
  if $l == [] or ($loc | type) != "object" then . else
    reduce ($loc | pick_hooks(at("command") | is_local($l)) | .hooks // {} | to_entries[]) as $e (.;
      .hooks[$e.key] = ((.hooks[$e.key] // []) | . + ($e.value - .)))
    | if ($loc | at("statusLine") | at("command") | is_local($l)) then .statusLine = $loc.statusLine else . end
  end;
def render($h): walk(if type == "string" then split("__HOME__") | join($h) else . end);
def unrender($h): walk(if type == "string" then split($h) | join("__HOME__") else . end);
def secret_name: test("key|token|secret|pass|pwd|auth|cred|cookie|session|private"; "i");
# Masking fails closed: a value after a secret-looking name is replaced unless
# it is plainly not one — a reference ($VAR, <x>, {{x}}, %x%), a function call,
# a type annotation (_TOKEN: list[str] = [], secret: str = ""), an ENV_VAR_NAME,
# a shell default (${X_TOKEN:-}), a YAML/HTTP keyword or a type name (token: str),
# the variable named after the setting (self.token = token), a bracket that opens
# a literal on the next lines (secret = {), a quoted regular expression ("((?:",
# "[^") or an f-string field ({error}). A line that only unpacks a snake_case
# variable into names (separator, count, secret = columns) skips this rule only;
# known token formats, URL passwords and Authorization values are masked anywhere.
# A string prefix (r"", b"", f"") is kept and the content of the string is the value.
# The name may end an identifier after `_` or a camelCase hump (db_password,
# accessToken), never mid-word.
def ref_end: "(?=[\\s\"\\x27&),;`]|$)";
def ref: "(?:\\$|<[^>\\n\"\\x27&|;]{1,60}>" + ref_end + "|\\{\\{|%\\w+%|\\.\\.\\." + ref_end + ")";
def not_value: "(?!" + ref + ")(?!-?\\})(?![A-Za-z_][A-Za-z0-9_.]*[(\\[])(?![A-Za-z_][A-Za-z0-9_.]* +=(?!=))(?![A-Z][A-Z0-9]*_[A-Z0-9_]*(?![A-Za-z0-9]))(?!(?i:write|read|none|no-check|true|false|null|required|optional|str|bytes|int|float|bool|string|number|boolean|any)(?![^\\s\"\\x27`,;)]))(?!(?i:\\k<n>)" + ref_end + ")(?![\\[({] *$)(?!(?<=[\"\\x27])(?:\\((?:\\?|\\()|\\[\\^))(?!\\{[A-Za-z_][A-Za-z0-9_.]*\\}" + ref_end + ")";
def redact_strong:
  gsub("sk-ant-[A-Za-z0-9_-]{20,}|xkeysib-[A-Za-z0-9-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]+|(sk|pk|rk)_(live|test)_[A-Za-z0-9]{16,}|xox[abprs]-[A-Za-z0-9-]{10,}|AIza[A-Za-z0-9_-]{30,}"; "__SECRET__")
  | gsub("(?<p>[A-Za-z][A-Za-z0-9+.-]*://[^/\\s:@]+:)(?!\\$\\{?\\w+\\}?@|<[^>]+>@|\\{\\{)[^@\\s/]+@"; "\(.p)__SECRET__@")
  | gsub("(?<p>(?i:authorization) *: *(?:(?i:bearer|basic|token|digest) +)?)(?!" + ref + ")[A-Za-z0-9._~+/=-]{8,}"; "\(.p)__SECRET__")
  | gsub("(?<p>(?<![A-Za-z0-9_])(Bearer|Basic|Token) +)(?!" + ref + ")(?![a-z]{1,20}(?![A-Za-z0-9._~+/=-]))[A-Za-z0-9._~+/=-]{8,}"; "\(.p)__SECRET__")
  | gsub("(?<p>sshpass +-p *[\"\\x27]?)(?!\\$)[^\\s\"\\x27]+"; "\(.p)__SECRET__");
def redact_str:
  redact_strong
  | gsub("(?<p>(?:(?<![A-Za-z0-9])|(?<=[a-z])(?=[A-Z]))(?<n>(?i:password|passwd|pass|pwd|passphrase|token|secret|api[_-]?key|apikey|access[_-]?key|private[_-]?key|client[_-]?secret|credentials?))[\"\\x27]? *[=:] *(?>(?:[rbfuRBFU]{1,2}(?=[\"\\x27]))?[\"\\x27]?))" + not_value + "[^\\s&\"\\x27`),;]+"; "\(.p)__SECRET__");
# Values of secret-looking keys, except references like $VAR, <placeholder>, {{x}}.
def redact_keys:
  walk(if type == "object" then
    with_entries(if (.key | secret_name) and (.value | type) == "string" and .value != "" and (.value | test("^[$<{%]") | not)
      then .value = "__SECRET__" else . end)
  else . end);
def redact_args:
  . as $a
  | [range(length) as $i | $a[$i]
     | if type != "string" then .
       elif test("^--?[A-Za-z0-9_-]+=") and (sub("=.*"; "") | secret_name) then sub("=.*"; "=__SECRET__")
       elif $i > 0 and ($a[$i - 1] | type == "string" and test("^--?[A-Za-z0-9_-]+$") and secret_name) then "__SECRET__"
       else . end];
def redact:
  (if (.headers | type) == "object" then .headers |= map_values("__SECRET__") else . end)
  | (if (.env | type) == "object" then .env |= with_entries(if .key | secret_name then .value = "__SECRET__" else . end) else . end)
  | (if (.url | type) == "string" then .url |= gsub("(?<p>[?&][^=&#]*(key|token|secret|auth|sig|pass)[^=&#]*=)[^&#]*"; "\(.p)__SECRET__"; "i") else . end)
  | (if (.args | type) == "array" then .args |= redact_args else . end)
  | redact_keys
  | walk(if type == "string" then redact_str else . end);
def origin: (capture("^(?<o>[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*)") | .o) // .;
def fill($loc):
  if ($loc | type) != "object" then .
  elif .command != $loc.command or ((.url // "") | origin) != (($loc.url // "") | origin) then .
  else ($loc | redact) as $r
    | reduce paths(type == "string" and contains("__SECRET__")) as $p (.;
        if (try ($r | getpath($p)) catch null) == getpath($p) then setpath($p; $loc | getpath($p)) else . end)
  end;
def redact_settings: redact_keys | walk(if type == "string" then redact_str else . end);
def fill_settings($loc):
  if ($loc | type) != "object" then .
  else ($loc | redact_settings) as $r
    | ([$loc | .. | strings | {key: redact_str, value: .} | select(.key != .value and .key != "__SECRET__")] | from_entries) as $m
    | reduce paths(. == "__SECRET__") as $p (.;
        if (try ($r | getpath($p)) catch null) == "__SECRET__" then setpath($p; $loc | getpath($p)) else . end)
    | walk(if type == "string" and contains("__SECRET__") and . != "__SECRET__" then ($m[.] // .) else . end)
  end;
def redact_any:
  redact_settings
  | if (.mcpServers | type) == "object" then .mcpServers |= map_values(if type == "object" then redact else . end) else . end;
def fill_any($loc):
  (if (.mcpServers | type) == "object" then .mcpServers |= with_entries(.key as $k | .value |= fill($loc | at("mcpServers") | at($k))) else . end)
  | fill_settings($loc);
def redact_line: if test("^\\s*[A-Za-z_][A-Za-z0-9_]*(?:, *[A-Za-z_][A-Za-z0-9_]*)+ *= *(?![a-z0-9_.]*[0-9]{3})[a-z_][a-z0-9_.]*\\s*$") then redact_strong else redact_str end;
def text_redact: split("\n") | map(redact_line) | join("\n");
def secret_lines: split("\n") | map(select(redact_line != .));
# Puts back each line whose redaction matches a line of $loc, in order when
# several lines of $loc redact the same way. Fails rather than drop a line of
# $loc that holds a secret while a placeholder is left unfilled: the other
# computer edited around that secret. With none left, it removed the line.
def text_fill($loc):
  ($loc | secret_lines) as $ll
  | (reduce ($ll[] | {key: redact_line, value: .}) as $e ({}; .[$e.key] += [$e.value])) as $m
  | (reduce (split("\n")[]) as $l ({out: [], used: {}};
      if ($l | contains("__SECRET__")) and $m[$l] != null then
        (.used[$l] // 0) as $i
        | .out += [$m[$l][$i] // $m[$l][-1]]
        | .used[$l] = $i + 1
      else .out += [$l] end)
    | .out) as $out
  | if any($ll[]; . as $s | $out | index([$s]) == null) and any($out[]; contains("__SECRET__"))
    then error("a secret line would be lost")
    else $out | join("\n") end;
def servers($p): (if $p == "" then .mcpServers else ((.projects // {})[$p] // {}).mcpServers end) // {};
def without($names): with_entries(select(.key as $k | any($names[]; . == $k) | not));
def only($obj): with_entries(select(.key as $k | $obj | has($k)));
'

log() { printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$MACHINE" "$*" >> "$STATE/log"; }
say() { [ -n "${VERBOSE:-}" ] && echo "$*"; log "$*"; return 0; }
fail() {
  printf '%s\n' "$*" > "$STATE/error"
  log "error: $*"
  [ -n "${VERBOSE:-}" ] && echo "sync failed: $*" >&2
  return 1
}
warn() {
  printf '%s\n' "$*" > "$STATE/warn"
  log "warning: $*"
  [ -n "${VERBOSE:-}" ] && echo "warning: $*" >&2
  return 0
}

claude_json() { if [ -f "$CLAUDE_JSON" ]; then cat "$CLAUDE_JSON"; else echo '{}'; fi; }

ignored() {
  local p
  case "$1" in
    skills/synced | skills/synced/* | */.claude-plugin/types/* | *node_modules/* | .DS_Store | */.DS_Store | *.bak | *.backup.* | *.tmp | *.sync-conflict-*) return 0 ;;
  esac
  for p in $EXCLUDES; do
    case "$1" in "$p" | "$p"/*) return 0 ;; esac
  done
  return 1
}

# files_in ROOT "PATHS": synced files under ROOT, relative and sorted.
files_in() {
  local f
  [ -d "$1" ] || return 0
  (
    cd "$1" || exit 0
    for f in $2; do
      [ -e "$f" ] && find "$f" -type f
    done
  ) | while IFS= read -r f; do
    f=${f#./}
    ignored "$f" || printf '%s\n' "$f"
  done | LC_ALL=C sort
}

# hash_list DIR FILE...: "hash<TAB>file" for each FILE under DIR, from one git run per few hundred
# files.
hash_list() {
  local dir=$1
  shift
  [ $# -gt 0 ] || return 0
  paste <(cd "$dir" && printf '%s\0' "$@" | xargs -0 git hash-object --no-filters -- | tr -d '\r') <(printf '%s\n' "$@")
}

# changed_files SRC DST LIST: the files of LIST (one per line) whose bytes differ between SRC and
# DST, or missing from DST, in LIST's order. One cmp per file was a process per synced file, which
# made a sync last minutes on a slow Windows computer.
changed_files() {
  local src=$1 dst=$2 f
  local -a all=() there=()
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    all+=("$f")
    [ -f "$dst/$f" ] && there+=("$f")
  done <<< "$3"
  [ ${#all[@]} -gt 0 ] || return 0
  awk -F'\t' 'FILENAME == ARGV[1] { d[$2] = $1; next } !($2 in d) || d[$2] != $1 { print $2 }' \
    <(hash_list "$dst" ${there[@]+"${there[@]}"}) <(hash_list "$src" "${all[@]}")
}

# mirror capture|apply SRC DST "PATHS" [MAX_DELETES]: makes the synced files
# under DST match SRC. Capturing replaces secrets (view); applying puts this
# machine's own values back (write_local).
mirror() {
  local mode=$1 src=$2 dst=$3 want have gone f count rc special cipher="" todo busy=""
  [ "$mode" = capture ] && crypt_folders | grep -qxF -- "$dst" && cipher=1
  want=$(files_in "$src" "$4")
  have=$(files_in "$dst" "$4")
  gone=$(LC_ALL=C comm -13 <(printf '%s\n' "$want") <(printf '%s\n' "$have") | grep -v '^$')
  if [ "$mode" = capture ] && [ "$SYNC_MODE" = syncthing ]; then
    # Syncthing may have written a file of DST since this run committed the folder: that is another
    # computer's change, left for the next run to apply rather than overwritten or deleted here.
    busy=$(git -c core.quotepath=off status --porcelain -uall -- "$dst" | cut -c4- | sed "s#^$dst/##")
    gone=$(printf '%s\n' "$gone" | BUSY=$busy KNOWN=$(git -c core.quotepath=off ls-tree -r --name-only HEAD -- "$dst" | sed "s#^$dst/##") awk '
      BEGIN { n = split(ENVIRON["BUSY"], b, "\n"); for (i = 1; i <= n; i++) busy[b[i]] = 1
        n = split(ENVIRON["KNOWN"], k, "\n"); for (i = 1; i <= n; i++) known[k[i]] = 1 }
      $0 != "" && !($0 in busy) && ($0 in known)')
  fi
  count=$(printf '%s' "$gone" | grep -c .)
  if [ "$count" -gt "${5:-$MAX_DELETES}" ]; then
    fail "refusing to delete $count files in $dst at once; run: bash ~/.claude-sync/sync.sh now"
    return 1
  fi
  # The few files that may hold a secret, found with one search. Nothing to search when SRC has
  # none of the files, which may not even exist yet (a second computer's first memory).
  if [ -z "$want" ]; then
    special=""
  elif [ "$mode" = capture ]; then
    special=$(cd "$src" && printf '%s\n' "$want" | grep . | tr '\n' '\0' | LC_ALL=C xargs -0 grep -laiE -e "$BROAD_RE" -- 2> /dev/null)
  else
    special=$(cd "$src" && printf '%s\n' "$want" | grep . | tr '\n' '\0' | xargs -0 grep -l __SECRET__ -- 2> /dev/null)
  fi
  # Only the files that may hold a secret and those whose bytes differ need a look: an unchanged
  # file was skipped by cmp further down anyway.
  todo=$(printf '%s\n' "$want" | SPECIAL=$special BUSY=${busy:-} CHANGED_FILES=$(changed_files "$src" "$dst" "$want") awk '
    BEGIN { n = split(ENVIRON["SPECIAL"], s, "\n"); for (i = 1; i <= n; i++) keep[s[i]] = 1
      n = split(ENVIRON["CHANGED_FILES"], c, "\n"); for (i = 1; i <= n; i++) keep[c[i]] = 1
      n = split(ENVIRON["BUSY"], b, "\n"); for (i = 1; i <= n; i++) busy[b[i]] = 1 }
    $0 != "" && ($0 in keep) && !($0 in busy)')
  special=$'\n'$special$'\n'
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ -n "$cipher" ] && is_cipher "$src/$f" && continue
    if [[ $special == *$'\n'"$f"$'\n'* ]]; then
      if [ "$mode" = capture ]; then
        view "$src/$f"
        rc=$?
        if [ "$rc" -eq 2 ]; then
          [ -f "$STATE/kept/$dst/$f" ] || log "kept $src/$f on this machine: it may hold a secret that can't be replaced"
          mkdir -p "$(dirname "$STATE/kept/$dst/$f")" && touch "$STATE/kept/$dst/$f"
          continue
        fi
        rm -f "$STATE/kept/$dst/$f"
        [ "$rc" -eq 0 ] || {
          fail "could not read $src/$f"
          return 1
        }
        if grep -q __SECRET__ "$TMP/view"; then
          cmp -s "$TMP/view" "$dst/$f" && continue
          mkdir -p "$(dirname "$dst/$f")" && cp "$TMP/view" "$dst/$f" && CHANGED=$((CHANGED + 1))
          continue
        fi
      else
        write_local "$src/$f" "$dst/$f"
        rc=$?
        [ "$rc" -eq 3 ] && KEPT="$KEPT $dst/$f"
        [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || return 1
        continue
      fi
    fi
    cmp -s "$src/$f" "$dst/$f" && continue
    # The same JSON written another way: pushing it would undo the other computer's form.
    [ "$mode" = capture ] && [ -f "$dst/$f" ] && is_json "$src/$f" && is_json "$dst/$f" &&
      [ "$(jq -S . "$src/$f")" = "$(jq -S . "$dst/$f")" ] && continue
    mkdir -p "$(dirname "$dst/$f")" && cp -p "$src/$f" "$dst/$f" && CHANGED=$((CHANGED + 1))
  done <<< "$todo"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rm -f "$dst/$f" && CHANGED=$((CHANGED + 1))
    (cd "$dst" && rmdir -p "$(dirname "$f")" 2> /dev/null)
  done <<< "$gone"
  return 0
}

# replace_json TARGET NEW: moves NEW over TARGET unless they hold the same JSON.
replace_json() {
  if [ -f "$1" ] && [ "$(jq -S . "$1" 2> /dev/null)" = "$(jq -S . "$2")" ]; then
    rm -f "$2"
  else
    cp "$2" "$1" && rm -f "$2" && CHANGED=$((CHANGED + 1))
  fi
}

# settings_view OLD: ~/.claude/settings.json as it would be shared, OLD being the shared file it
# would replace.
settings_view() {
  jq --arg h "$HOME_FWD" --argjson l "$LOCAL_COMMANDS" --slurpfile m "$MCONF" --slurpfile old "$1" \
    "$JQ_LIB del(.env.CLAUDE_DEV_ROOT) | if .env == {} then del(.env) else . end | unrender(\$h) | drop_local(\$l; \$old[0]) | unmerge(\$m[0].settings // {}; \$old[0]) | redact_settings" \
    "$CLAUDE/settings.json"
}

capture_settings() {
  [ -f "$CLAUDE/settings.json" ] || return 0
  [ -f settings.shared.json ] || echo '{}' > settings.shared.json
  settings_view settings.shared.json > "$TMP/shared.json" || {
    fail "~/.claude/settings.json is not valid JSON"
    return 1
  }
  replace_json settings.shared.json "$TMP/shared.json"
}

apply_settings() {
  local loc=/dev/null
  jq empty "$CLAUDE/settings.json" > /dev/null 2>&1 && loc="$CLAUDE/settings.json"
  jq -n --arg h "$HOME_FWD" --arg dev "$DEV_DIR" --argjson l "$LOCAL_COMMANDS" --slurpfile s settings.shared.json --slurpfile m "$MCONF" --slurpfile loc "$loc" \
    "$JQ_LIB \$s[0] | merge(\$m[0].settings // {}) | fill_any(\$loc[0] | unrender(\$h)) | drop_local(\$l; null) | keep_local(\$l; \$loc[0] | unrender(\$h)) | render(\$h) | .env.CLAUDE_DEV_ROOT = \$dev" \
    > "$TMP/settings.json" || {
    fail "could not build settings.json"
    return 1
  }
  mkdir -p "$CLAUDE"
  replace_json "$CLAUDE/settings.json" "$TMP/settings.json"
}

# MCP servers. Those for all projects are in mcp/, a project's own ones in
# repos/<id>/mcp/, one file per server so two machines changing different
# servers never conflict. A seen file holds the servers as last synced here, so
# a server missing on one side reads as a deletion only if it was there before.

# local_mcp [PROJECT_KEY]: this machine's servers, redacted, as they would be shared.
local_mcp() {
  claude_json | jq --arg h "$HOME_FWD" --argjson x "$MCP_EXCLUDE" --arg p "${1:-}" \
    "$JQ_LIB servers(\$p) | with_entries(select(.key | test(\"^[A-Za-z0-9._-]+\$\"))) | unrender(\$h) | map_values(redact) | without(\$x)"
}

# shared_mcp DIR: the servers stored in DIR, as one JSON object.
shared_mcp() {
  if ls "$1"/*.json > /dev/null 2>&1; then
    jq -n 'reduce inputs as $s ({}; .[input_filename | sub("^.*/"; "") | sub("\\.json$"; "")] = $s)' "$1"/*.json
  else
    echo '{}'
  fi
}

# write_mcp MAP DIR: makes DIR hold exactly the servers in the JSON file MAP.
write_mcp() {
  local name f
  [ -d "$2" ] || [ "$(jq length "$1")" -gt 0 ] || return 0
  mkdir -p "$2"
  for name in $(jq -r 'keys[]' "$1"); do
    jq --arg k "$name" '.[$k]' "$1" > "$TMP/server.json" && replace_json "$2/$name.json" "$TMP/server.json"
  done
  for f in "$2"/*.json; do
    [ -f "$f" ] || continue
    name=${f##*/}
    jq -e --arg k "${name%.json}" 'has($k)' "$1" > /dev/null || { rm -f "$f" && CHANGED=$((CHANGED + 1)); }
  done
  rmdir -p "$2" 2> /dev/null
  return 0
}

# capture_mcp DIR SEEN [PROJECT_KEY]
capture_mcp() {
  local dir=$1 seen=$2
  [ -f "$CLAUDE_JSON" ] || return 0
  [ -f "$seen" ] || { mkdir -p "$(dirname "$seen")" && echo '{}' > "$seen"; }
  local_mcp "${3:-}" > "$TMP/mcp-local.json" || {
    fail "~/.claude.json is not valid JSON"
    return 1
  }
  shared_mcp "$dir" > "$TMP/mcp-old.json" &&
    jq -n --slurpfile cur "$TMP/mcp-local.json" --slurpfile old "$TMP/mcp-old.json" --slurpfile seen "$seen" '
      $cur[0] as $c | $seen[0] as $s
      | reduce ($c | keys_unsorted[]) as $k ($old[0]; if $s[$k] != $c[$k] then .[$k] = $c[$k] else . end)
      | reduce ($s | keys_unsorted[]) as $k (.; if $c | has($k) then . else del(.[$k]) end)' \
      > "$TMP/mcp-new.json" || {
    fail "could not read the synced MCP servers in ~/.claude-sync/$dir"
    return 1
  }
  write_mcp "$TMP/mcp-new.json" "$dir"
  mv "$TMP/mcp-local.json" "$seen"
}

# Git Bash would rewrite /paths inside the JSON argument without MSYS2_ARG_CONV_EXCL.
mcp_cli() {
  timed 60 env -u CLAUDECODE MSYS2_ARG_CONV_EXCL='*' claude mcp "$@" >> "$STATE/log" 2>&1 < /dev/null
}

# A failed claude CLI call is retried after MCP_RETRY_MIN, or at once when
# something new came in or the run was asked for.
mcp_due() {
  [ -n "${MCP_NOW:-}" ] || [ ! -f "$STATE/mcp-failed" ] ||
    [ -n "$(find "$STATE/mcp-failed" -mmin +"$MCP_RETRY_MIN" 2> /dev/null)" ]
}

# apply_mcp DIR SEEN [PROJECT_KEY PROJECT_DIR]: adds or updates the servers of DIR
# in ~/.claude.json through the claude CLI. A server deleted on another machine
# stays here until removed here too.
apply_mcp() {
  local dir=$1 seen=$2 key=${3:-} cwd=${4:-.} scope=user ops op name
  [ -d "$dir" ] || return 0
  [ -n "$key" ] && scope=local
  [ -f "$seen" ] || { mkdir -p "$(dirname "$seen")" && echo '{}' > "$seen"; }
  shared_mcp "$dir" > "$TMP/mcp-want.json" || {
    fail "could not read the synced MCP servers in ~/.claude-sync/$dir"
    return 1
  }
  ops=$(claude_json | jq -c --arg h "$HOME_FWD" --argjson x "$MCP_EXCLUDE" --arg p "$key" \
    --slurpfile want "$TMP/mcp-want.json" "$JQ_LIB"'
      servers($p) as $loc
      | $want[0] | without($x) | to_entries[]
      | .key as $k
      | (.value | fill($loc[$k] | unrender($h)) | render($h)) as $v
      | select($loc[$k] != $v)
      | {name: $k, server: $v, old: $loc[$k]}') || {
    fail "could not read ~/.claude.json"
    return 1
  }
  if [ -n "$ops" ] && mcp_due; then
    if ! command -v claude > /dev/null; then
      MCP_NOCLI=1
    else
      while IFS= read -r op; do
        name=$(jq -r .name <<< "$op")
        if jq -e '.old != null' <<< "$op" > /dev/null; then (cd "$cwd" && mcp_cli remove "$name" -s "$scope"); fi
        if (cd "$cwd" && mcp_cli add-json "$name" "$(jq -c .server <<< "$op")" -s "$scope"); then
          CHANGED=$((CHANGED + 1))
          MCP_TRIED=1
          say "MCP server $name added or updated${key:+ in $cwd}"
        else
          MCP_FAILED="$MCP_FAILED $name"
          if jq -e '.old != null' <<< "$op" > /dev/null; then
            (cd "$cwd" && mcp_cli add-json "$name" "$(jq -c .old <<< "$op")" -s "$scope")
          fi
        fi
      done <<< "$ops"
    fi
  fi
  local_mcp "$key" | jq --slurpfile want "$TMP/mcp-want.json" --slurpfile seen "$seen" \
    "$JQ_LIB only(\$want[0] + \$seen[0])" > "$seen.tmp" && mv "$seen.tmp" "$seen"
}

# Sets or clears the warning shown at session start. Each part stays until
# its check runs again: the MCP one when the CLI is tried, KEPT on a scan.
report() {
  local msg
  if [ -n "${MCP_NOCLI:-}" ]; then
    echo "MCP servers from the other machine(s) were not added: the claude command is not on PATH" > "$STATE/mcp-warn"
    touch "$STATE/mcp-failed"
  elif [ -n "$MCP_FAILED" ]; then
    echo "could not add MCP server(s):$MCP_FAILED; see bash ~/.claude-sync/sync.sh status" > "$STATE/mcp-warn"
    touch "$STATE/mcp-failed"
  elif [ -n "${MCP_TRIED:-}" ] || [ -n "${MCP_NOW:-}" ]; then
    rm -f "$STATE/mcp-warn" "$STATE/mcp-failed"
  fi
  if [ -n "$KEPT" ]; then
    echo "these files differ from the copy another machine shared, so they stay out of the sync until one of the two is deleted or they match:$KEPT" > "$STATE/kept-warn"
  elif [ -n "${SCANNED:-}" ]; then
    rm -f "$STATE/kept-warn"
  fi
  msg=$(cat "$STATE/mcp-warn" "$STATE/kept-warn" "$STATE/backup-warn" 2> /dev/null | paste -sd ';' - | sed 's/;/; /g')
  if [ -n "$msg" ]; then warn "$msg"; else rm -f "$STATE/warn"; fi
}

# Agent config that no repo's git tracks: AGENT_FILES, everything in .claude/,
# nested CLAUDE.md and AGENTS.md, and a project's own MCP servers.
#   repos/<id>/   for each repo in the dev folder, id being the origin URL
#                 without protocol, user or .git, e.g. github.com/owner/name
#   folders/      for the dev folder and the folders in it that aren't repos
# A seen copy in .state holds each file as last synced here, so a file unchanged
# here never overwrites a newer version from another machine.

# A repo's first commit is the same in every clone of it. repos/<id>/root keeps
# it, so a different repo that happens to have the same origin URL gets nothing.
root_of() { git -C "$1" rev-list --max-parents=0 HEAD 2> /dev/null | LC_ALL=C sort | head -1; }
same_root() { [ -n "$2" ] && { [ ! -f "repos/$1/root" ] || [ "$(tr -d '[:space:]' < "repos/$1/root")" = "$2" ]; }; }

# repo_line DIR: "<id> <root> <path>" for the repo checked out at DIR.
repo_line() {
  local id root
  id=$(git -C "$1" remote get-url origin 2> /dev/null |
    sed -E 's#^[A-Za-z+]+://##; s#^[^@/]*@##; s#:#/#; s#\.git/*$##; s#/+$##' | tr 'A-Z' 'a-z')
  case "$id" in "" | *..* | /* | *' '*) return 0 ;; esac
  root=$(root_of "$1")
  if same_root "$id" "$root"; then printf '%s %s %s\n' "$id" "$root" "$1"; fi
}

# repos: "<id> <root> <path>" for each main checkout (not worktrees) under the dev folder.
repos() {
  local g
  [ -d "$DEV_DIR" ] || return 0
  find "$DEV_DIR" -maxdepth 4 \( "${PRUNE[@]}" \) -prune -o -name .git -type d -print 2> /dev/null |
    while IFS= read -r g; do repo_line "${g%/.git}"; done | LC_ALL=C sort | awk '!seen[$1]++'
}

tracked() { git -C "$1" ls-files --error-unmatch -- "$2" > /dev/null 2>&1; }
in_repo() { git -C "$1" rev-parse --is-inside-work-tree > /dev/null 2>&1; }

agent_junk() {
  case "$1" in
    .claude/worktrees/* | */.claude/worktrees/* | .DS_Store | */.DS_Store | *.log | *node_modules/* | *.swp | *~ | *.sync-conflict-*) return 0 ;;
  esac
  return 1
}

# repo_files DIR: the agent files of the repo at DIR that its git doesn't track.
repo_files() {
  (
    cd "$1" || exit 0
    {
      for f in $AGENT_FILES; do [ -f "$f" ] && echo "$f"; done
      [ -d .claude ] && find .claude -path .claude/worktrees -prune -o -type f -print
      git ls-files -o --exclude-standard -- ':(glob)**/CLAUDE.md' ':(glob)**/CLAUDE.local.md' ':(glob)**/AGENTS.md'
    } | LC_ALL=C sort -u | LC_ALL=C comm -23 - <(git ls-files -- $AGENT_FILES .claude | LC_ALL=C sort)
  ) | while IFS= read -r f; do agent_junk "$f" || printf '%s\n' "$f"; done
}

# folder_files: the agent files of the dev folder and of the folders in it that
# aren't inside a repo, relative to the dev folder.
folder_files() {
  local p
  [ -d "$DEV_DIR" ] || return 0
  find "$DEV_DIR" -maxdepth 4 \( "${PRUNE[@]}" \) -prune -o \( -name CLAUDE.md -o -name CLAUDE.local.md \
    -o -name AGENTS.md -o -name .mcp.json \) -type f -print -o -name .claude -type d -print 2> /dev/null |
    while IFS= read -r p; do
      [ "$p" = "$CLAUDE" ] && continue
      in_repo "${p%/*}" && continue
      if [ -d "$p" ]; then find "$p" -path "$p/worktrees" -prune -o -type f -print; else printf '%s\n' "$p"; fi
    done | while IFS= read -r p; do
      p=${p#"$DEV_DIR"/}
      agent_junk "$p" || printf '%s\n' "$p"
    done
}

is_json() { case "$1" in *.json) jq empty "$1" > /dev/null 2>&1 ;; *) return 1 ;; esac; }
is_text() { LC_ALL=C grep -qI . "$1" 2> /dev/null; }

# view FILE: writes FILE as it would be shared to $STATE/view, secrets replaced.
# Returns 2 when it must stay on this machine: too big, a secret is left, or it
# may hold one but can't be redacted (not valid JSON or UTF-8 text). Never
# falls back to the raw file.
view() {
  ! is_cipher "$1" || return 2
  [ "$(wc -c < "$1")" -le $((MAX_FILE_KB * 1024)) ] || return 2
  if is_json "$1"; then
    jq --arg h "$HOME_FWD" "$JQ_LIB unrender(\$h) | redact_any" "$1" > "$TMP/view" 2> /dev/null || return 2
  elif LC_ALL=C grep -aiqE -e "$BROAD_RE" -- "$1"; then
    is_text "$1" && iconv -f UTF-8 -t UTF-8 "$1" > /dev/null 2>&1 &&
      jq -R -s -r -j "$JQ_LIB text_redact" "$1" > "$TMP/view" 2> /dev/null || return 2
  else
    cp "$1" "$TMP/view" || return 1
  fi
  ! grep -qE "$SECRET_RE" "$TMP/view" || return 2
}

# capture_file LOCAL SHARED SEEN
capture_file() {
  local rc kept="$STATE/kept/${3#"$STATE"/}"
  # After both sides changed, apply_file decides, deleting included.
  [ -f "$STATE/conflict/${3#"$STATE"/}" ] && return 0
  # Syncthing brought another computer's version since the last sync here: apply_file decides too.
  [ "$SYNC_MODE" = syncthing ] && [ -f "$2" ] && [ -f "$3" ] && ! cmp -s "$2" "$3" && return 0
  if [ ! -f "$1" ]; then
    if [ -f "$3" ]; then
      rm -f "$2" "$3" && CHANGED=$((CHANGED + 1))
      rmdir -p "$(dirname "$2")" 2> /dev/null
    fi
    return 0
  fi
  is_cipher "$1" && return 0
  # The first time here, apply_file decides between this file and the shared one.
  [ ! -f "$3" ] && [ -f "$2" ] && return 0
  view "$1"
  rc=$?
  if [ "$rc" -eq 2 ]; then
    [ -f "$kept" ] || log "kept $1 on this machine: it looks like it holds a secret, or is over $MAX_FILE_KB KB"
    mkdir -p "$(dirname "$kept")" && touch "$kept"
    return 0
  fi
  [ "$rc" -eq 0 ] || {
    fail "could not read $1"
    return 1
  }
  rm -f "$kept"
  [ -f "$3" ] && cmp -s "$TMP/view" "$3" && return 0
  mkdir -p "$(dirname "$2")" "$(dirname "$3")"
  cmp -s "$TMP/view" "$2" || { cp "$TMP/view" "$2" && CHANGED=$((CHANGED + 1)); }
  cp "$TMP/view" "$3"
}

# write_local SHARED LOCAL: puts SHARED in place, with this machine's secrets.
# Returns 3 when that would lose one of them; a secret line the other computer
# removed goes, with a copy of LOCAL in .state/trash.
write_local() {
  local filled="" rel
  if is_json "$1" && is_json "$2"; then
    jq --arg h "$HOME_FWD" --slurpfile loc "$2" "$JQ_LIB fill_any(\$loc[0] | unrender(\$h)) | render(\$h)" "$1"
  elif is_json "$1"; then
    jq --arg h "$HOME_FWD" "$JQ_LIB render(\$h)" "$1"
  elif [ -f "$2" ] && is_text "$2" && is_text "$1"; then
    filled=1
    jq -R -s -r -j --rawfile loc "$2" "$JQ_LIB text_fill(\$loc)" "$1" 2> /dev/null || return 3
  else
    cat "$1"
  fi > "$TMP/out" || {
    fail "could not apply ~/.claude-sync/$1 to $2"
    return 1
  }
  if [ -f "$2" ]; then
    if is_json "$2"; then
      [ "$(jq -S . "$2")" = "$(jq -S . "$TMP/out")" ] && return 0
    else
      cmp -s "$2" "$TMP/out" && return 0
    fi
  fi
  if [ -n "$filled" ] && ! jq -n -e --rawfile loc "$2" --rawfile out "$TMP/out" \
    "$JQ_LIB (\$out | split(\"\n\")) as \$o | all(\$loc | secret_lines[]; . as \$s | \$o | index([\$s]) != null)" > /dev/null; then
    rel=${2#"$HOME"/}
    rel="$STATE/trash/$(date +%Y%m%d-%H%M%S)/${rel#/}"
    mkdir -p "$(dirname "$rel")" && cp "$2" "$rel" || return 1
    warn "a line of $2 that looked like a secret was removed on another machine; the previous copy is in $rel"
  fi
  mkdir -p "$(dirname "$2")" && cp "$TMP/out" "$2" && CHANGED=$((CHANGED + 1)) && say "updated $2"
}

# apply_file SHARED LOCAL SEEN
apply_file() {
  local base=/dev/null conflict="$STATE/conflict/${3#"$STATE"/}"
  [ -f "$1" ] || return 0
  [ -f "$3" ] && [ -f "$2" ] && ! is_cipher "$2" && cmp -s "$1" "$3" && return 0
  if [ -f "$2" ] && ! is_cipher "$2"; then
    # This machine's file changed too since the last sync (or this is the
    # first sync here): JSON merges both sides; other files that differ stay
    # apart, and out of the sync, until one of them is deleted.
    view "$2" || {
      KEPT="$KEPT $2"
      return 0
    }
    [ -f "$3" ] && base=$3
    if ! cmp -s "$TMP/view" "$1" && ! cmp -s "$TMP/view" "$base"; then
      if is_json "$1" && jq empty "$TMP/view" > /dev/null 2>&1; then
        cp "$1" "$TMP/merged" && bash "$SYNC/json-merge.sh" "$base" "$TMP/merged" "$TMP/view" &&
          replace_json "$1" "$TMP/merged"
      else
        KEPT="$KEPT $2"
        mkdir -p "$(dirname "$conflict")" && touch "$conflict"
        return 0
      fi
    fi
  fi
  write_local "$1" "$2"
  case $? in
    0) ;;
    3)
      KEPT="$KEPT $2"
      mkdir -p "$(dirname "$conflict")" && touch "$conflict"
      return 0
      ;;
    *) return 1 ;;
  esac
  rm -f "$conflict"
  mkdir -p "$(dirname "$3")" && cp "$1" "$3"
}

# seen_files DIR: the files under DIR, relative to it.
seen_files() { [ -d "$1" ] && (cd "$1" && find . -type f ! -name '*.sync-conflict-*' | sed 's#^\./##'); }

capture_repos() {
  local id r f key seen mcp_keys root
  mcp_keys=$(claude_json | jq -r '(.projects // {}) | to_entries[] | select((.value.mcpServers // {}) | length > 0) | .key')
  while read -r id root r; do
    while IFS= read -r f; do
      if tracked "$r" "$f"; then
        # Now in the repo itself, so it travels with it.
        rm -f "repos/$id/$f" "$STATE/repo-seen/$id/$f"
        continue
      fi
      capture_file "$r/$f" "repos/$id/$f" "$STATE/repo-seen/$id/$f" || return 1
    done < <({ repo_files "$r"; seen_files "$STATE/repo-seen/$id"; } | LC_ALL=C sort -u)
    key=$(project_key "$r")
    seen="$STATE/mcp-seen/$id.json"
    if [ -d "repos/$id/mcp" ] || grep -qxF -- "$key" <<< "$mcp_keys" || { [ -f "$seen" ] && ! grep -qx '{}' "$seen"; }; then
      capture_mcp "repos/$id/mcp" "$seen" "$key" || return 1
    fi
    if [ -d "repos/$id" ] && [ ! -f "repos/$id/root" ]; then
      printf '%s\n' "$root" > "repos/$id/root" && CHANGED=$((CHANGED + 1))
    fi
  done < <(repos)
}

apply_repos() {
  local id root r f seen
  while read -r id root r; do
    [ -f "repos/$id/root" ] || continue
    while IFS= read -r f; do
      seen="$STATE/repo-seen/$id/$f"
      [ -f "$seen" ] && [ -f "$r/$f" ] && ! is_cipher "$r/$f" && cmp -s "repos/$id/$f" "$seen" && continue
      tracked "$r" "$f" && continue
      apply_file "repos/$id/$f" "$r/$f" "$seen" || return 1
    done < <(cd "repos/$id" && find . \( -path ./mcp -o -path ./root \) -prune -o -type f ! -name '*.sync-conflict-*' -print | sed 's#^\./##')
    apply_mcp "repos/$id/mcp" "$STATE/mcp-seen/$id.json" "$(project_key "$r")" "$r" || return 1
  done < <(repos)
}

capture_folders() {
  local f
  while IFS= read -r f; do
    capture_file "$DEV_DIR/$f" "folders/$f" "$STATE/folder-seen/$f" || return 1
  done < <({ folder_files; seen_files "$STATE/folder-seen"; } | LC_ALL=C sort -u)
}

# A folder's files land only where that folder exists and isn't a repo.
apply_folders() {
  local f owner seen
  [ -d folders ] || return 0
  while IFS= read -r f; do
    seen="$STATE/folder-seen/$f"
    [ -f "$seen" ] && [ -f "$DEV_DIR/$f" ] && ! is_cipher "$DEV_DIR/$f" && cmp -s "folders/$f" "$seen" && continue
    case "$f" in
      .claude/*) owner=. ;;
      */.claude/*) owner=${f%%/.claude/*} ;;
      */*) owner=${f%/*} ;;
      *) owner=. ;;
    esac
    case "$DEV_DIR/$f" in "$CLAUDE"/*) continue ;; esac
    [ -d "$DEV_DIR/$owner" ] || continue
    in_repo "$DEV_DIR/$owner" && continue
    apply_file "folders/$f" "$DEV_DIR/$f" "$seen" || return 1
  done < <(seen_files folders)
}

# The memory of sessions started in a repo or folder of the dev folder (the dev
# folder's own is memory/), a flat folder of notes, found through the projects
# Claude Code lists in ~/.claude.json:
#   memory-repos/<id>/       a repo's, id as in repos/
#   memory-folders/<path>/   a folder's that isn't in a repo, path relative to the dev folder
# Files merge like the repo and folder ones, with seen copies in .state/seen/.

flat_files() { [ -d "$1" ] && (cd "$1" && find . -maxdepth 1 -type f | sed 's#^\./##' | while IFS= read -r f; do agent_junk "$f" || printf '%s\n' "$f"; done); }

# local_memories: "<synced folder>\t<path>" for each folder under the dev folder that has a memory here.
local_memories() {
  local p line
  claude_json | jq -r '(.projects // {}) | keys[]' | while IFS= read -r p; do
    p=$(unix_path "$p")
    case "$p" in "$DEV_DIR"/*) ;; *) continue ;; esac
    [ -d "$(memory_dir "$p")" ] || continue
    if [ -d "$p/.git" ]; then
      line=$(repo_line "$p")
      [ -n "$line" ] && printf 'memory-repos/%s\t%s\n' "${line%% *}" "$p"
    elif ! in_repo "$p"; then
      printf 'memory-folders/%s\t%s\n' "${p#"$DEV_DIR"/}" "$p"
    fi
  done
}

capture_memories() {
  local dst p m f
  while IFS=$'\t' read -r dst p; do
    crypt_skip "${dst%%/*}" && continue
    m=$(memory_dir "$p")
    while IFS= read -r f; do
      capture_file "$m/$f" "$dst/$f" "$STATE/seen/$dst/$f" || return 1
    done < <({ flat_files "$m"; flat_files "$STATE/seen/$dst"; } | LC_ALL=C sort -u)
  done < <(local_memories)
}

# apply_memory SYNCED DIR: puts the synced memory of DIR in place.
apply_memory() {
  local m f seen
  m=$(memory_dir "$2")
  while IFS= read -r f; do
    seen="$STATE/seen/$1/$f"
    [ -f "$seen" ] && [ -f "$m/$f" ] && ! is_cipher "$m/$f" && cmp -s "$1/$f" "$seen" && continue
    apply_file "$1/$f" "$m/$f" "$seen" || return 1
  done < <(flat_files "$1")
}

apply_memories() {
  local id root r d
  if ! crypt_skip memory-repos; then
    while read -r id root r; do
      [ -d "memory-repos/$id" ] && { apply_memory "memory-repos/$id" "$r" || return 1; }
    done < <(repos)
  fi
  [ -d memory-folders ] && ! crypt_skip memory-folders || return 0
  while IFS= read -r d; do
    d=${d#memory-folders/}
    [ -d "$DEV_DIR/$d" ] || continue
    in_repo "$DEV_DIR/$d" && continue
    apply_memory "memory-folders/$d" "$DEV_DIR/$d" || return 1
  done < <(find memory-folders -type f ! -name '*.sync-conflict-*' | sed 's#/[^/]*$##' | LC_ALL=C sort -u)
}

# Repos and folders are scanned at most every SCAN_EVERY_MIN, or at once when
# something came in or the run was asked for.
scan_due() {
  [ -n "${SCAN_NOW:-}" ] || [ ! -f "$STATE/scanned" ] ||
    [ -n "$(find "$STATE/scanned" -mmin +"$SCAN_EVERY_MIN" 2> /dev/null)" ]
}

# --- Encrypted folders (git-crypt) ---------------------------------------------------------
# Personal folders (memory, knowledge notes, an assistant's files…) can be encrypted in the repo
# with git-crypt: a git filter that encrypts at commit and decrypts at checkout, with a key that
# never goes in the repo. Everything after CRYPT_MARK in .gitattributes is the list of encrypted
# folders, kept by `sync.sh crypt`. A computer without the key (or without git-crypt) is locked:
# it sees ciphertext there, so the sync leaves those folders alone (never applies them to
# ~/.claude, never adds to them: git would commit the additions in clear) and says so.
CRYPT_MARK='# encrypted folders (sync.sh crypt): everything below is kept by sync.sh'

crypt_parse() { awk -v m="$CRYPT_MARK" '$0 == m { on = 1; next } on && $2 == "filter=git-crypt" { sub(/\/\*\*$/, "", $1); print $1 }'; }
crypt_folders() { [ ! -f .gitattributes ] || crypt_parse < .gitattributes; }
# crypt_known: the encrypted folders here and on origin/main as last fetched: another computer may
# have encrypted a folder this one has not pulled yet, and nothing of it must be committed in clear.
# Git Bash would rewrite "origin/main:.gitattributes" as a Windows path list: the blob goes by
# its id instead.
crypt_known() {
  local blob
  blob=$(git rev-parse -q --verify "refs/remotes/origin/main^{tree}" 2> /dev/null) &&
    blob=$(git ls-tree "$blob" .gitattributes | awk '{ print $3 }')
  { crypt_folders; [ -z "$blob" ] || git cat-file blob "$blob" 2> /dev/null | crypt_parse; } | LC_ALL=C sort -u
}
crypt_on() { [ -n "$(crypt_folders)" ]; }
crypt_unlocked() { [ -f .git/git-crypt/keys/default ] && [ -n "$(git config --get filter.git-crypt.smudge)" ]; }
crypt_locked() { crypt_on && ! crypt_unlocked; }
# crypt_skip FOLDER: whether the sync must leave FOLDER alone here: encrypted (here or on origin),
# and this computer has no key.
# In syncthing mode the folder arrives in clear whatever the key: nothing to leave alone.
crypt_skip() { [ "$SYNC_MODE" = git ] && ! crypt_unlocked && crypt_known | grep -qxF -- "$1"; }
crypt_told() {
  printf 'has encrypted folders (%s) locked on this computer: they are left alone here until you run bash ~/.claude-sync/sync.sh crypt unlock <key file>' "$(crypt_folders | tr '\n' ' ' | sed 's/ $//')"
}
# is_cipher FILE: whether FILE holds git-crypt ciphertext instead of its content: never shared,
# never committed (git-crypt would encrypt it a second time), and replaced by the clear version.
# git-crypt's files start with \0GITCRYPT\0, read here with bash alone: head and tr were three
# processes for each file looked at, a third of a sync's time on a slow Windows computer.
is_cipher() {
  [ -f "$1" ] || return 1
  local lead="" magic=""
  { IFS= read -r -d '' -n 1 lead; IFS= read -r -d '' -n 9 magic; } < "$1" 2> /dev/null
  [ -z "$lead" ] && [ "$magic" = GITCRYPT ]
}
# blob REV PATH: the file at REV as a checkout writes it, so decrypted where this computer has the
# key. A plain git show gives the ciphertext of an encrypted folder.
blob() { git cat-file --filters "$1:$2"; }
# crypt_checkout: decrypts what git-crypt unlock left as ciphertext, or deleted, when its own
# checkout stopped partway (Windows, out of processes). Unlock wants a clean tree, so these files
# hold nothing but what is committed.
crypt_checkout() {
  local f left=()
  crypt_on || return 0
  while IFS= read -r f; do
    { [ ! -e "$f" ] || is_cipher "$f"; } && left+=("$f")
  done < <(git -c core.quotepath=off ls-files -- $(crypt_folders))
  [ ${#left[@]} -eq 0 ] || git checkout -- "${left[@]}"
}

crypt() {
  local cmd=${1:-status} f
  [ $# -eq 0 ] || shift
  case "$cmd" in
    status)
      if ! crypt_on; then
        echo "encryption: off (bash ~/.claude-sync/sync.sh crypt on <folder>…)"
        return 0
      fi
      echo "encrypted folders: $(crypt_folders | tr '\n' ' ')"
      if crypt_unlocked; then echo "this computer: unlocked"; else echo "this computer: LOCKED, those folders are left alone here (bash ~/.claude-sync/sync.sh crypt unlock <key file>)"; fi
      command -v git-crypt > /dev/null 2>&1 || echo "git-crypt is not installed here"
      ;;
    on)
      command -v git-crypt > /dev/null 2>&1 || {
        echo "git-crypt is not installed: brew install git-crypt, apt install git-crypt, or https://github.com/AGWA/git-crypt/releases"
        return 1
      }
      [ $# -gt 0 ] || {
        echo "usage: sync.sh crypt on <folder>…   (top-level folders of the repo, e.g. memory knowledge)"
        return 2
      }
      lock 60 || {
        echo "another sync is running; try again in a moment"
        return 1
      }
      VERBOSE="" sync_once force > /dev/null 2>&1 || true
      [ -f .git/git-crypt/keys/default ] || git-crypt init > /dev/null || return 1
      grep -qxF -- "$CRYPT_MARK" .gitattributes 2> /dev/null || printf '\n%s\n' "$CRYPT_MARK" >> .gitattributes
      for f in "$@"; do
        f=${f%/}
        case "$f" in "" | .* | */*) echo "  $f: give a top-level folder of the repo"; continue ;; esac
        if crypt_folders | grep -qxF -- "$f"; then
          echo "  $f: already encrypted"
          continue
        fi
        printf '%s/** filter=git-crypt diff=git-crypt merge=crypt\n' "$f" >> .gitattributes
        if [ -d "$f" ]; then
          git rm -r -q --cached -- "$f" > /dev/null 2>&1
          git add -- "$f"
        fi
        echo "  $f: encrypted from now on"
      done
      git add .gitattributes
      git diff --cached --quiet || git -c core.hooksPath=/dev/null commit -qm "chore(sync): encrypt $*" > /dev/null
      remote_sync force || return 1
      echo "The key is in .git/git-crypt/keys/default of this clone only. For your other computers:"
      echo "  bash ~/.claude-sync/sync.sh crypt export ~/claude-sync.key    (keep it in your password manager, never in the repo)"
      echo "  bash ~/.claude-sync/sync.sh crypt unlock <that file>          (on each other computer, once)"
      echo "Earlier commits still hold these files in clear: rewrite the history if that matters."
      ;;
    export)
      [ -n "${1:-}" ] || {
        echo "usage: sync.sh crypt export <key file>"
        return 2
      }
      crypt_unlocked || {
        echo "this computer has no key to export"
        return 1
      }
      git-crypt export-key "$1" && chmod 600 "$1" && echo "key written to $1: keep it in your password manager, never in the repo"
      ;;
    unlock)
      [ -f "${1:-}" ] || {
        echo "usage: sync.sh crypt unlock <key file>"
        return 2
      }
      command -v git-crypt > /dev/null 2>&1 || {
        echo "git-crypt is not installed: brew install git-crypt, apt install git-crypt, or https://github.com/AGWA/git-crypt/releases"
        return 1
      }
      lock 60 || {
        echo "another sync is running; try again in a moment"
        return 1
      }
      git-crypt unlock "$1" || crypt_unlocked || return 1
      crypt_checkout || return 1
      echo "unlocked: the encrypted folders now sync on this computer too"
      sync_once force
      ;;
    *)
      echo "usage: sync.sh crypt status | on <folder>… | export <key file> | unlock <key file>" >&2
      return 2
      ;;
  esac
}

capture() {
  mirror capture "$CLAUDE" claude "$PATHS" || return 1
  if [ -d "$MEMORY" ] && ! crypt_skip memory; then mirror capture "$MEMORY" memory "." || return 1; fi
  capture_settings || return 1
  capture_mcp mcp "$STATE/mcp-seen.json" || return 1
  if scan_due; then
    capture_repos || return 1
    capture_folders || return 1
    capture_memories || return 1
  fi
  # What this computer runs, for the others to see (inventory.sh); never stops a sync.
  [ ! -f "$SYNC/inventory.sh" ] || SYNC_DIR="$SYNC" bash "$SYNC/inventory.sh" write > /dev/null 2>&1 || true
}

apply() {
  mirror apply claude "$CLAUDE" "$PATHS" "${1:-$MAX_DELETES}" || return 1
  if ! crypt_skip memory; then
    mkdir -p "$MEMORY"
    mirror apply memory "$MEMORY" "." "${1:-$MAX_DELETES}" || return 1
  fi
  apply_settings
}

# The commit at which ~/.claude and the memory last matched the repo.
mark_applied() { git rev-parse HEAD > "$STATE/applied"; }

# local_of REPO_PATH: sets LROOT and LREL to where a claude/ or memory/ file of
# the repo lives on this machine; fails when it isn't synced here.
local_of() {
  case "$1" in
    claude/*)
      LROOT=$CLAUDE LREL=${1#claude/}
      case " $PATHS " in *" ${LREL%%/*} "*) ;; *) return 1 ;; esac
      ;;
    memory/*)
      crypt_skip memory && return 1
      LROOT=$MEMORY LREL=${1#memory/}
      ;;
    *) return 1 ;;
  esac
  ! ignored "$LREL"
}

# holds COMMIT REPO_PATH LOCAL: whether LOCAL is what the repo had at COMMIT
# (both missing counts).
holds() {
  local was="$TMP/was"
  case "$2" in *.json) was="$TMP/was.json" ;; esac
  if ! git cat-file -e "$1:$2" 2> /dev/null; then
    [ ! -e "$3" ]
    return
  fi
  [ -f "$3" ] && view "$3" || return 1
  blob "$1" "$2" > "$was" || return 1
  if is_json "$was"; then
    [ "$(jq -S . "$TMP/view")" = "$(jq -S . "$was")" ]
  else
    cmp -s "$TMP/view" "$was"
  fi
}

# pull_in FROM TO: puts on this machine the claude/ and memory/ files that
# changed in the repo between commits FROM and TO. Without it, a change that
# reached the repo some other way than this machine's capture (a rename made
# straight in the repo, an apply refused earlier) would be undone by the next
# capture. A file also changed here keeps this machine's version, with a
# warning; deleted files go to .state/trash.
pull_in() {
  local path both="" trash="$STATE/trash/$(date +%Y%m%d-%H%M%S)"
  [ "$(git rev-parse "$1")" = "$(git rev-parse "$2")" ] && return 0
  while IFS= read -r path; do
    [ -n "$path" ] && local_of "$path" || continue
    if ! is_cipher "$LROOT/$LREL"; then
      holds "$2" "$path" "$LROOT/$LREL" && continue
      if ! holds "$1" "$path" "$LROOT/$LREL"; then
        both="$both $path"
        continue
      fi
    fi
    if git cat-file -e "$2:$path" 2> /dev/null; then
      mkdir -p "$(dirname "$TMP/in/$path")" && blob "$2" "$path" > "$TMP/in/$path" || return 1
      write_local "$TMP/in/$path" "$LROOT/$LREL"
      case $? in 0) ;; 3) both="$both $path" ;; *) return 1 ;; esac
    else
      mkdir -p "$(dirname "$trash/$path")" && mv "$LROOT/$LREL" "$trash/$path" && CHANGED=$((CHANGED + 1))
      (cd "$LROOT" && rmdir -p "$(dirname "$LREL")" 2> /dev/null)
      say "removed $LROOT/$LREL (copy in $trash)"
    fi
  done < <(git -c core.quotepath=off diff --name-only --no-renames "$1" "$2" -- claude memory)
  rm -rf "$TMP/in"
  find "$STATE/trash" -mindepth 1 -maxdepth 1 -mtime +30 -exec rm -rf {} + 2> /dev/null
  [ -z "$both" ] || warn "changed both here and in the repo, this machine's version was kept:$both"
  return 0
}

# Brings in what reached the repo since the last run that matched it, before
# capturing anything.
catch_up() {
  local base
  base=$(cat "$STATE/applied" 2> /dev/null)
  [ -n "$base" ] && git cat-file -e "$base^{commit}" 2> /dev/null || return 0
  pull_in "$base" HEAD
}

# heal_memory: puts back in clear the memory files that hold ciphertext here (left by an older
# engine, or while this computer had no key). The repo and folder memories heal in apply_memories.
heal_memory() {
  local f
  [ -d "$MEMORY" ] && ! crypt_skip memory || return 0
  while IFS= read -r f; do
    is_cipher "$MEMORY/$f" && [ -f "memory/$f" ] && ! is_cipher "memory/$f" || continue
    write_local "memory/$f" "$MEMORY/$f" || return 1
  done < <(files_in "$MEMORY" .)
}

# What needs the claude CLI, a repo or a folder on this machine, so it is
# checked on every run.
apply_local() {
  apply_mcp mcp "$STATE/mcp-seen.json" || return 1
  if scan_due; then
    apply_repos || return 1
    apply_folders || return 1
    apply_memories || return 1
    touch "$STATE/scanned"
    SCANNED=1
  fi
  report
}

commit() {
  local f excl=()
  if [ "$SYNC_MODE" = git ] && ! crypt_unlocked; then
    while IFS= read -r f; do [ -n "$f" ] && excl+=(":(exclude)$f"); done < <(crypt_known)
  fi
  git add -A -- . ${excl[@]+"${excl[@]}"}
  if crypt_on && crypt_unlocked; then
    while IFS= read -r f; do
      is_cipher "$f" || continue
      git reset -q -- "$f"
      warn "left $f out of the commit: it holds ciphertext, it would be encrypted twice (git -C ~/.claude-sync checkout -- \"$f\")"
    done < <(git -c core.quotepath=off diff --cached --name-only --diff-filter=AM -- $(crypt_folders))
  fi
  git diff --cached --quiet && return 0
  if git diff --cached -U0 | grep -E '^\+' | grep -qE "$SECRET_RE"; then
    git reset -q
    fail "a change looks like it holds a secret (token or key), so nothing was synced; see: git -C ~/.claude-sync diff"
    return 1
  fi
  git commit -qm "chore(sync): ${1:-update from $MACHINE}" && say "${2:-saved local changes}"
}

# timed SECONDS CMD...: runs CMD, killing it after SECONDS.
timed() {
  local secs=$1 pid watcher rc
  shift
  "$@" &
  pid=$!
  (sleep "$secs" && kill "$pid") > /dev/null 2>&1 &
  watcher=$!
  wait "$pid"
  rc=$?
  kill "$watcher" 2> /dev/null
  wait "$watcher" 2> /dev/null
  return $rc
}

has_remote_main() { git rev-parse -q --verify origin/main > /dev/null; }
ahead() { ! has_remote_main || [ -n "$(git rev-list -1 origin/main..HEAD)" ]; }

# JSON files merge by key and array item (json-merge.sh, see .gitattributes), the files of the
# encrypted folders decrypted first (crypt-merge.sh).
git_setup() {
  local driver="bash \"$SYNC/json-merge.sh\" %O %A %B"
  [ "$(git config merge.json.driver)" = "$driver" ] || git config merge.json.driver "$driver"
  driver="bash \"$SYNC/crypt-merge.sh\" %O %A %B %P"
  [ "$(git config merge.crypt.driver)" = "$driver" ] || git config merge.crypt.driver "$driver"
  if [ -f .gitattributes ] && grep -qE ' filter=git-crypt diff=git-crypt$' .gitattributes; then
    awk '/ filter=git-crypt diff=git-crypt$/ { $0 = $0 " merge=crypt" } { print }' .gitattributes > "$TMP/attributes" &&
      cp "$TMP/attributes" .gitattributes
  fi
}

# pr-watch deletes its records on purpose: an active one when its PR ends (moved to done/) or is no
# longer watched, a done/ one once it is old. The other computer may have rewritten the same record
# meanwhile, and git then stops on a modify/delete conflict the JSON merge driver never sees. There
# the deletion wins for an active record (bringing it back would watch the PR twice), and the record
# left is kept in done/ (the next prune drops it if it is old). Any other conflict still stops the
# rebase. It reads and updates its caller's $out, git's output from the last step.
rebase_resolve() {
  local f stages rounds=0
  while rebasing; do
    rounds=$((rounds + 1))
    [ "$rounds" -le 200 ] || return 1
    if [ -z "$(git diff --name-only --diff-filter=U)" ]; then
      set_aside "$out" || return 1
    fi
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      case "$f" in pr-watch/*) ;; *) return 1 ;; esac
      stages=$(git ls-files -u -- "$f" | awk '{ printf "%s", $3 }')
      case "$stages" in 12 | 13) ;; *) return 1 ;; esac
      if [[ $f == pr-watch/done/* ]] && [ -e "$f" ]; then
        git add -- "$f" || return 1
      else
        git rm -q -- "$f" > /dev/null || return 1
      fi
    done < <(git diff --name-only --diff-filter=U)
    out=$(GIT_EDITOR=true git rebase --continue 2>&1)
  done
  [ "$rounds" -gt 0 ]
}

rebasing() { [ -d "$(git rev-parse --git-path rebase-merge)" ] || [ -d "$(git rev-parse --git-path rebase-apply)" ]; }

# pr-watch, handoffs and reminders write straight into this repo, also while a rebase runs (minutes
# on Windows, where git-crypt decrypts file by file). A step then stops on a file of theirs in its
# way, which git lists in OUT one a line after a tab. set_aside OUT moves those files to
# $TMP/aside, put_back brings them back once the rebase is over: they are the newest.
set_aside() {
  local files
  files=$(printf '%s\n' "$1" | grep $'^\t' | cut -c2-)
  [ -n "$files" ] && aside "$files"
}

# aside FILES: moves FILES (one a line) to $TMP/aside, a deleted one noted as such.
aside() {
  local f n=0
  mkdir -p "$TMP/aside" || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -e "$f" ]; then
      mkdir -p "$TMP/aside/$(dirname "$f")" && cp -p "$f" "$TMP/aside/$f" || return 1
    else
      printf '%s\n' "$f" >> "$TMP/aside.deleted"
    fi
    if git ls-files --error-unmatch -- "$f" > /dev/null 2>&1; then
      git checkout -q -- "$f" || return 1
    else
      rm -f -- "$f"
    fi
    n=$((n + 1))
  done <<< "$1"
  [ "$n" -eq 0 ] || log "set aside during the rebase: $n file(s) written meanwhile"
}

put_back() {
  local f
  if [ -d "$TMP/aside" ]; then
    while IFS= read -r f; do
      f=${f#./}
      mkdir -p "$(dirname "$f")" && cp -p "$TMP/aside/$f" "$f"
    done < <(cd "$TMP/aside" && find . -type f)
  fi
  if [ -f "$TMP/aside.deleted" ]; then
    while IFS= read -r f; do rm -f -- "$f"; done < "$TMP/aside.deleted"
  fi
  rm -rf "$TMP/aside" "$TMP/aside.deleted"
}

# A sync killed in the middle of its rebase (Git Bash out of processes, a timeout) leaves the rebase
# there, with an index.lock at times, and every later rebase refuses to start; a commit made on top
# of it is lost when it is aborted. The sync marks the rebases it starts: one of its own left
# behind is aborted, which brings the branch back as it was, and what was written since it
# stopped is set aside first and put back after. A rebase the user started is theirs to finish.
recover_rebase() {
  local lock
  rebasing || {
    rm -f "$STATE/rebasing"
    return 0
  }
  if [ ! -f "$STATE/rebasing" ] || [ -n "$(git diff --name-only --diff-filter=U 2> /dev/null)" ]; then
    fail "a rebase is in progress in ~/.claude-sync: finish it (git rebase --continue) or drop it (git rebase --abort), then bash sync.sh now"
    return 1
  fi
  lock=$(git rev-parse --git-path index.lock)
  if [ -e "$lock" ]; then
    [ -n "$(find "$lock" -mmin +10 2> /dev/null)" ] || {
      fail "a stopped sync's rebase still holds .git/index.lock; the sync clears it once it is 10 minutes old"
      return 1
    }
    rm -f "$lock"
  fi
  aside "$({ git diff --name-only HEAD && git ls-files --others --exclude-standard; } | sort -u)" &&
    git rebase --abort > /dev/null 2>&1 || {
    put_back
    fail "could not clear a rebase a stopped sync left behind: in ~/.claude-sync run git rebase --abort, then bash sync.sh now"
    return 1
  }
  put_back
  rm -f "$STATE/rebasing"
  say "cleared a rebase a stopped sync left behind"
}

# replay_local: replays this machine's commits on origin/main. A file written since the last commit
# that is in the way of the first checkout is set aside, and the rebase started again.
replay_local() {
  local out conflicts why
  : > "$STATE/rebasing"
  if ! out=$(git rebase -q origin/main 2>&1); then
    if ! rebasing && set_aside "$out"; then
      out=$(git rebase -q origin/main 2>&1) || rebase_resolve
    else
      rebase_resolve
    fi || {
      conflicts=$(git diff --name-only --diff-filter=U | tr '\n' ' ')
      printf '%s\n' "$out" | grep -v '^ *$' | sed 's/^/  git: /' >> "$STATE/log"
      git rebase --abort > /dev/null 2>&1
      put_back
      rebasing || rm -f "$STATE/rebasing"
      if [ -n "$conflicts" ]; then
        fail "the same file changed here and on another machine (${conflicts% }). To fix: in ~/.claude-sync run git rebase origin/main, resolve, git rebase --continue, then bash sync.sh install"
      else
        why=$(printf '%s\n' "$out" | grep -E '^(error|fatal):' | head -1)
        [ -n "$why" ] || why=$(printf '%s\n' "$out" | grep -v '^ *$' | tail -1)
        fail "could not replay this machine's changes on top of the other machines' (not a conflict): $why"
      fi
      return 1
    }
  fi
  put_back
  rm -f "$STATE/rebasing"
}

remote_sync() {
  local before came first="" round=0 pushed=1
  git remote get-url origin > /dev/null 2>&1 || {
    fail "this repo has no remote yet: git -C ~/.claude-sync remote add origin <your private repo's URL>"
    return 1
  }
  if [ "${1:-}" != force ] && [ "${1:-}" != pull ] && ! ahead && [ -f "$STATE/fetched" ] &&
    [ -z "$(find "$STATE/fetched" -mmin +"$FETCH_EVERY_MIN" 2> /dev/null)" ]; then
    return 0
  fi
  while :; do
    timed "$NET_TIMEOUT" git fetch -q origin || {
      fail "could not reach the sync repo ($(git remote get-url origin | sed -E 's#://[^/@]*@#://#'))"
      return 1
    }
    touch "$STATE/fetched"
    if has_remote_main; then
      commit || return 1
      before=$(git rev-parse HEAD)
      [ -n "$first" ] || first=$before
      replay_local || return 1
      [ "$(git rev-parse HEAD)" = "$before" ] || crypt_recommit || return 1
    fi
    ahead || break
    if timed "$NET_TIMEOUT" git push -q origin HEAD:main; then
      say "pushed to the sync repo"
      break
    fi
    # Another computer pushed while this one replayed its commits (minutes on Windows; a Syncthing
    # bridge pushes every minute or two): replayed again on top of that, a few times. What came in
    # is applied once the push is done, so the window between fetch and push stays the rebase.
    round=$((round + 1))
    [ "$round" -lt 3 ] || {
      pushed=0
      break
    }
    say "the sync repo moved meanwhile: replaying on top of it again"
  done
  if [ -n "$first" ] && [ "$(git rev-parse HEAD)" != "$first" ]; then
    # The repo scan and the MCP servers cost seconds: done again only for what came in (most
    # pulls bring reminders, handoffs or PR records).
    came=$(git diff --name-only "$first" HEAD)
    grep -q '^mcp/' <<< "$came" && MCP_NOW=1
    grep -qE '^(repos|folders|memory-repos|memory-folders)/' <<< "$came" && SCAN_NOW=1
    pull_in "$first" HEAD || return 1
    apply_settings
    say "applied changes from the other machine(s)"
  fi
  [ "$pushed" -eq 1 ] || {
    fail "could not push to the sync repo"
    return 1
  }
  rm -f "$STATE/error"
}

# The pull just brought a folder's encryption this computer did not know of when it committed:
# its own commits may hold files of that folder in clear. They are undone (the files stay on
# disk) and committed again: through the filter now that the attributes are here, or without
# that folder when this computer has no key.
crypt_recommit() {
  local f folders=()
  while IFS= read -r f; do [ -n "$f" ] && folders+=("$f"); done < <(crypt_folders)
  [ ${#folders[@]} -gt 0 ] || return 0
  ahead || return 0
  [ -n "$(git diff --name-only origin/main HEAD -- "${folders[@]}")" ] || return 0
  git reset -q origin/main
  say "undid local commits that would have pushed encrypted folders in clear"
  commit
}

# mkdir_lock DIR: makes DIR unless it exists or another run is making it. A noclobber file decides
# between two runs, not mkdir alone: Ubuntu 26.04's mkdir (uutils) lets two concurrent calls succeed.
mkdir_lock() {
  local made
  [ -z "$(find "$1.claim" -maxdepth 0 -mmin +1 2> /dev/null)" ] || rm -f "$1.claim"
  (set -C; : > "$1.claim") 2> /dev/null || return 1
  mkdir "$1" 2> /dev/null
  made=$?
  rm -f "$1.claim"
  return "$made"
}

lock() {
  local tries=${1:-0} pid
  while ! mkdir_lock "$STATE/lock"; do
    if lock_stale; then
      pid=$(cat "$STATE/lock/pid" 2> /dev/null)
      # Moved aside first, so of the runs that found it stale only one takes it over, and never a
      # lock another run made in between.
      if mv "$STATE/lock" "$STATE/lock.$$" 2> /dev/null; then
        if [ "$(cat "$STATE/lock.$$/pid" 2> /dev/null)" = "$pid" ]; then
          rm -rf "$STATE/lock.$$"
        else
          [ -e "$STATE/lock" ] || mv "$STATE/lock.$$" "$STATE/lock"
        fi
      fi
      continue
    fi
    [ "$tries" -gt 0 ] || return 1
    tries=$((tries - 1))
    sleep 1
  done
  echo $$ > "$STATE/lock/pid"
  trap unlock EXIT
  find "$STATE/tmp" -mindepth 1 -maxdepth 1 -mmin +$((LOCK_MAX_MIN * 2)) -exec rm -rf {} + 2> /dev/null
  rm -rf "$TMP" && mkdir -p "$TMP"
}

# unlock: leaves a lock another run took over to that run.
unlock() {
  rm -rf "$TMP"
  [ "$(cat "$STATE/lock/pid" 2> /dev/null)" = "$$" ] && rm -rf "$STATE/lock"
  return 0
}

run() {
  local rc
  lock "${2:-0}" || {
    say "another sync is running"
    return 0
  }
  sync_retry "${1:-}"
  rc=$?
  unlock
  after_sync
  return $rc
}

# after_sync: each skill's on-sync.sh, in the background once the lock is free: a handoff run it
# starts syncs again by itself.
after_sync() {
  local f
  {
    for f in "$CLAUDE"/skills/*/on-sync.sh; do printf '%s\n' "$f"; done
    plugin_hooks on-sync.sh
  } | while IFS= read -r f; do
    [ -f "$f" ] || continue
    (nohup bash "$f" >> "$STATE/log" 2>&1 < /dev/null &)
  done
  return 0
}

# sync_retry [force]: sync_once, tried RETRIES more times when it fails.
sync_retry() {
  local try=0
  until sync_once "${1:-}"; do
    [ "$try" -lt "$RETRIES" ] || return 1
    try=$((try + 1))
    say "trying the sync again ($try of $RETRIES)"
    sleep $((try * RETRY_SEC))
    CHANGED=0 MCP_FAILED="" KEPT=""
  done
  rm -f "$STATE/error" "$STATE/pending"
}

# A full sync that callers can wait for (the reminders skill does, in the
# background), skipped once one has succeeded today. Callers starting together
# wait for the same run.
fresh() {
  lock "${1:-60}" || return 0
  [ "$(cat "$STATE/fresh-day" 2> /dev/null)" = "$(date +%Y-%m-%d)" ] && return 0
  sync_retry force
}

morning() {
  lock 60 || return 0
  date +%Y-%m-%d > "$STATE/morning-day"
  sync_then morning
}

daily() {
  [ "$(cat "$STATE/morning-day" 2> /dev/null)" = "$(date +%Y-%m-%d)" ] || {
    morning
    return 0
  }
  lock 60 || return 0
  sync_then again
}

# sync_then STEP: with the lock held, a full sync, then the STEP.sh of each skill.
sync_then() {
  local f
  sync_retry force
  unlock
  after_sync
  {
    for f in "$CLAUDE"/skills/*/"$1.sh"; do printf '%s\n' "$f"; done
    plugin_hooks "$1.sh"
  } | while IFS= read -r f; do
    [ -f "$f" ] || continue
    say "$1: ${f#"$CLAUDE"/}"
    bash "$f" >> "$STATE/log" 2>&1 < /dev/null
  done
  return 0
}

# plugin_hooks FILE: the FILE (morning.sh, again.sh, on-sync.sh) of each skill installed as a plugin
# from the claude-code-kit marketplace, unless a copy in ~/.claude/skills already runs.
plugin_hooks() {
  local name root
  jq -r '.plugins // {} | to_entries[] | select(.key | endswith("@claude-code-kit"))
    | [(.key | sub("@.*"; "")), ((.value | map(select(.scope == "user")) + .value)[0].installPath // "")] | @tsv' \
    "${CLAUDE_CONFIG_DIR:-$CLAUDE}/plugins/installed_plugins.json" 2> /dev/null |
    while IFS=$'\t' read -r name root; do
      [ -f "$CLAUDE/skills/$name/$1" ] && continue
      command -v cygpath > /dev/null 2>&1 && root=$(cygpath -u "$root")
      [ -f "$root/skills/$name/$1" ] && printf '%s\n' "$root/skills/$name/$1"
    done
  return 0
}

# --- Syncthing mode --------------------------------------------------------------------------
# Syncthing carries the folder between computers and writes the other computers' changes straight
# into it. Git stays: each computer commits the folder as it finds it to a local snapshot, so what
# came in is applied to ~/.claude exactly like a pull (catch_up), and one place may push that
# snapshot as a backup (sync.sh backup). Nothing ever pulls from the remote in this mode.

# What Syncthing must leave on each computer: git's own folder (each computer has its own), the
# sync's state, the computer's name, half-written files and the .bak copies tidy keeps.
STIGNORE='// Written by sync.sh (sync.sh stignore): what Syncthing leaves on each computer.
.git
.state
.machine
(?d).DS_Store
*.tmp
*.stackdump
*.bak'

write_stignore() {
  [ "$(cat .stignore 2> /dev/null)" = "$STIGNORE" ] || printf '%s\n' "$STIGNORE" > .stignore
}

backup_only() {
  [ "$(jq -r '.backupOnly // false' "$MCONF")" = true ] || return 1
  fail "$MACHINE only keeps the git backup of the folder (backupOnly in $MCONF): run bash sync.sh backup or bridge there"
  return 0
}

# merge_settings BASE: Syncthing brought a new settings.shared.json (or this computer's overlay)
# since BASE, the commit this computer last matched. This computer's own changes since then are
# merged into it by key, like a pull merges them, then settings.json is built again.
merge_settings() {
  if [ ! -f "$CLAUDE/settings.json" ] || [ ! -f settings.shared.json ]; then
    apply_settings
    return
  fi
  if git cat-file -e "$1:settings.shared.json" 2> /dev/null; then
    blob "$1" settings.shared.json > "$TMP/settings-base.json" || return 1
  else
    echo '{}' > "$TMP/settings-base.json"
  fi
  settings_view "$TMP/settings-base.json" > "$TMP/settings-ours.json" || {
    fail "~/.claude/settings.json is not valid JSON"
    return 1
  }
  cp settings.shared.json "$TMP/settings-merged.json" &&
    bash "$SYNC/json-merge.sh" "$TMP/settings-base.json" "$TMP/settings-merged.json" "$TMP/settings-ours.json" || {
    fail "could not merge this computer's settings with the ones Syncthing brought"
    return 1
  }
  replace_json settings.shared.json "$TMP/settings-merged.json"
  apply_settings
}

# absorb: commits the folder as Syncthing left it (the other computers' changes, and what skills
# wrote straight into it), then readies what a pull would: the settings merge, the MCP servers and
# the repo scan when what came in touches them.
absorb() {
  local base came
  base=$(cat "$STATE/applied" 2> /dev/null)
  commit "files found on $MACHINE (Syncthing)" "took in the files Syncthing brought" || return 1
  [ -n "$base" ] && git cat-file -e "$base^{commit}" 2> /dev/null || return 0
  came=$(git -c core.quotepath=off diff --name-only "$base" HEAD)
  [ -n "$came" ] || return 0
  grep -q '^mcp/' <<< "$came" && MCP_NOW=1
  grep -qE '^(repos|folders|memory-repos|memory-folders)/' <<< "$came" && SCAN_NOW=1
  if grep -qxF -e settings.shared.json -e "$MCONF" <<< "$came"; then merge_settings "$base" || return 1; fi
  return 0
}

# Syncthing keeps both sides of a file changed on two computers before they met: the newer one
# under the file's name, the other as NAME.sync-conflict-<date>-<time>-<device>.EXT.
# tidy merges what it safely can: notes (memory, knowledge, an assistant's notes) keep both texts,
# with the lines they share once; JSON keeps the newer file and the other as FILE.bak, which stays
# on this computer; a copy identical to the file goes. The rest is listed for the user.
conflict_copies() {
  find . \( -path ./.git -o -path ./.state \) -prune -o -type f -name '*.sync-conflict-*' -print 2> /dev/null |
    sed 's#^\./##' | LC_ALL=C sort
}
original_of() { printf '%s\n' "$1" | sed -E 's/\.sync-conflict-[0-9]{8}-[0-9]{6}-[A-Za-z0-9]{7}//'; }
# Notes are the Markdown files of the memory and knowledge folders, plus the patterns listed in
# sync.json's "notes" (e.g. "assistant/facts/*.md"), shared by every computer.
mergeable_note() {
  local p
  case "$1" in memory/*.md | memory-repos/*.md | memory-folders/*.md | knowledge/*.md) return 0 ;; esac
  [ -f sync.json ] || return 1
  while IFS= read -r p; do
    # shellcheck disable=SC2254
    [ -n "$p" ] && case "$1" in $p) return 0 ;; esac
  done < <(jq -r '.notes[]? | strings' sync.json 2> /dev/null)
  return 1
}

# merge_note FILE COPY: both texts in FILE. The snapshot's version is the common base when there is
# one; without it, FILE then the lines of COPY that FILE lacks.
merge_note() {
  local rc
  if git cat-file -e "HEAD:$1" 2> /dev/null && blob HEAD "$1" > "$TMP/note-base" 2> /dev/null; then
    git merge-file --union -p "$1" "$TMP/note-base" "$2" > "$TMP/note-merged"
    rc=$?
    [ "$rc" -ge 0 ] && [ "$rc" -lt 128 ] || return 1
  else
    awk 'FNR == NR { seen[$0] = 1; print; next } !($0 in seen) { seen[$0] = 1; print }' "$1" "$2" > "$TMP/note-merged" || return 1
  fi
  cp "$TMP/note-merged" "$1" && rm -f "$2"
}

# tidy_auto [quiet]: resolves what it can, writes the rest to .state/conflicts.
tidy_auto() {
  local copy orig left=""
  mkdir -p "$TMP"
  while IFS= read -r copy; do
    [ -n "$copy" ] && [ -f "$copy" ] || continue
    orig=$(original_of "$copy")
    if [ ! -f "$orig" ]; then
      mv "$copy" "$orig" && say "tidy: $orig was only left as a conflict copy, put back"
    elif cmp -s "$copy" "$orig"; then
      rm -f "$copy" && say "tidy: dropped $copy, the same as $orig"
    elif mergeable_note "$orig" && is_text "$orig" && is_text "$copy"; then
      if merge_note "$orig" "$copy"; then say "tidy: merged $copy into $orig"; else left="$left$copy"$'\n'; fi
    elif is_json "$orig" && is_json "$copy"; then
      if [ "$(jq -S . "$orig")" = "$(jq -S . "$copy")" ]; then
        rm -f "$copy" && say "tidy: dropped $copy, the same JSON as $orig"
      elif [ "$copy" -nt "$orig" ]; then
        mv "$orig" "$orig.bak" && mv "$copy" "$orig" && say "tidy: kept the newer $orig (from the conflict copy), the other in $orig.bak"
      else
        mv "$copy" "$orig.bak" && say "tidy: kept the newer $orig, the other in $orig.bak"
      fi
    else
      left="$left$copy"$'\n'
    fi
  done < <(conflict_copies)
  if [ -n "$left" ]; then printf '%s' "$left" > "$STATE/conflicts"; else rm -f "$STATE/conflicts" "$STATE/conflicts-told"; fi
  return 0
}

tidy() {
  local cmd=${1:-auto} f orig
  case "$cmd" in
    auto)
      lock 60 || {
        echo "another sync is running; try again in a moment"
        return 1
      }
      VERBOSE=1 tidy_auto
      ;;
    list) ;;
    keep)
      [ -n "${2:-}" ] || {
        echo "usage: sync.sh tidy keep <file>   (drops every conflict copy of <file>)"
        return 2
      }
      orig=$(original_of "$2")
      while IFS= read -r f; do
        [ "$(original_of "$f")" = "$orig" ] && rm -f "$f" && echo "dropped $f"
      done < <(conflict_copies)
      ;;
    take)
      [ -f "${2:-}" ] && [ "$(original_of "$2")" != "$2" ] || {
        echo "usage: sync.sh tidy take <conflict copy>   (the copy replaces the file)"
        return 2
      }
      mv "$2" "$(original_of "$2")" && echo "$(original_of "$2") now holds the conflict copy"
      ;;
    *)
      echo "usage: sync.sh tidy [list | keep <file> | take <conflict copy>]" >&2
      return 2
      ;;
  esac
  conflict_copies | grep . > "$STATE/conflicts" || rm -f "$STATE/conflicts" "$STATE/conflicts-told"
  if [ -s "$STATE/conflicts" ]; then
    echo "conflict copies left (Syncthing kept both sides; keep yours with tidy keep <file>, or take the copy with tidy take <copy>):"
    sed 's#^#  ~/.claude-sync/#' "$STATE/conflicts"
  else
    echo "no conflict copies left"
  fi
}

# push_backup (sync.sh backup): syncthing mode, on the one place that keeps the git history: commits
# the folder as it is and pushes it. It never pulls: the remote is a backup, and anything else
# pushing to it stops here.
push_backup() {
  [ "$SYNC_MODE" = syncthing ] || {
    echo "sync.sh backup is for syncthing mode; in git mode every sync pushes already"
    return 2
  }
  git remote get-url origin > /dev/null 2>&1 || {
    fail "no remote to push the backup to: git -C ~/.claude-sync remote add origin <your private repo's URL>"
    return 1
  }
  if crypt_on && ! crypt_unlocked; then
    fail "this computer has no git-crypt key: a backup from here would push the encrypted folders in clear (sync.sh crypt unlock <key file>)"
    return 1
  fi
  git_setup
  write_stignore
  tidy_auto quiet
  commit "snapshot from $MACHINE" "committed the folder for the backup" || return 1
  timed "$NET_TIMEOUT" git fetch -q origin || {
    fail "could not reach the backup repo ($(git remote get-url origin | sed -E 's#://[^/@]*@#://#'))"
    return 1
  }
  if has_remote_main && ! git merge-base --is-ancestor origin/main HEAD; then
    fail "origin/main holds commits this backup lacks, so something else pushes there; in syncthing mode git is only this backup. See git -C ~/.claude-sync log HEAD..origin/main; to keep the folder as it is: git -C ~/.claude-sync push --force-with-lease origin HEAD:main"
    return 1
  fi
  if ahead; then
    timed "$NET_TIMEOUT" git push -q origin HEAD:main || {
      fail "could not push the backup"
      return 1
    }
    say "pushed the backup"
  else
    say "backup already up to date"
  fi
  rm -f "$STATE/error"
}

# backup_due [force]: the computer whose machine file says "gitBackup": true pushes the backup from
# its own syncs, at most every BACKUP_EVERY_MIN (or at a forced one: session start, the morning run).
BACKUP_EVERY_MIN=30
backup_due() {
  [ "$(jq -r '.gitBackup // false' "$MCONF")" = true ] || return 1
  [ "${1:-}" = force ] || [ ! -f "$STATE/backup-at" ] || [ -n "$(find "$STATE/backup-at" -mmin +"$BACKUP_EVERY_MIN" 2> /dev/null)" ] || return 1
  touch "$STATE/backup-at"
}

# bridge_tree OURS THEIRS: the tree of their merge, computed without touching the folder, so
# Syncthing never sees a half-merged file nor conflict markers. pr-watch's modify/delete conflicts
# end as rebase_resolve ends them: the deletion wins for an active record, done/ keeps its record.
bridge_tree() {
  local out rc tree f stages idx="$TMP/bridge-index"
  out=$(git merge-tree --write-tree "$1" "$2")
  rc=$?
  tree=$(printf '%s\n' "$out" | head -1)
  [ "$rc" -eq 0 ] && { echo "$tree"; return 0; }
  [ "$rc" -eq 1 ] || return 2
  rm -f "$idx"
  GIT_INDEX_FILE=$idx git read-tree "$tree" || return 2
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in pr-watch/*) ;; *) echo "$f"; return 1 ;; esac
    stages=$(printf '%s\n' "$out" | awk -v f="$f" -F '\t' 'NR == 1 { next } $0 == "" { exit } $2 == f { split($1, p, " "); printf "%s", p[3] }')
    case "$stages" in 12 | 13) ;; *) echo "$f"; return 1 ;; esac
    if [[ $f != pr-watch/done/* ]]; then GIT_INDEX_FILE=$idx git update-index --force-remove -- "$f" || return 2; fi
  done < <(printf '%s\n' "$out" | awk -F '\t' 'NR == 1 { next } $0 == "" { exit } { print $2 }' | LC_ALL=C sort -u)
  GIT_INDEX_FILE=$idx git write-tree
}

# bridge (sync.sh bridge): an always-on Syncthing node that also keeps the git remote, for the
# computers that can only use git (a work computer whose IT forbids Syncthing). Each run commits
# what Syncthing brought, merges what the git computers pushed, moves the folder forward to the
# merge (Syncthing carries it to the others) and pushes it (the git computers pull it).
bridge() {
  local theirs merged tree
  [ "$SYNC_MODE" = syncthing ] || {
    echo "sync.sh bridge is for a Syncthing node (syncMode syncthing in $MCONF)"
    return 2
  }
  git remote get-url origin > /dev/null 2>&1 || {
    fail "no git remote to bridge with: git -C ~/.claude-sync remote add origin <your private repo's URL>"
    return 1
  }
  if crypt_on && ! crypt_unlocked; then
    fail "this node has no git-crypt key: it would push the encrypted folders in clear (sync.sh crypt unlock <key file>)"
    return 1
  fi
  mkdir -p "$TMP"
  git_setup
  write_stignore
  tidy_auto quiet
  timed "$NET_TIMEOUT" git fetch -q origin || {
    fail "could not reach the git remote ($(git remote get-url origin | sed -E 's#://[^/@]*@#://#'))"
    return 1
  }
  # A git computer encrypted a folder this one does not know of yet: committing it here would
  # push its files in clear.
  theirs=$(LC_ALL=C comm -13 <(crypt_folders | LC_ALL=C sort -u) <(crypt_known))
  if [ -n "$theirs" ]; then
    fail "the git computers encrypt $(printf '%s' "$theirs" | tr '\n' ' ')which this folder does not yet; to take their encryption in: git -C ~/.claude-sync checkout origin/main -- .gitattributes, then bash sync.sh bridge"
    return 1
  fi
  commit "files found on $MACHINE (Syncthing)" "took in the files Syncthing brought" || return 1
  if has_remote_main && ! git merge-base --is-ancestor origin/main HEAD; then
    theirs=$(git rev-parse origin/main)
    if git merge-base --is-ancestor HEAD "$theirs"; then
      merged=$theirs
    else
      tree=$(bridge_tree HEAD "$theirs")
      case $? in
        0) ;;
        1)
          fail "the same file changed through Syncthing and through git ($tree). To fix: in ~/.claude-sync run git merge origin/main, resolve, commit, then bash sync.sh bridge"
          return 1
          ;;
        *)
          fail "could not merge what the git computers pushed"
          return 1
          ;;
      esac
      merged=$(git commit-tree "$tree" -p HEAD -p "$theirs" -m "chore(sync): bridge Syncthing and git on $MACHINE") || return 1
    fi
    # Only the files the git side changed are written; one Syncthing changed meanwhile stops this
    # run, and the next one commits it first.
    git merge -q --ff-only "$merged" > /dev/null 2>&1 || {
      say "a file Syncthing just brought is in the way of the merge; the next run takes it in first"
      return 0
    }
    say "brought in what the git computers pushed"
  fi
  if ahead; then
    timed "$NET_TIMEOUT" git push -q origin HEAD:main || {
      fail "could not push to the git remote"
      return 1
    }
    say "pushed for the git computers"
  fi
  rm -f "$STATE/error"
}

sync_once() {
  if [ -f "$STATE/log" ] && [ "$(wc -c < "$STATE/log")" -gt 200000 ]; then
    tail -n 300 "$STATE/log" > "$STATE/log.tmp" && mv "$STATE/log.tmp" "$STATE/log"
  fi
  [ "${1:-}" = force ] && MCP_NOW=1 SCAN_NOW=1
  backup_only && return 1
  git_setup
  recover_rebase || return 1
  if [ "$SYNC_MODE" = syncthing ]; then
    write_stignore
    tidy_auto quiet
    absorb || return 1
  fi
  catch_up || return 1
  heal_memory || return 1
  capture || return 1
  commit || return 1
  if [ "$SYNC_MODE" = git ]; then
    remote_sync "${1:-}" || return 1
  else
    rm -f "$STATE/error"
    if backup_due "${1:-}"; then
      if (push_backup); then
        rm -f "$STATE/backup-warn"
      else
        echo "the git backup failed: $(cat "$STATE/error" 2> /dev/null)" > "$STATE/backup-warn"
        rm -f "$STATE/error"
      fi
    fi
  fi
  mark_applied
  apply_local || return 1
  if [ "${1:-}" = force ]; then date +%Y-%m-%d > "$STATE/fresh-day"; fi
  if [ "$CHANGED" -eq 0 ] && [ -n "${VERBOSE:-}" ]; then echo "already up to date"; fi
  return 0
}

# frontmatter FILE KEY: prints KEY's value from FILE's YAML front matter.
frontmatter() {
  awk -v k="$2" '{ sub(/\r$/, "") }
    NR == 1 && $0 != "---" { exit }
    NR > 1 && $0 == "---" { exit }
    NR > 1 { i = index($0, ":"); if (substr($0, 1, i - 1) == k) { v = substr($0, i + 1); sub(/^ +/, "", v); print v; exit } }' "$1"
}

start() {
  local notes="" sent="" err="" hint="" clash="" f from for st
  for f in handoffs/*.md; do
    [ -f "$f" ] || continue
    from=$(frontmatter "$f" from)
    for=$(frontmatter "$f" for)
    st=$(frontmatter "$f" status)
    if [ "$from" = "$MACHINE" ]; then
      [ -n "$st" ] && sent="$sent
- $st on $(frontmatter "$f" run_by) · $(frontmatter "$f" title) → ~/.claude-sync/$f"
      continue
    fi
    # A note for another computer, or one this computer runs by itself, is not for picking up.
    [ -n "$for" ] && [ "$for" != "$MACHINE" ] && continue
    [ -n "$for" ] && [ -n "$(frontmatter "$f" run)" ] && continue
    notes="$notes
- $(frontmatter "$f" date) · from ${from:-?} · $(frontmatter "$f" title) → ~/.claude-sync/$f"
  done
  [ -n "$sent" ] && notes="$notes${notes:+

}Handoffs this computer sent to run elsewhere, with their status (handoff skill: a needs-you one waits for the user's answer, given with handoff.sh reply; a done one is closed with handoff.sh done once the user has seen its report):$sent"
  if [ -f "$STATE/error" ]; then
    err="last failed: $(cat "$STATE/error")"
    grep -q 'same file changed' "$STATE/error" && hint="First check that it still fails (bash ~/.claude-sync/sync.sh status; a later sync may have settled it). If it does, hand the investigation to a subagent: for each file, find which machine made each side (git log on HEAD and origin/main, the commit subjects name the machine) and what each change does. The subagent resolves what has a clear answer (independent additions on both sides, a generated or state file such as inventory/ or pr-watch/, one side an older copy of the other), finishes the rebase and runs bash sync.sh install. Only conflicts that need a choice (both sides changed the same setting or text differently) come back to the main conversation, with both versions and a recommendation, for the user to decide."
    cp "$STATE/error" "$STATE/told"
  elif [ -f "$STATE/warn" ]; then
    err="warning: $(cat "$STATE/warn")"
  elif [ "$SYNC_MODE" = git ] && crypt_locked; then
    err=$(crypt_told)
  fi
  # Conflict copies tidy could not merge: each told once.
  if [ "$SYNC_MODE" = syncthing ] && [ -n "$(conflict_copies | head -1)" ] && lock 0 2> /dev/null; then
    tidy_auto quiet
    unlock
  fi
  [ -f "$STATE/conflicts-told" ] || : > "$STATE/conflicts-told"
  if [ -s "$STATE/conflicts" ] && grep -qvxF -f "$STATE/conflicts-told" "$STATE/conflicts"; then
    cat "$STATE/conflicts" "$STATE/conflicts-told" | LC_ALL=C sort -u > "$STATE/conflicts-told.tmp" && mv "$STATE/conflicts-told.tmp" "$STATE/conflicts-told"
    clash="Syncthing kept both sides of files changed on two computers before they met, and the sync could not merge them (show the user both versions, then run the command for the side they keep):$(awk '{ printf "\n- ~/.claude-sync/%s", $0 }' "$STATE/conflicts")
To keep the file and drop the copy: bash ~/.claude-sync/sync.sh tidy keep <file>. To take the copy instead: bash ~/.claude-sync/sync.sh tidy take <copy>."
  fi
  rm -f "$STATE/pending"
  spawn force
  [ -n "$notes$err$clash" ] || return 0
  jq -n --arg notes "$notes" --arg err "$err" --arg hint "$hint" --arg clash "$clash" '
    (if $notes == "" then "" elif ($notes | startswith("Handoffs this computer sent")) then $notes
      else "Open handoff notes written on another machine. If the user wants to continue one, use the handoff skill." + $notes end) as $ctx
    | (if $err != "" then "The Claude config sync (~/.claude-sync) " + $err + (if $hint != "" then "\n" + $hint else "" end) else "" end) as $why
    | {hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: ([$ctx, $clash, $why] | map(select(. != "")) | join("\n\n"))}}
    + (if $err != "" then {systemMessage: ("⚠️ Claude config sync " + $err)} else {} end)'
}

status() {
  echo "machine: $MACHINE"
  echo "dev dir: $DEV_DIR ($(repos | wc -l | tr -d ' ') repos)"
  echo "memory:  $MEMORY"
  echo "mode:    $SYNC_MODE"
  echo "commit:  $(git log -1 --format='%h %cr: %s')"
  if [ "$SYNC_MODE" = git ]; then
    echo "to push: $(git rev-list --count origin/main..HEAD 2> /dev/null || echo 'all') commit(s)"
  elif git remote get-url origin > /dev/null 2>&1; then
    echo "backup:  origin/main $(git rev-list --count origin/main..HEAD 2> /dev/null || echo 'all') commit(s) behind this snapshot, as last fetched"
  fi
  if [ -s "$STATE/conflicts" ]; then echo "conflicts: $(grep -c . "$STATE/conflicts") copies left (bash ~/.claude-sync/sync.sh tidy)"; fi
  if [ -f "$STATE/error" ]; then echo "error:   $(cat "$STATE/error")"; else echo "error:   none"; fi
  if [ -f "$STATE/warn" ]; then echo "warning: $(cat "$STATE/warn")"; fi
  if crypt_on; then echo "crypt:   $(crypt_folders | tr '\n' ' ')($(crypt_unlocked && echo unlocked || echo LOCKED))"; fi
  if [ -f "$STATE/pending" ]; then echo "pending: a background sync has not finished since $(ls -l "$STATE/pending" | awk '{print $6, $7, $8}')"; fi
  [ -f "$STATE/log" ] && { echo "--- last log lines"; tail -n 8 "$STATE/log"; }
  return 0
}

backup() {
  local p id root r f
  BACKUP="$CLAUDE/backups/before-sync-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP"
  for p in $PATHS settings.json; do
    if [ -e "$CLAUDE/$p" ]; then cp -Rp "$CLAUDE/$p" "$BACKUP/"; fi
  done
  if [ -d "$MEMORY" ]; then cp -Rp "$MEMORY" "$BACKUP/memory"; fi
  if [ -f "$CLAUDE_JSON" ]; then cp -p "$CLAUDE_JSON" "$BACKUP/claude.json"; fi
  while read -r id root r; do
    while IFS= read -r f; do
      mkdir -p "$BACKUP/repos/$id/$(dirname "$f")" && cp -p "$r/$f" "$BACKUP/repos/$id/$f"
    done < <(repo_files "$r")
  done < <(repos)
  while IFS= read -r f; do
    mkdir -p "$BACKUP/folders/$(dirname "$f")" && cp -p "$DEV_DIR/$f" "$BACKUP/folders/$f"
  done < <(folder_files)
  while IFS=$'\t' read -r f p; do
    mkdir -p "$BACKUP/$f" && cp -Rp "$(memory_dir "$p")/." "$BACKUP/$f/"
  done < <(local_memories)
}

install() {
  [ -f claude/CLAUDE.md ] || {
    fail "the repo has no config yet (run init on the machine that has it)"
    return 1
  }
  backup_only && return 1
  backup
  git_setup
  if [ "$SYNC_MODE" = syncthing ]; then
    write_stignore
    commit "files found on $MACHINE (Syncthing)" "took in the files Syncthing brought" || return 1
  fi
  MCP_NOW=1 SCAN_NOW=1
  apply 1000000 || return 1
  mark_applied
  apply_local || return 1
  say "installed the synced config into $CLAUDE (previous files saved in $BACKUP)"
}

# A hand-made settings.shared.json is kept and settings.json rebuilt from it;
# without one, this machine's settings become the shared ones.
init() {
  [ ! -f claude/CLAUDE.md ] || {
    fail "the repo already has a config; use install"
    return 1
  }
  backup
  git_setup
  mirror capture "$CLAUDE" claude "$PATHS" || return 1
  if [ -d "$MEMORY" ]; then mirror capture "$MEMORY" memory "." || return 1; fi
  if [ -f settings.shared.json ]; then apply_settings; else capture_settings; fi || return 1
  capture_mcp mcp "$STATE/mcp-seen.json" || return 1
  capture_repos || return 1
  capture_folders || return 1
  capture_memories || return 1
  commit
  say "saved this machine's config in the repo (previous files saved in $BACKUP)"
}

case "${1:-}" in
  start)
    [ -t 0 ] || cat > /dev/null
    start
    exit 0
    ;;
  run) run "${2:-}" ;;
  now) VERBOSE=1 run force 60 ;;
  fresh) fresh "${2:-60}" ;;
  morning) morning ;;
  daily) daily ;;
  status) status ;;
  install)
    VERBOSE=1
    lock 60 && install
    ;;
  init)
    VERBOSE=1
    lock 60 && init
    ;;
  crypt)
    shift
    crypt "$@"
    ;;
  tidy)
    shift
    tidy "$@"
    ;;
  backup)
    VERBOSE=1
    lock 60 && push_backup
    ;;
  bridge)
    [ -t 1 ] && VERBOSE=1
    lock 60 && bridge
    ;;
  stignore)
    write_stignore
    echo "wrote ~/.claude-sync/.stignore"
    ;;
  *)
    echo "usage: sync.sh start|bg|now|fresh|morning|daily|status|install|init|crypt|tidy|backup|bridge|stignore" >&2
    exit 2
    ;;
esac
