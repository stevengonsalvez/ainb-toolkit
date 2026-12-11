#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# cm-post.sh (test): stub gh and a stub fleet CLI record their argv. A banned character (the default em-dash, or the
# configured list) is refused before any gh or CLI call; a clean text is posted with the own prefix, optionally sent to a
# lane terminal, and one state line is appended; a failed post logs nothing; a failed send keeps the post and exits 1;
# a credential-shaped text, a foreign repo and bad arguments are refused. Touches nothing outside a mktemp dir.
#
#   scripts/test/cm-post.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_POST_BANNED PLUGLY_CLI_COMMAND
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-post.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME" "$ROOT/bin"
GHLOG="$ROOT/gh.log"; CLILOG="$ROOT/cli.log"; BODYLOG="$ROOT/body.log"; HEAD1="$(printf '1%.0s' $(seq 1 40))"; HEAD2="$(printf '2%.0s' $(seq 1 40))"
cat > "$ROOT/bin/gh" <<STUB
#!/usr/bin/env bash
case "\$*" in "api repos/AcmeOrg/acme-app/pulls/"*" --jq .head.sha") echo "\${STUB_HEAD:-$HEAD1}"; exit 0 ;; esac
printf '%s\n' "\$*" >> "$GHLOG"
for a in "\$@"; do case "\$a" in body=@*) { cat "\${a#body=@}"; printf '\n--END--\n'; } >> "$BODYLOG" ;; esac; done
[ -z "\${STUB_GH_FAIL:-}" ] || { echo "HTTP 500" >&2; exit 1; }
case "\$*" in *--paginate*) cat "\${STUB_COMMENTS:-/dev/null}"; exit 0 ;; esac
printf '{"id":4242,"html_url":"https://example.test/c/4242"}\n'
STUB
cat > "$ROOT/bin/plugly-stub" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CLILOG"
[ -z "\${STUB_CLI_FAIL:-}" ] || exit 1
echo '{"ok":true}'
STUB
chmod +x "$ROOT/bin/gh" "$ROOT/bin/plugly-stub"
export PATH="$ROOT/bin:$PATH" PLUGLY_CLI_COMMAND="$ROOT/bin/plugly-stub"
CFG="$ROOT/config.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "[cm] "\n'; } > "$CFG"
export CM_CONFIG="$CFG" CM_TEST=1   # the fixture declares no github.only_repos: only a test run may match repos without one
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
P="$SCRIPTS/cm-post.sh"
LOG="$CM_HOME/posts.log"
calls() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
EM=$'\xe2\x80\x94'

echo "--- the banned character refuses before any call"
"$P" comment acme-app 12 "all gates green $EM ready" --send lane-handle >/dev/null 2>&1; RC=$?
check "the default em-dash: exit 2, no gh call, no CLI call, no state line" '[ "$RC" = 2 ] && [ "$(calls "$GHLOG")" = 0 ] && [ "$(calls "$CLILOG")" = 0 ] && [ ! -e "$LOG" ]'
OUT="$("$P" comment acme-app 12 "a $EM b" 2>&1)"
check "the message names the setting" 'printf "%s" "$OUT" | grep -q "post.banned_chars"'
check "a stdin text is checked too" 'printf "a $EM b" | "$P" comment acme-app 12 - >/dev/null 2>&1; [ "$?" = 2 ] && [ "$(calls "$GHLOG")" = 0 ]'
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  banned_chars: ["#", "\\u00a7"]\n'; } > "$ROOT/bans.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  banned_chars: []\n'; } > "$ROOT/off.yaml"
check "a configured list replaces the default: # is refused before any call" 'CM_CONFIG="$ROOT/bans.yaml" "$P" comment acme-app 12 "see #5" >/dev/null 2>&1; A=$?; [ "$A" = 2 ] && [ "$(calls "$GHLOG")" = 0 ]'
check "with that list the em-dash is no longer banned" 'CM_CONFIG="$ROOT/bans.yaml" "$P" comment acme-app 12 "a $EM b" >/dev/null 2>&1; [ "$?" = 0 ] && [ "$(calls "$GHLOG")" = 1 ]'
: > "$GHLOG"; rm -f "$LOG"
check "env CM_POST_BANNED (one character per line) beats the config" 'CM_POST_BANNED="~" "$P" comment acme-app 12 "a ~ b" >/dev/null 2>&1; [ "$?" = 2 ] && [ "$(calls "$GHLOG")" = 0 ]'
check "an empty list turns the check off" 'CM_CONFIG="$ROOT/off.yaml" "$P" comment acme-app 12 "a $EM b" >/dev/null 2>&1; [ "$?" = 0 ] && [ "$(calls "$GHLOG")" = 1 ]'
: > "$GHLOG"; rm -f "$LOG"

echo "--- a clean post"
OUT="$("$P" comment acme-app 12 "gates green at the head, ready for review" 2>&1)"; RC=$?
check "exit 0, one gh call to the issue comments endpoint, the prefixed body read from a file and NOT on the command line" '[ "$RC" = 0 ] && [ "$(calls "$GHLOG")" = 1 ] && grep -q "^api -X POST repos/AcmeOrg/acme-app/issues/12/comments -F body=@" "$GHLOG" && ! grep -q "gates green" "$GHLOG" && grep -qx "\[cm\] gates green at the head, ready for review" "$BODYLOG"'
check "no CLI call without --send" '[ "$(calls "$CLILOG")" = 0 ]'
check "one state line: time, repo#number, comment id, sent=none" '[ "$(calls "$LOG")" = 1 ] && grep -Eq "^[0-9T:Z-]+ comment acme-app#12 id=4242 sent=none$" "$LOG"'
: > "$GHLOG"
OUT="$(printf 'line one\nline two\n' | "$P" comment acme-app 13 - --send lane-handle 2>&1)"; RC=$?
check "stdin text with --send: posted, and one terminal send of the fixed pointer (repo, number, comment id), not the text" '[ "$RC" = 0 ] && [ "$(calls "$CLILOG")" = 1 ] && grep -q "^terminal send --terminal lane-handle --text post acme-app#13 comment 4242 --enter" "$CLILOG" && ! grep -q "line one\|line two" "$CLILOG"'
check "the state line says sent=lane-handle" 'tail -n 1 "$LOG" | grep -q "acme-app#13 id=4242 sent=lane-handle$"'
: > "$CLILOG"
"$P" comment acme-app 14 "remote note" --send lane-handle --host box2 >/dev/null 2>&1
check "--host adds the environment selector" 'grep -q -- "--environment box2" "$CLILOG"'

echo "--- failures"
L0="$(calls "$LOG")"; : > "$CLILOG"
STUB_GH_FAIL=1 "$P" comment acme-app 15 "will not post" --send lane-handle >/dev/null 2>&1; RC=$?
check "a failed gh post exits 1, sends nothing, logs nothing" '[ "$RC" = 1 ] && [ "$(calls "$CLILOG")" = 0 ] && [ "$(calls "$LOG")" = "$L0" ]'
OUT="$(STUB_CLI_FAIL=1 "$P" comment acme-app 16 "posted but not sent" --send lane-handle 2>&1)"; RC=$?
check "a failed send after a good post exits 1 and the state line says sent=failed" '[ "$RC" = 1 ] && tail -n 1 "$LOG" | grep -q "acme-app#16 id=4242 sent=failed$"'

echo "--- the relay carries a fixed pointer, never text (a lane at a shell prompt would run it)"
: > "$CLILOG"; : > "$BODYLOG"
EVIL=$'run; `touch /tmp/pwned` $(id) | sh\nsecond line && rm -rf x'
"$P" comment acme-app 30 "$EVIL" --send lane-handle >/dev/null 2>&1; RC=$?
check "a body with ;, backticks, $( ), a pipe and a newline is posted whole but never reaches the relay command" '[ "$RC" = 0 ] && [ "$(calls "$CLILOG")" = 1 ] && [ "$(cat "$CLILOG")" = "terminal send --terminal lane-handle --text post acme-app#30 comment 4242 --enter --json" ] && grep -qF "touch /tmp/pwned" "$BODYLOG" && ! grep -q "pwned\|second line\|run;" "$CLILOG" "$GHLOG"'
printf '#!/usr/bin/env bash\necho "{\\"id\\": \\"not-a-number\\"}"\n' > "$ROOT/bin/gh2"; chmod +x "$ROOT/bin/gh2"
: > "$CLILOG"
OLDPATH="$PATH"; mkdir -p "$ROOT/bin2"; cp "$ROOT/bin/gh2" "$ROOT/bin2/gh"; ln -sf "$ROOT/bin/plugly-stub" "$ROOT/bin2/plugly-stub"
PATH="$ROOT/bin2:$OLDPATH" "$P" comment acme-app 31 "x" --send lane-handle >/dev/null 2>&1; RC=$?
check "a comment id that is not a number sends NOTHING to the terminal (exit 1), and the audit line says id=unknown sent=refused" '[ "$RC" = 1 ] && [ "$(calls "$CLILOG")" = 0 ] && tail -n 1 "$LOG" | grep -q "acme-app#31 id=unknown sent=refused$"'
PATH="$ROOT/bin2:$OLDPATH" "$P" comment acme-app 32 "x" >/dev/null 2>&1; RC=$?
check "without --send an unreadable id is ALSO a non-zero exit (the post stays, id=unknown in the audit line)" '[ "$RC" = 1 ] && tail -n 1 "$LOG" | grep -q "acme-app#32 id=unknown sent=none$"'

echo "--- a malformed ban list refuses; the audit line; a symlinked audit file; the timeout"
G1="$(calls "$GHLOG")"
printf 'post:\n  banned_chars: "x"\n' > "$ROOT/b1.tail"; printf 'post:\n  banned_chars: [1, 2]\n' > "$ROOT/b2.tail"; printf 'post:\n  banned_chars: {a: b}\n' > "$ROOT/b3.tail"
for n in 1 2 3; do { cat "$HERE/fixtures/config.test.yaml"; cat "$ROOT/b$n.tail"; } > "$ROOT/b$n.yaml"; done
CM_CONFIG="$ROOT/b1.yaml" "$P" comment acme-app 12 "plain" >/dev/null 2>&1; A=$?
CM_CONFIG="$ROOT/b2.yaml" "$P" comment acme-app 12 "plain" >/dev/null 2>&1; B=$?
CM_CONFIG="$ROOT/b3.yaml" "$P" comment acme-app 12 "plain" >/dev/null 2>&1; C=$?
check "a scalar, a list of numbers and a map as post.banned_chars all refuse (exit 2), nothing posted" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$(calls "$GHLOG")" = "$G1" ]'
L1="$(calls "$LOG")"
"$P" comment acme-app 32 "audited" >/dev/null 2>&1
check "every successful post writes one audit line" '[ "$(calls "$LOG")" = $((L1 + 1)) ] && tail -n 1 "$LOG" | grep -q "acme-app#32 id=4242 sent=none$"'
"$P" comment acme-app 33 "audited and relayed" --send lane-handle >/dev/null 2>&1
STUB_CLI_FAIL=1 "$P" comment acme-app 34 "send fails" --send lane-handle >/dev/null 2>&1
check "a failed send still leaves its audit line, with sent=failed" 'tail -n 1 "$LOG" | grep -q "acme-app#34 id=4242 sent=failed$" && [ "$(calls "$LOG")" = $((L1 + 3)) ]'
G2="$(calls "$GHLOG")"; mv "$LOG" "$ROOT/posts.real"; ln -s "$ROOT/posts.real" "$LOG"
"$P" comment acme-app 35 "through a symlink" >/dev/null 2>&1; RC=$?
check "an audit file that is a symlink refuses before anything is posted" '[ "$RC" = 1 ] && [ "$(calls "$GHLOG")" = "$G2" ]'
rm -f "$LOG"; mv "$ROOT/posts.real" "$LOG"
G3="$(calls "$GHLOG")"
CM_GH_TIMEOUT=0 "$P" comment acme-app 36 "x" >/dev/null 2>&1; A=$?
CM_GH_TIMEOUT=abc "$P" comment acme-app 36 "x" >/dev/null 2>&1; B=$?
CM_GH_TIMEOUT=-5 "$P" comment acme-app 36 "x" >/dev/null 2>&1; C=$?
check "a zero, non-numeric or negative CM_GH_TIMEOUT exits 2 before any call" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$(calls "$GHLOG")" = "$G3" ]'
mv "$LOG" "$ROOT/posts.keep"; mkdir "$LOG"
"$P" comment acme-app 37 "audit cannot be written" >/dev/null 2>&1; RC=$?
check "an audit line that cannot be written exits 1 (the post is kept, the failure is not silent)" '[ "$RC" = 1 ]'
rmdir "$LOG"; mv "$ROOT/posts.keep" "$LOG"

echo "--- the pointer never carries the prefix (round 2 fix 1)"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "[x]; touch pwned #"\n'; } > "$ROOT/evilprefix.yaml"
: > "$CLILOG"
CM_CONFIG="$ROOT/evilprefix.yaml" "$P" comment acme-app 50 "plain text" --send lane-handle >/dev/null 2>&1; RC=$?
check "a prefix with a glob and a semicolon is posted in the comment but NEVER typed into the terminal: the pointer is a fixed literal plus repo, number and id" '[ "$RC" = 0 ] && [ "$(cat "$CLILOG")" = "terminal send --terminal lane-handle --text post acme-app#50 comment 4242 --enter --json" ] && ! grep -q "touch\|\[x\]\|;" "$CLILOG"'

echo "--- a ban list of the wrong type refuses (round 2 fix 5)"
G5="$(calls "$GHLOG")"; RCS=""
for v in false true 0 null '""' '{a: b}' '[1]' '[[x]]' '"x"'; do
  { cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  banned_chars: %s\n' "$v"; } > "$ROOT/badban.yaml"
  CM_CONFIG="$ROOT/badban.yaml" "$P" comment acme-app 12 "plain" >/dev/null 2>&1; RCS="$RCS$? "
done
check "a boolean, a number, null, an empty or plain string, a map and a list holding a non-string all refuse (exit 2), nothing posted" '[ "$RCS" = "2 2 2 2 2 2 2 2 2 " ] && [ "$(calls "$GHLOG")" = "$G5" ]'
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  other_key: 1\n'; } > "$ROOT/nokey.yaml"
check "no banned_chars key at all still means the default (em-dash banned)" 'CM_CONFIG="$ROOT/nokey.yaml" "$P" comment acme-app 12 "a $EM b" >/dev/null 2>&1; [ "$?" = 2 ] && [ "$(calls "$GHLOG")" = "$G5" ]'

echo "--- a lane posts its own line with --no-prefix"
: > "$BODYLOG"
"$P" comment acme-app 40 --no-prefix "in-session review: /review APPROVED at 0123456789012345678901234567890123456789" >/dev/null 2>&1; RC=$?
check "--no-prefix: the line is posted exactly as given, no prefix" '[ "$RC" = 0 ] && [ "$(head -n 1 "$BODYLOG")" = "in-session review: /review APPROVED at 0123456789012345678901234567890123456789" ]'
G4="$(calls "$GHLOG")"
"$P" comment acme-app 40 --no-prefix "a $EM b" >/dev/null 2>&1; A=$?
check "--no-prefix still refuses a banned character before any call" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = "$G4" ]'

echo "--- refusals"
G0="$(calls "$GHLOG")"
TOK="ghp_$(printf 'a%.0s' $(seq 1 36))"   # built at run time: no token-shaped literal in the file
"$P" comment acme-app 17 "token $TOK" >/dev/null 2>&1; A=$?
"$P" comment "mirror-x" 17 "text" >/dev/null 2>&1; B=$?
"$P" comment "bad repo" 17 "text" >/dev/null 2>&1; C=$?
"$P" comment acme-app seventeen "text" >/dev/null 2>&1; D=$?
"$P" comment acme-app 17 "" >/dev/null 2>&1; E=$?
"$P" post acme-app 17 "text" >/dev/null 2>&1; F=$?
check "a credential-shaped text exits 3; an excluded repo, a bad repo, a bad number, an empty text and a wrong subcommand exit 2" '[ "$A" = 3 ] && [ "$B" = 2 ] && [ "$C" = 2 ] && [ "$D" = 2 ] && [ "$E" = 2 ] && [ "$F" = 2 ]'
check "none of them reached gh" '[ "$(calls "$GHLOG")" = "$G0" ]'

echo "--- ready: no ready call without a fresh clean receipt"
RCP="$CM_HOME/receipts"; mkdir -p "$RCP"
receipt() { # $1 = step, $2 = clean (true|false), $3 = age in seconds, $4 = pull request number (default 20), $5 = head (default HEAD1)
  local n="${4:-20}" h="${5:-$HEAD1}"
  jq -n --arg s "$1" --argjson c "$2" --argjson at "$(( $(date +%s) - $3 ))" --arg k "acmeorg/acme-app#$n" --arg h "$h" \
    '{version: 1, step: $s, key: $k, head: $h, at: $at, clean: $c, checks: [{name: "c", ok: $c}], parity: {ok: $c, lines: []}}' > "$RCP/$1.acmeorg_acme-app_$n.json"
}
: > "$GHLOG"; : > "$CLILOG"; L0="$(calls "$LOG")"
"$P" ready acme-app 20 --step cutover "ready for review" --send lane-handle >/dev/null 2>&1; A=$?
check "no receipt: exit 2, nothing posted, nothing sent, no state line" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = 0 ] && [ "$(calls "$CLILOG")" = 0 ] && [ "$(calls "$LOG")" = "$L0" ]'
receipt cutover false 10
OUT="$("$P" ready acme-app 20 --step cutover "ready for review" 2>&1)"; A=$?
check "a red receipt: exit 2, nothing posted, the reason says red" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = 0 ] && printf "%s" "$OUT" | grep -q "is red"'
receipt cutover true 7200
"$P" ready acme-app 20 --step cutover "ready for review" >/dev/null 2>&1; A=$?
check "a clean but stale receipt (2 hours): exit 2, nothing posted" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = 0 ]'
receipt other true 10
"$P" ready acme-app 20 --step cutover "ready for review" >/dev/null 2>&1; A=$?
check "a clean receipt for another step does not count" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = 0 ]'
receipt cutover true 10
"$P" ready acme-app 20 --step cutover "ready for review, gates green" >/dev/null 2>&1; A=$?
check "a fresh clean receipt: posted with the prefix, one state line of kind ready" '[ "$A" = 0 ] && [ "$(calls "$GHLOG")" = 1 ] && grep -qx "\[cm\] ready for review, gates green" "$BODYLOG" && tail -n 1 "$LOG" | grep -Eq " ready acme-app#20 id=4242 sent=none$"'
"$P" ready acme-app 20 "no step given" >/dev/null 2>&1; A=$?
"$P" comment acme-app 20 --step cutover "a comment with a step" >/dev/null 2>&1; B=$?
check "ready without --step and comment with --step are both exit 2" '[ "$A" = 2 ] && [ "$B" = 2 ]'
receipt cutover true 10
"$P" ready acme-app 20 --step cutover "banned $EM text" >/dev/null 2>&1; A=$?
check "a fresh receipt does not bypass the banned-character check" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = 1 ]'

echo "--- a receipt is bound to its pull request and head"
rm -f "$RCP"/*.json; receipt cutover true 10 21; G6="$(calls "$GHLOG")"
"$P" ready acme-app 20 --step cutover "ready" >/dev/null 2>&1; A=$?
check "a clean fresh receipt for ANOTHER pull request (#21) does not let #20 through" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = "$G6" ]'
rm -f "$RCP"/*.json; receipt cutover true 10 20 "$HEAD2"
"$P" ready acme-app 20 --step cutover "ready" >/dev/null 2>&1; A=$?
check "a clean fresh receipt for an OLDER head does not let the current head through" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = "$G6" ]'
rm -f "$RCP"/*.json; receipt cutover true 10 20
STUB_HEAD="$HEAD2" "$P" ready acme-app 20 --step cutover "ready" >/dev/null 2>&1; A=$?
check "the head moved on after the receipt: refused" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = "$G6" ]'
rm -f "$RCP"/*.json; printf '{"step":"cutover","at":%s,"clean":true}' "$(date +%s)" > "$RCP/cutover.acmeorg_acme-app_20.json"
"$P" ready acme-app 20 --step cutover "ready" >/dev/null 2>&1; A=$?
check "a hand-written receipt {step, at, clean: true} does not let it through" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = "$G6" ]'
rm -f "$RCP"/*.json; receipt cutover true 10 20
"$P" ready acme-app 20 --step cutover "ready, matching receipt" >/dev/null 2>&1; A=$?
check "a receipt for this repo, number and head lets it through" '[ "$A" = 0 ] && [ "$(calls "$GHLOG")" = $((G6 + 1)) ]'

echo "--- the go line is the owner's act"
G0="$(calls "$GHLOG")"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "[cm] "\ngo_line:\n  thread: "acme-app#99"\n  pattern: "^(go|approved)([ .!]|$)"\n'; } > "$ROOT/go.yaml"
CM_CONFIG="$ROOT/go.yaml" "$P" comment acme-app 99 "go" >/dev/null 2>&1; A=$?
CM_CONFIG="$ROOT/go.yaml" "$P" comment acme-app 99 "  Approved. ship it" >/dev/null 2>&1; B=$?
check "a go line on the approval thread is refused (any case, padded): exit 2, nothing posted" '[ "$A" = 2 ] && [ "$B" = 2 ] && [ "$(calls "$GHLOG")" = "$G0" ]'
CM_CONFIG="$ROOT/go.yaml" "$P" comment acme-app 99 "status: gates green, waiting for the owner's go" >/dev/null 2>&1; A=$?
CM_CONFIG="$ROOT/go.yaml" "$P" comment acme-app 98 "go" >/dev/null 2>&1; B=$?
check "status text on the thread and a go on another thread are posted" '[ "$A" = 0 ] && [ "$B" = 0 ] && [ "$(calls "$GHLOG")" = $((G0 + 2)) ]'
G7="$(calls "$GHLOG")"
CM_GO_LINE_THREAD= CM_GO_LINE_PATTERN= CM_CONFIG="$ROOT/go.yaml" "$P" comment acme-app 99 "go" >/dev/null 2>&1; A=$?
check "an EMPTY CM_GO_LINE_THREAD and CM_GO_LINE_PATTERN in the environment fall back to the config: a go line is still refused" '[ "$A" = 2 ] && [ "$(calls "$GHLOG")" = "$G7" ]'

echo "--- edit: the concertmaster's own newest comment is edited, never a new one created"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "[cm] "\n  own_login: acme-bot\n'; } > "$ROOT/edit.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "[cm] "\n'; } > "$ROOT/edit-nologin.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'post:\n  own_prefix: "[cm] "\n  own_login: acme-bot\ngo_line:\n  thread: "acme-app#99"\n  pattern: "^(go|approved)([ .!]|$)"\n'; } > "$ROOT/edit-go.yaml"
# 101 own, older; 102 own (login in another case), the newest own; 103 own login but no prefix; 104 the prefix from another login (newest of all)
cat > "$ROOT/comments.json" <<'JSON'
[{"id":101,"user":{"login":"acme-bot"},"body":"[cm] old own line"},{"id":102,"user":{"login":"Acme-Bot"},"body":"[cm] newest own line"}]
[{"id":103,"user":{"login":"acme-bot"},"body":"a plain own-login comment without the prefix"},{"id":104,"user":{"login":"someone-else"},"body":"[cm] a newer comment of another login"}]
JSON
export STUB_COMMENTS="$ROOT/comments.json"
patches() { grep -c '^api -X PATCH' "$GHLOG" 2>/dev/null || true; }
: > "$GHLOG"; : > "$BODYLOG"; rm -f "$LOG"
OUT="$(CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "gates green again" 2>&1)"; RC=$?
check "edit: exit 0, the newest own comment (102: login case ignored, prefix present, not the newer 104 of another login, not 103 without the prefix) is PATCHed, the body from a file and NOT on the command line" '[ "$RC" = 0 ] && [ "$(patches)" = 1 ] && grep -q "^api -X PATCH repos/AcmeOrg/acme-app/issues/comments/102 -F body=@" "$GHLOG" && ! grep -q "gates green" "$GHLOG" && ! grep -q "^api -X POST" "$GHLOG"'
check "edit: the body carries the prefix" 'grep -qx "\[cm\] gates green again" "$BODYLOG"'
check "edit: the comment list was read with --paginate" 'grep -q "^api .*issues/12/comments.*--paginate\|^api --paginate .*issues/12/comments" "$GHLOG"'
check "edit: one audit line of kind edit with the edited comment id, sent=none" '[ "$(calls "$LOG")" = 1 ] && grep -Eq "^[0-9T:Z-]+ edit acme-app#12 id=102 sent=none$" "$LOG"'
check "edit: the output names the comment" 'printf "%s" "$OUT" | grep -q "102"'
: > "$BODYLOG"
printf 'from stdin' | CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 --no-prefix - >/dev/null 2>&1; RC=$?
check "edit --no-prefix with stdin text: the body is exactly as given" '[ "$RC" = 0 ] && [ "$(head -n 1 "$BODYLOG")" = "from stdin" ]'

echo "--- edit: the same checks as comment, in the same order, before any gh call"
: > "$GHLOG"; L2="$(calls "$LOG")"
OUT="$(CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "a $EM b" 2>&1)"; RC=$?
check "edit: a banned character: exit 2 naming post.banned_chars, no gh call at all, no audit line" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "post.banned_chars" && [ "$(calls "$GHLOG")" = 0 ] && [ "$(calls "$LOG")" = "$L2" ]'
OUT="$(CM_CONFIG="$ROOT/edit-go.yaml" "$P" edit acme-app 99 "go" 2>&1)"; RC=$?
check "edit: a go line on the approval thread: exit 2 naming the go line, no gh call" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "go line on the approval thread" && [ "$(calls "$GHLOG")" = 0 ]'
CM_CONFIG="$ROOT/edit-go.yaml" "$P" edit acme-app 98 "go" >/dev/null 2>&1; RC=$?
check "edit: the same text on another thread is edited" '[ "$RC" = 0 ] && [ "$(patches)" = 1 ]'
: > "$GHLOG"
OUT="$(CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "token $TOK" 2>&1)"; RC=$?
check "edit: a credential-shaped text: exit 3, no gh call" '[ "$RC" = 3 ] && printf "%s" "$OUT" | grep -q "credential" && [ "$(calls "$GHLOG")" = 0 ]'
mv "$LOG" "$ROOT/posts.real2"; ln -s "$ROOT/posts.real2" "$LOG"
OUT="$(CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "through a symlink" 2>&1)"; RC=$?
check "edit: an audit file that is a symlink: exit 1 before any gh call" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "symlink" && [ "$(calls "$GHLOG")" = 0 ]'
rm -f "$LOG"; mv "$ROOT/posts.real2" "$LOG"
OUT="$(CM_CONFIG="$ROOT/edit.yaml" "$P" edit mirror-x 12 "text" 2>&1)"; RC=$?
check "edit: a repo outside this project: exit 2, no gh call" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "not one of this project" && [ "$(calls "$GHLOG")" = 0 ]'

echo "--- edit: nothing to edit, or no way to prove an own comment"
: > "$GHLOG"; L3="$(calls "$LOG")"
OUT="$(CM_CONFIG="$ROOT/edit-nologin.yaml" "$P" edit acme-app 12 "text" 2>&1)"; RC=$?
check "edit with no post.own_login: exit 2 saying so, no PATCH, no audit line" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "post.own_login is not set" && [ "$(patches)" = 0 ] && [ "$(calls "$LOG")" = "$L3" ]'
printf '[{"id":7,"user":{"login":"acme-bot"},"body":"no prefix here"},{"id":8,"user":{"login":"someone-else"},"body":"[cm] not ours"}]\n' > "$ROOT/comments-none.json"
OUT="$(STUB_COMMENTS="$ROOT/comments-none.json" CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "text" 2>&1)"; RC=$?
check "edit with no own comment on the thread: exit 2 saying so, no PATCH, no POST, no audit line" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "no comment of yours with the prefix" && [ "$(patches)" = 0 ] && ! grep -q "^api -X POST" "$GHLOG" && [ "$(calls "$LOG")" = "$L3" ]'
OUT="$(STUB_COMMENTS="$ROOT/none.json" CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "text" 2>&1)"; RC=$?
check "edit with an unreadable comment list: exit 1 (not 0), no PATCH" '[ "$RC" = 1 ] && [ "$(patches)" = 0 ]'
OUT="$(CM_OWN_LOGIN=acme-bot CM_CONFIG="$ROOT/edit-nologin.yaml" "$P" edit acme-app 12 "env login" 2>&1)"; RC=$?
check "env CM_OWN_LOGIN names the login when the config does not" '[ "$RC" = 0 ] && [ "$(patches)" = 1 ]'
: > "$GHLOG"; L4="$(calls "$LOG")"
STUB_GH_FAIL=1 CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "gh down" >/dev/null 2>&1; RC=$?
check "edit with gh failing: exit 1, nothing logged" '[ "$RC" = 1 ] && [ "$(calls "$LOG")" = "$L4" ]'

echo "--- edit sends no pointer"
: > "$GHLOG"; : > "$CLILOG"
OUT="$(CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 "text" --send lane-handle 2>&1)"; RC=$?
check "edit with --send: exit 2 saying an edit sends no pointer, no gh call, no CLI call" '[ "$RC" = 2 ] && printf "%s" "$OUT" | grep -q "an edit sends no pointer" && [ "$(calls "$GHLOG")" = 0 ] && [ "$(calls "$CLILOG")" = 0 ]'
check "edit: --step is refused too (exit 2)" 'CM_CONFIG="$ROOT/edit.yaml" "$P" edit acme-app 12 --step cutover "text" >/dev/null 2>&1; [ "$?" = 2 ] && [ "$(calls "$GHLOG")" = 0 ]'
unset STUB_COMMENTS

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
