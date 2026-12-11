#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # check bodies are single-quoted on purpose (eval-ed later) and read variables set outside them
# owner-ask.sh (test): an ask is recorded, the configured pager is run with the question and the default as whole arguments
# (no shell), and a paged line is written; an ask past its deadline is listed as "apply default" only when it was paged;
# a failed pager or no pager records "unpaged" with the first 200 bytes of its stderr and the tick prints NOT PAGED, never
# "apply default"; a pager command with a shell operator is refused and records nothing; a closed ask is gone; a close answer
# is screened like the question. Touches nothing outside a mktemp dir.
#
#   scripts/test/owner-ask.sh       # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
unset CM_ORG CM_REPO CM_PROJECT CM_OWNER_NAME CM_OWNER_ID CM_TZ CM_TZ_LABEL CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_PATH_MATCH CM_SELF_WORKTREE CM_LEDGER CM_OWNER_PAGE_COMMAND CM_OWNER_PAGE_TO
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-owner-ask.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 || { echo "missing dependency: jq" >&2; exit 1; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
export HOME="$ROOT/home" CM_HOME="$ROOT/cm"
mkdir -p "$HOME" "$CM_HOME" "$ROOT/bin"
PAGED="$ROOT/paged.txt"
cat > "$ROOT/bin/pager" <<STUB
#!/usr/bin/env bash
if [ -n "\${STUB_PAGER_FAIL:-}" ]; then printf 'pager says no: %s\n' "\$(printf 'x%.0s' \$(seq 1 300))" >&2; exit 7; fi
printf '%s|%s|%s\n' "\$#" "\$1" "\$2" >> "$PAGED"
STUB
chmod +x "$ROOT/bin/pager"
CFG="$ROOT/config.yaml"
{ cat "$HERE/fixtures/config.test.yaml"
  printf 'owner:\n  page_to: owner-handle\n  page_command: "%s/bin/pager {to} {text}"\n  page_allow: ["%s/bin/pager"]\n' "$ROOT" "$ROOT"; } > "$CFG"
export CM_CONFIG="$CFG"

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { if (eval "$2"); then ok "$1"; else bad "$1"; fi; }
A="$SCRIPTS/owner-ask.sh"
F="$CM_HOME/asks.jsonl"
T0=1800000000

echo "--- add, paged"
OUT="$(CM_NOW=$T0 "$A" add "Ship the config change to staging?" --default "hold, do not ship" --deadline 30 2>&1)"; RC=$?
check "add exits 0" '[ "$RC" = 0 ]'
check "the ask then a paged line are in asks.jsonl, the due time 30 minutes on" '[ "$(wc -l < "$F" | tr -d " ")" = 2 ] && [ "$(jq -r "select(.ev == \"ask\") | (.due | tostring) + \" \" + .default" "$F")" = "1800001800 hold, do not ship" ] && [ "$(sed -n 2p "$F" | jq -r .ev)" = paged ]'
check "the pager ran once with TWO arguments: the handle and the whole text" '[ "$(wc -l < "$PAGED" | tr -d " ")" = 1 ] && grep -q "^2|owner-handle|\[ask-.*\] Ship the config change to staging? Default if no answer in 30 min: hold, do not ship$" "$PAGED"'
ID="$(jq -r 'select(.ev == "ask") | .id' "$F")"

echo "--- overdue (paged)"
check "not yet due: overdue prints nothing" '[ -z "$(CM_NOW=$((T0 + 1799)) "$A" overdue)" ]'
check "past the deadline and paged: apply default with the default and the question" '[ "$(CM_NOW=$((T0 + 1800 + 120)) "$A" overdue)" = "apply default: $ID: hold, do not ship (asked: Ship the config change to staging?; 2 min overdue)" ]'
check "list shows the open ask as due" 'CM_NOW=$T0 "$A" list | grep -q "^$ID	due in 30 min	"'

echo "--- close"
"$A" close "$ID" "yes, ship" >/dev/null
check "a closed ask is no longer overdue or listed" '[ -z "$(CM_NOW=$((T0 + 9999)) "$A" overdue)" ] && [ -z "$("$A" list)" ]'
check "close of an unknown id exits 2" '"$A" close ask-nope >/dev/null 2>&1; [ "$?" = 2 ]'
check "close is a line in the file, nothing rewritten" '[ "$(wc -l < "$F" | tr -d " ")" = 3 ] && [ "$(sed -n 3p "$F" | jq -r .answer)" = "yes, ship" ]'
TOK="ghp_$(printf 'a%.0s' $(seq 1 36))"   # built at run time: no token-shaped literal in the file
CM_NOW=$T0 "$A" add "second" --default "d" --deadline 5 >/dev/null 2>&1; ID2="$(jq -r 'select(.ev == "ask") | .id' "$F" | tail -n 1)"
"$A" close "$ID2" "the key is $TOK" >/dev/null 2>&1; A1=$?
"$A" close "$ID2" "$(printf 'x%.0s' $(seq 1 501))" >/dev/null 2>&1; A2=$?
check "a credential-shaped or over-long close answer is refused (exit 3) and the ask stays open" '[ "$A1" = 3 ] && [ "$A2" = 3 ] && "$A" list | grep -q "^$ID2"'
"$A" close "$ID2" "fine" >/dev/null

echo "--- the text never runs, and is one argument"
: > "$PAGED"
CM_NOW=$T0 "$A" add 'quoted "$(touch '"$ROOT"'/pwned)" `id` ; done?' --default 'wait' --deadline 5 >/dev/null 2>&1
check "command substitution in the question reaches the pager as text and never runs" '[ ! -e "$ROOT/pwned" ] && grep -qF "touch" "$PAGED" && grep -q "^2|" "$PAGED"'

echo "--- a failed page is NOT PAGED, never apply default"
N0="$(wc -l < "$F" | tr -d ' ')"
OUT="$(STUB_PAGER_FAIL=1 CM_NOW=$T0 "$A" add "third ask" --default "skip it" --deadline 10 2>&1)"; RC=$?
ID3="$(jq -r 'select(.ev == "ask") | .id' "$F" | tail -n 1)"
check "a failing pager: exit 1, the message says NOT paged, the ask and an unpaged line are recorded, no paged line" '[ "$RC" = 1 ] && printf "%s" "$OUT" | grep -q "NOT paged" && [ "$(wc -l < "$F" | tr -d " ")" = $((N0 + 2)) ] && [ "$(tail -n 1 "$F" | jq -r .ev)" = unpaged ] && ! grep -q "\"ev\":\"paged\".*$ID3" "$F"'
check "the unpaged line keeps at most 200 bytes of the pager stderr" 'E="$(tail -n 1 "$F" | jq -r .err)"; [ "${#E}" -le 200 ] && [ "${#E}" -gt 20 ] && printf "%s" "$E" | grep -q "^pager says no"'
O="$(CM_NOW=$((T0 + 100000)) "$A" overdue | grep "$ID3")"
check "long past its deadline it prints NOT PAGED and never apply default" 'printf "%s" "$O" | grep -q "^NOT PAGED: $ID3" && ! printf "%s" "$O" | grep -qi "apply default" && printf "%s" "$O" | grep -q "pager says no"'
check "it is NOT PAGED even before its deadline, and list says so" 'CM_NOW=$T0 "$A" overdue | grep -q "^NOT PAGED: $ID3" && CM_NOW=$T0 "$A" list | grep "^$ID3" | grep -q "NOT PAGED"'
OUT="$(CM_OWNER_PAGE_COMMAND='' CM_NOW=$T0 "$A" add "fourth ask" --default "skip" --deadline 10 2>&1)"; RC=$?
ID4="$(jq -r 'select(.ev == "ask") | .id' "$F" | tail -n 1)"
check "no pager configured: exit 1, recorded as unpaged, printed as NOT PAGED" '[ "$RC" = 1 ] && CM_NOW=$((T0 + 100000)) "$A" overdue | grep -q "^NOT PAGED: $ID4" && ! CM_NOW=$((T0 + 100000)) "$A" overdue | grep "$ID4" | grep -qi "apply default"'
printf '%s\n' "$(jq -nc --arg id ask-crash '{ev:"ask", id:$id, at:1, due:2, question:"q", default:"d"}')" >> "$F"
check "an ask with no paged line at all (a crash between the two writes) is NOT PAGED too" 'CM_NOW=$((T0 + 100000)) "$A" overdue | grep -q "^NOT PAGED: ask-crash"'

echo "--- a pager command is one executable plus plain arguments, no shell"
N1="$(wc -l < "$F" | tr -d ' ')"; RCS=""
for c in "$ROOT/bin/pager {text}; touch $ROOT/pwned2" "$ROOT/bin/pager {text} || true" "$ROOT/bin/pager {text} && true" "$ROOT/bin/pager {text} | cat" "$ROOT/bin/pager {text} > $ROOT/out" 'echo $(id)' 'echo `id`' "$ROOT/bin/pager '{text}'" 'FOO=1 /bin/true {text}' '{text} /bin/true'; do
  CM_OWNER_PAGE_COMMAND="$c" "$A" add "q" --default "d" --deadline 5 >/dev/null 2>&1; RCS="$RCS$? "
done
check "each compound, piped, redirected, quoted, substituted or env-prefixed command is refused with exit 2" '[ "$RCS" = "2 2 2 2 2 2 2 2 2 2 " ]'
check "none recorded an ask and the shell tail never ran" '[ "$(wc -l < "$F" | tr -d " ")" = "$N1" ] && [ ! -e "$ROOT/pwned2" ] && [ ! -e "$ROOT/out" ]'
check "the same shape is what lib.sh accepts: a plain path, flags and a placeholder inside a word" '. "$SCRIPTS/lib.sh"; CM_PAGE_ALLOW=/usr/bin/true; cm_page_command_ok "/usr/bin/true --to={to} --message={text} -q" && ! cm_page_command_ok "" && ! cm_page_command_ok "a;b"'

echo "--- a shell or launcher is not a pager unless the owner lists it (round 2 fix 2, now by the allow-list)"
N5="$(wc -l < "$F" | tr -d ' ')"; RCS=""
for c in "bash -c {text}" "/bin/sh -c {text}" "zsh -c {text}" "dash -c {text}" "env sh -c {text}" "/usr/bin/env {text}" "xargs {text}" "eval {text}" "sudo $ROOT/bin/pager {text}" "nohup $ROOT/bin/pager {text}" "timeout 5 $ROOT/bin/pager {text}" "busybox sh -c {text}"; do
  CM_OWNER_PAGE_COMMAND="$c" "$A" add "q" --default "d" --deadline 5 >/dev/null 2>&1; RCS="$RCS$? "
done
check "a shell, env, xargs, eval, sudo, nohup, timeout and busybox as the executable are refused (exit 2) and record nothing" '[ "$RCS" = "2 2 2 2 2 2 2 2 2 2 2 2 " ] && [ "$(wc -l < "$F" | tr -d " ")" = "$N5" ]'
check "lib.sh refuses them too, so config-check does" '. "$SCRIPTS/lib.sh"; CM_PAGE_ALLOW=/usr/local/bin/notify; ! cm_page_command_ok "bash -c {text}" && ! cm_page_command_ok "/usr/bin/env sh {text}" && cm_page_command_ok "/usr/local/bin/notify {to} {text}"'

echo "--- round 3 fix 2: interpreters are not pagers either (not on the list)"
N7="$(wc -l < "$F" | tr -d ' ')"; RCS=""; NAMES=""
for x in rbash python python2 python3 python3.11 pypy3 perl perl5 ruby ruby3.2 node nodejs php php8 lua lua5.4 luajit awk gawk mawk nawk pwsh powershell osascript /usr/bin/python3 /usr/bin/perl; do
  CM_OWNER_PAGE_COMMAND="$x -c {text}" "$A" add "q" --default "d" --deadline 5 >/dev/null 2>&1; RC=$?
  [ "$RC" = 2 ] || NAMES="$NAMES $x=$RC"
done
check "rbash, python*, pypy, perl, ruby, node, php, lua, awk variants, pwsh and osascript as the executable are each refused (exit 2)" '[ -z "$NAMES" ]'
check "none of them recorded an ask" '[ "$(wc -l < "$F" | tr -d " ")" = "$N7" ]'
check "lib.sh refuses them too (so config-check does), and still accepts an ordinary notifier on the list" '. "$SCRIPTS/lib.sh"; CM_PAGE_ALLOW=$'"'"'/usr/local/bin/notify-owner\nnotify'"'"'; ! cm_page_command_ok "python3 -c {text}" && ! cm_page_command_ok "/usr/bin/perl -e {text}" && ! cm_page_command_ok "awk {text}" && ! cm_page_command_ok "rbash -c {text}" && cm_page_command_ok "/usr/local/bin/notify-owner --to={to} {text}" && cm_page_command_ok "notify {text}"'

echo "--- owner.page_allow: only a program on the list can be a pager (#249)"
allowcfg() { # <name> <yaml list text, e.g. "[notify]">: the base config with owner.page_allow set
  { cat "$HERE/fixtures/config.test.yaml"; printf 'owner:\n  page_to: owner-handle\n  page_allow: %s\n' "$2"; } > "$ROOT/$1.yaml"
}
allowcfg al-name '[notify]'; allowcfg al-path '["/opt/pager/bin/notify"]'; allowcfg al-empty '[]'
{ cat "$HERE/fixtures/config.test.yaml"; printf 'owner:\n  page_to: owner-handle\n'; } > "$ROOT/al-missing.yaml"
allowcfg al-rel '["bin/notify", "./notify"]'; allowcfg al-both '[notify, "/opt/pager/bin/notify", pager2]'
pageok() { (CM_CONFIG="$ROOT/$1.yaml"; . "$SCRIPTS/lib.sh"; cm_page_command_ok "$2"); }
check "a program on the list is accepted: a bare name, and an absolute path" 'pageok al-name "notify --to={to} {text}" && pageok al-path "/opt/pager/bin/notify {to} {text}" && pageok al-both "pager2 {text}"'
check "a program that is not on the list is refused" '! pageok al-name "other {text}" && ! pageok al-path "/opt/pager/bin/other {text}" && ! pageok al-both "notify2 {text}"'
check "an empty list, and no list at all, refuse every pager" '! pageok al-empty "notify {text}" && ! pageok al-missing "notify {text}" && ! pageok al-missing "/usr/local/bin/notify {to} {text}"'
check "a bare name on the list does not accept an absolute path of another program with that name" '! pageok al-name "/tmp/evil/notify {text}" && ! pageok al-name "/usr/bin/notify {text}"'
check "an absolute path on the list does not accept the bare name, or the same name in another directory" '! pageok al-path "notify {text}" && ! pageok al-path "/tmp/evil/notify {text}" && ! pageok al-path "/opt/pager/bin/../bin/notify {text}"'
check "a relative path with a slash is refused even when the list holds it" '! pageok al-rel "bin/notify {text}" && ! pageok al-rel "./notify {text}"'
check "the shape checks still apply to a listed program: a compound, a quote, a placeholder or a VAR=value as the executable" '! pageok al-name "notify {text}; true" && ! pageok al-name "notify {text} || true" && ! pageok al-name "notify \"{text}\"" && ! pageok al-name "{text} notify" && ! pageok al-name "" && ! pageok al-name "FOO=1 notify {text}"'
check "a listed shell or interpreter is the owner's own choice: the list, not a built-in name list, decides" 'allowcfg al-sh "[bash]"; pageok al-sh "bash {text}"'
check "check-exec still wants the program to exist" '(CM_CONFIG="$ROOT/al-name.yaml"; . "$SCRIPTS/lib.sh"; ! cm_page_command_ok "notify {text}" 1)'
N8="$(wc -l < "$F" | tr -d ' ')"; : > "$PAGED"
CM_CONFIG="$ROOT/al-empty.yaml" CM_OWNER_PAGE_COMMAND="$ROOT/bin/pager {to} {text}" "$A" add "q" --default "d" --deadline 5 >"$ROOT/o1" 2>&1; RC1=$?
CM_CONFIG="$ROOT/al-name.yaml" CM_OWNER_PAGE_COMMAND="$ROOT/bin/pager {to} {text}" "$A" add "q" --default "d" --deadline 5 >"$ROOT/o2" 2>&1; RC2=$?
check "owner-ask.sh add refuses a pager that is not on the list (exit 2), names owner.page_allow, records nothing and never pages" '[ "$RC1" = 2 ] && [ "$RC2" = 2 ] && grep -q "owner.page_allow" "$ROOT/o1" && grep -q "owner.page_allow" "$ROOT/o2" && [ "$(wc -l < "$F" | tr -d " ")" = "$N8" ] && [ ! -s "$PAGED" ]'
allowcfg al-run "[\"$ROOT/bin/pager\"]"
CM_CONFIG="$ROOT/al-run.yaml" CM_OWNER_PAGE_COMMAND="$ROOT/bin/pager {to} {text}" "$A" add "q on the list" --default "d" --deadline 5 >"$ROOT/o3" 2>&1; RC3=$?
check "owner-ask.sh add pages through a program on the list" '[ "$RC3" = 0 ] && [ "$(wc -l < "$PAGED" | tr -d " ")" = 1 ] && grep -q "^2|owner-handle|" "$PAGED"'

echo "--- a failed JSON encode writes nothing and exits non-zero (round 2 fix 2)"
REALJQ="$(command -v jq)"; mkdir -p "$ROOT/badjq"
cat > "$ROOT/badjq/jq" <<STUB
#!/usr/bin/env bash
case "\$*" in *-nc*) exit 5 ;; esac
exec "$REALJQ" "\$@"
STUB
chmod +x "$ROOT/badjq/jq"
: > "$PAGED"; N6="$(wc -l < "$F" | tr -d ' ')"
PATH="$ROOT/badjq:$PATH" "$A" add "will not encode" --default "d" --deadline 5 >/dev/null 2>&1; RC=$?
check "jq failing to encode: exit non-zero, no line (not even a blank one) written, the pager never called" '[ "$RC" != 0 ] && [ "$(wc -l < "$F" | tr -d " ")" = "$N6" ] && ! grep -q "^$" "$F" && [ ! -s "$PAGED" ]'

echo "--- refusals record nothing"
N2="$(wc -l < "$F" | tr -d ' ')"
"$A" add "q" --default "d" --deadline 0 >/dev/null 2>&1; R1=$?
"$A" add "q" --default "d" --deadline soon >/dev/null 2>&1; R2=$?
"$A" add "q" --default "d" --deadline 10081 >/dev/null 2>&1; R3=$?
"$A" add "q" --deadline 10 >/dev/null 2>&1; R4=$?
"$A" add "use token $TOK" --default "d" --deadline 10 >/dev/null 2>&1; R5=$?
check "a zero, non-numeric or too long deadline and a missing default exit 2; a credential-shaped question exits 3" '[ "$R1" = 2 ] && [ "$R2" = 2 ] && [ "$R3" = 2 ] && [ "$R4" = 2 ] && [ "$R5" = 3 ]'
check "none of them wrote a line" '[ "$(wc -l < "$F" | tr -d " ")" = "$N2" ]'
check "an unknown subcommand exits 2" '"$A" frobnicate >/dev/null 2>&1; [ "$?" = 2 ]'

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
