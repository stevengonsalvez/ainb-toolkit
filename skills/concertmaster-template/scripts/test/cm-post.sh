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
GHLOG="$ROOT/gh.log"; CLILOG="$ROOT/cli.log"; READLOG="$ROOT/read.log"; BODYLOG="$ROOT/body.log"; HEAD1="$(printf '1%.0s' $(seq 1 40))"; HEAD2="$(printf '2%.0s' $(seq 1 40))"
cat > "$ROOT/bin/gh" <<STUB
#!/usr/bin/env bash
case "\$*" in "api repos/AcmeOrg/acme-app/pulls/"*" --jq .head.sha") echo "\${STUB_HEAD:-$HEAD1}"; exit 0 ;; esac
printf '%s\n' "\$*" >> "$GHLOG"
for a in "\$@"; do case "\$a" in body=@*) { cat "\${a#body=@}"; printf '\n--END--\n'; } >> "$BODYLOG" ;; esac; done
[ -z "\${STUB_GH_FAIL:-}" ] || { echo "HTTP 500" >&2; exit 1; }
printf '{"id":4242,"html_url":"https://example.test/c/4242"}\n'
STUB
cat > "$ROOT/bin/plugly-stub" <<STUB
#!/usr/bin/env bash
case "\$1 \$2" in
  "terminal read")   # the menu-safe check: its argv goes to its own log, the pane is STUB_PANE (a file) or a plain prompt
    printf '%s\n' "\$*" >> "$READLOG"
    [ -z "\${STUB_READ_FAIL:-}" ] || exit 1
    if [ -n "\${STUB_PANE:-}" ]; then jq -n --rawfile t "\$STUB_PANE" '{ok: true, result: {terminal: {tail: (\$t | split("\\n"))}}}'
    else echo '{"ok":true,"result":{"terminal":{"tail":["", "  esc to interrupt", "> "]}}}'; fi
    exit 0 ;;
esac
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

echo "--- the pointer is typed only into a pane that is not showing a question menu"
mkpane() { printf '%s\n' "$@" > "$ROOT/pane.txt"; }
: > "$CLILOG"; : > "$READLOG"; L0="$(calls "$LOG")"; G0="$(calls "$GHLOG")"
mkpane "Which option?" "  1. yes" "  2. no" "Enter to select · Tab/Arrow keys to navigate · Esc to cancel"
OUT="$(STUB_PANE="$ROOT/pane.txt" "$P" comment acme-app 70 "menu open" --send lane-handle 2>&1)"; RC=$?
check "a pane showing 'Enter to select': exit 1, the comment is posted, NOTHING is sent" '[ "$RC" = 1 ] && [ "$(calls "$GHLOG")" = $((G0 + 1))  ] && [ "$(calls "$CLILOG")" = 0 ]'
check "the audit line says sent=refused and the warning names the menu" 'tail -n 1 "$LOG" | grep -q "acme-app#70 id=4242 sent=refused$" && printf "%s" "$OUT" | grep -qi "menu"'
check "the pane was read with --screen --json for that terminal" 'grep -q "^terminal read --terminal lane-handle --screen --json" "$READLOG"'
mkpane "ENTER TO CONFIRM" "> "
STUB_PANE="$ROOT/pane.txt" "$P" comment acme-app 71 "upper case" --send lane-handle >/dev/null 2>&1; RC=$?
check "the match ignores case" '[ "$RC" = 1 ] && [ "$(calls "$CLILOG")" = 0 ] && tail -n 1 "$LOG" | grep -q "acme-app#71 id=4242 sent=refused$"'
mkpane "enter to select" "l2" "l3" "l4" "l5" "l6" "l7" "l8" "l9" "l10" "l11" "l12" "l13"
STUB_PANE="$ROOT/pane.txt" "$P" comment acme-app 72 "old menu text scrolled away" --send lane-handle >/dev/null 2>&1; RC=$?
check "a menu line older than the bottom 12 non-empty lines does not refuse the send" '[ "$RC" = 0 ] && [ "$(calls "$CLILOG")" = 1 ] && tail -n 1 "$LOG" | grep -q "acme-app#72 id=4242 sent=lane-handle$"'
: > "$CLILOG"
OUT="$(STUB_READ_FAIL=1 "$P" comment acme-app 73 "pane unreadable" --send lane-handle 2>&1)"; RC=$?
check "a failed pane read refuses the send: exit 1, nothing sent, sent=refused, the warning names the unreadable pane" '[ "$RC" = 1 ] && [ "$(calls "$CLILOG")" = 0 ] && tail -n 1 "$LOG" | grep -q "acme-app#73 id=4242 sent=refused$" && printf "%s" "$OUT" | grep -qi "unreadable"'
: > "$ROOT/pane.txt"
STUB_PANE="$ROOT/pane.txt" "$P" comment acme-app 74 "empty pane" --send lane-handle >/dev/null 2>&1; RC=$?
check "an empty screen is unreadable: refused" '[ "$RC" = 1 ] && [ "$(calls "$CLILOG")" = 0 ] && tail -n 1 "$LOG" | grep -q "acme-app#74 id=4242 sent=refused$"'
mkpane "some output" "" "> "
STUB_PANE="$ROOT/pane.txt" "$P" comment acme-app 75 "normal prompt" --send lane-handle >/dev/null 2>&1; RC=$?
check "a normal prompt sends the pointer: exit 0, one send, sent=lane-handle" '[ "$RC" = 0 ] && [ "$(calls "$CLILOG")" = 1 ] && tail -n 1 "$LOG" | grep -q "acme-app#75 id=4242 sent=lane-handle$"'
: > "$READLOG"
"$P" comment acme-app 76 "remote pane" --send lane-handle --host box2 >/dev/null 2>&1
check "the pane is read on the same host as the send" 'grep -q -- "--environment box2" "$READLOG"'
: > "$READLOG"
"$P" comment acme-app 77 "no send, no read" >/dev/null 2>&1
check "without --send the pane is not read" '[ "$(calls "$READLOG")" = 0 ]'
: > "$CLILOG"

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

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
