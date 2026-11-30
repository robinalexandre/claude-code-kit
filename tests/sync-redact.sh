#!/bin/bash
# The secrets of a synced text file are masked in the sync repo, its code is not: a type
# annotation after a secret-looking name (_TOKEN: list[str] = []) stays as written, a value is
# masked, and the computer's own file keeps its values. bash tests/sync-redact.sh
set -u
KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
[ -n "${KEEP:-}" ] && echo "work folder kept: $WORK" || trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home" GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME/.claude/skills/demo" "$HOME/dev"
git config --global user.email t@example.com
git config --global user.name t
fails=0
check() {
  if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}

git init -q --bare -b main "$WORK/remote.git" 2> /dev/null || { git init -q --bare "$WORK/remote.git" && git -C "$WORK/remote.git" symbolic-ref HEAD refs/heads/main; }
A="$WORK/a"
git clone -q "$WORK/remote.git" "$A" 2> /dev/null
echo mac > "$A/.machine"
mkdir -p "$A/machines"
printf '{"devDir": "%s"}\n' "$HOME/dev" > "$A/machines/mac.json"
cp "$KIT"/sync/*.sh "$KIT/sync/.gitattributes" "$KIT/sync/.gitignore" "$A/"
git -C "$A" add -A && git -C "$A" commit -qm "first" && git -C "$A" push -q origin HEAD:main

F="$HOME/.claude/skills/demo/demo.py"
printf '%s\n' \
  '_GITHUB_TOKEN: list[str] = []' \
  'client_secret: str = ""' \
  'token = get_token()' \
  'password = "hunter2"' \
  'api_key: abcdef123456' \
  '# Token exchange untested; Basic authentication only' \
  'curl -H "X-Auth: Bearer abc.DEF123_xyz"' \
  'open /connect?customToken=<firebase custom token> or ?oauth_token=...' \
  'curl -H "Authorization2: Bearer abcdefghijklmnopqrstuvwxyzabcdef"' \
  'token=<x>hunter3 and secret=...hunter4' \
  '# POST with `X-Atlassian-Token: no-check`, then stop' \
  'secret = {' \
  '    self.token = token' \
  '    token: str' \
  '_URL_PASSWORD = r"((?:[^\s@\"]|@)+)"' \
  'password = b"hunter5"' \
  '    separator, count, secret = columns' \
  '    log(f"could not record it next to the token: {error}")' \
  'user, password = "hunter6", "x"' \
  'password=password!hunter7' \
  'token: {a}hunter8' \
  'user: bob, password = hunter9' \
  'user, api_key = sk_live_abcdefghijklmnop1234' \
  'user, password = hunter2024' > "$F"
cp "$F" "$WORK/original.py"
bash "$A/sync.sh" now > /dev/null 2>&1
S="$A/claude/skills/demo/demo.py"
check "the file is synced" '[ -f "$S" ]'
check "a generic type annotation is kept" 'grep -qxF "_GITHUB_TOKEN: list[str] = []" "$S"'
check "an annotation with a default is kept" 'grep -qxF "client_secret: str = \"\"" "$S"'
check "a function call is kept" 'grep -qxF "token = get_token()" "$S"'
check "a quoted value is masked" 'grep -qxF "password = \"__SECRET__\"" "$S" && ! grep -q hunter2 "$S"'
check "a bare value is masked" 'grep -qxF "api_key: __SECRET__" "$S"'
check "words after Token or Basic are kept" 'grep -qxF "# Token exchange untested; Basic authentication only" "$S"'
check "a bearer token is masked" 'grep -qxF "curl -H \"X-Auth: Bearer __SECRET__\"" "$S"'
check "placeholders are kept" 'grep -qxF "open /connect?customToken=<firebase custom token> or ?oauth_token=..." "$S"'
check "a letters-only bearer token is masked" '! grep -q abcdefghijklmnopqrstuvwxyzabcdef "$S"'
check "a placeholder glued to a value does not hide it" '! grep -qE "hunter3|hunter4" "$S"'
check "a known word in inline code is kept" 'grep -qxF "# POST with \`X-Atlassian-Token: no-check\`, then stop" "$S"'
check "a literal opened at the end of its line is kept" 'grep -qxF "secret = {" "$S"'
check "a variable named after the setting is kept" 'grep -qxF "    self.token = token" "$S"'
check "a bare type annotation is kept" 'grep -qxF "    token: str" "$S"'
check "a regular expression is kept" 'grep -qxF "_URL_PASSWORD = r\"((?:[^\\s@\\\"]|@)+)\"" "$S"'
check "a prefixed string is masked, its prefix kept" 'grep -qxF "password = b\"__SECRET__\"" "$S" && ! grep -q hunter5 "$S"'
check "a tuple unpacked from a variable is kept" 'grep -qxF "    separator, count, secret = columns" "$S"'
check "an f-string field is kept" 'grep -qxF "    log(f\"could not record it next to the token: {error}\")" "$S"'
check "a literal in a tuple is masked" '! grep -q hunter6 "$S"'
check "a value that only starts with the name is masked" '! grep -q hunter7 "$S"'
check "a value that only starts with a field is masked" '! grep -q hunter8 "$S"'
check "a pair in prose is masked" '! grep -q hunter9 "$S"'
check "a known token in a tuple line is masked" '! grep -q sk_live_abcdefghijklmnop1234 "$S"'
check "a value with a run of digits in a tuple line is masked" '! grep -q hunter2024 "$S"'
check "the local file keeps its values" 'cmp -s "$F" "$WORK/original.py"'

echo "$fails problem(s)"
exit $((fails > 0))
