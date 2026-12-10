#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2016  # the command texts below are data, not shell
# ready-gate-hook.sh test: a stub gh serves the head of a pull request. A ready call (gh pr ready, -R before or after pr, the URL form,
# the plain form with the repository read from the checkout) is refused with no receipt, a red, stale, other-pull-request or older-head
# receipt, and allowed with a fresh clean receipt for that repo, number and head (any step, or the configured hook_step only).
# Fails closed: a compound command, a target that is not a number or URL, the GraphQL mutation, a truncated payload, no jq, no lib.sh,
# no cmd-parse.py, no ready-gate.sh and no cwd with no repository all DENY (exit 2). --undo exempts ONE simple command only. Other
# commands and tools, another organisation's repository, and a command that merely mentions the words are allowed.
#
#   scripts/test/ready-gate-hook.sh        # exit 0 when every case passes
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
export CM_PATH_MATCH="/acme-app/"
unset CM_READY_HOOK_STEP CM_NOW CM_ORG
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-readyhook.XXXXXX")" || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v jq >/dev/null 2>&1 && command -v yq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "missing dependency: jq, yq or python3" >&2; exit 1; }
INST="$ROOT/noproj/scripts"; mkdir -p "$INST/hooks"
cp "$SCRIPTS/lib.sh" "$SCRIPTS/ready-gate.sh" "$SCRIPTS/parity.sh" "$INST/"; cp "$SCRIPTS/hooks/ready-gate-hook.sh" "$SCRIPTS/hooks/cmd-parse.py" "$INST/hooks/"
HOOK="$INST/hooks/ready-gate-hook.sh"
export CM_HOME="$ROOT/home" HOME="$ROOT/h" CM_TEST=1; mkdir -p "$CM_HOME/receipts" "$HOME" "$ROOT/bin"
H1="$(printf '1%.0s' $(seq 1 40))"; H2="$(printf '2%.0s' $(seq 1 40))"
cat > "$ROOT/bin/gh" <<STUB
#!/usr/bin/env bash
case "\$*" in "api repos/AcmeOrg/"*"/pulls/"*" --jq .head.sha") echo x >> "$ROOT/gh.calls"; echo "\${STUB_HEAD:-$H1}"; exit 0 ;; esac
echo "unexpected gh call: \$*" >&2; exit 1
STUB
chmod +x "$ROOT/bin/gh"; export PATH="$ROOT/bin:$PATH"
# a checkout whose origin is a repository of the organisation
WORK="$ROOT/work/acme-app/lane"; mkdir -p "$WORK"; git -C "$WORK" init -q; git -C "$WORK" remote add origin https://github.com/AcmeOrg/acme-app.git
cp "$HERE/fixtures/config.test.yaml" "$ROOT/plain.yaml"
{ cat "$HERE/fixtures/config.test.yaml"; printf 'ready_gate:\n  hook_step: cutover\n'; } > "$ROOT/step.yaml"
P="$ROOT/plain.yaml"; S="$ROOT/step.yaml"
fail=0
payload() { jq -n --arg t "$1" --arg c "$2" --arg w "${3-$WORK}" '{hook_event_name:"PreToolUse",tool_name:$t,cwd:$w,tool_input:{command:$c}} | if .cwd == "" then del(.cwd) else . end'; }
verdict() { # $1 = config, stdin = payload, HOOKRUN = what to run
  local out rc err="$ROOT/stderr.txt"
  out="$(CM_CONFIG="$1" "${HOOKRUN[@]}" 2>"$err")"; rc=$?
  if [ "$rc" = 2 ] && [ -s "$err" ] && [ -z "$out" ]; then echo deny-exit2
  elif [ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" = deny ]; then echo deny-json
  elif [ "$rc" = 0 ] && [ -z "$out" ]; then echo allow
  else echo "odd(rc=$rc)"; fi
}
HOOKRUN=("$HOOK")
want() { # $1 = expected, $2 = label, $3 = config, stdin = payload
  local got; got="$(verdict "$3")"
  if [ "$got" = "$1" ]; then echo "ok   $1: $2"; else echo "FAIL want $1 got $got: $2"; fail=1; : > "$ROOT/failed"; fi
}
receipt() { # $1 = step, $2 = clean, $3 = age in seconds, $4 = number (12), $5 = head (H1)
  local n="${4:-12}" h="${5:-$H1}"
  jq -n --arg s "$1" --argjson c "$2" --argjson at "$(( $(date +%s) - $3 ))" --arg k "acmeorg/acme-app#$n" --arg h "$h" \
    '{version: 1, step: $s, key: $k, head: $h, at: $at, clean: $c, checks: [{name: "c", ok: $c}], parity: {ok: $c, lines: []}}' > "$CM_HOME/receipts/$1.acmeorg_acme-app_$n.json"
}
noreceipts() { rm -f "$CM_HOME"/receipts/*.json; }
B() { payload Bash "$1" "${2-$WORK}"; }

echo "--- no receipt: every spelling of a ready call is refused"
noreceipts
B 'gh pr ready 12'                                        | want deny-json  "gh pr ready 12 (repository read from the checkout)" "$P"
B 'gh pr ready 12 -R AcmeOrg/acme-app'                    | want deny-json  "-R after the number" "$P"
B 'gh -R AcmeOrg/acme-app pr ready 12'                    | want deny-json  "-R before pr" "$P"
B 'gh pr -R AcmeOrg/acme-app ready 12'                    | want deny-json  "-R between pr and ready" "$P"
B 'gh pr ready --repo=AcmeOrg/acme-app 12'                | want deny-json  "--repo=" "$P"
B 'gh pr ready https://github.com/AcmeOrg/acme-app/pull/12' | want deny-json "the pull request URL form" "$P"
echo "--- fails closed: the call cannot be read"
B 'gh pr ready'                                           | want deny-exit2 "no argument (the current branch)" "$P"
B 'gh pr ready $N'                                        | want deny-exit2 "a variable" "$P"
B 'gh pr ready my-branch'                                 | want deny-exit2 "a branch name" "$P"
B 'cd repo && gh pr ready 12'                             | want deny-exit2 "a compound command" "$P"
B 'gh pr ready 12 | cat'                                  | want deny-exit2 "a pipe" "$P"
B 'gh pr ready 12; echo done'                             | want deny-exit2 "a semicolon" "$P"
B 'gh pr ready 5 && echo --undo'                          | want deny-exit2 "--undo in another command of a chain does not exempt the ready call" "$P"
B 'gh pr ready $(echo 12)'                                | want deny-exit2 "a command substitution" "$P"
B 'gh api graphql -f query="mutation { markPullRequestReadyForReview(input: {}) { clientMutationId } }"' | want deny-exit2 "the GraphQL ready mutation" "$P"
B 'gh pr ready 12' ""                                     | want deny-exit2 "no cwd and no repository named: the pull request cannot be placed" "$P"
printf '{"hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"%s","tool_input":{"command":"gh pr ready 12"' "$WORK" | want deny-exit2 "a truncated payload that holds a ready call" "$P"
echo "--- round 2 ruling: readable or denied (one case per row)"
noreceipts
B '"gh" pr ready 12'                                      | want deny-exit2 "a quoted command word" "$P"
B 'gh "pr" ready 12'                                      | want deny-exit2 "a quoted subcommand word" "$P"
B "gh pr 'ready' 12"                                      | want deny-exit2 "a quoted ready" "$P"
B 'GH_REPO=AcmeOrg/acme-app gh pr ready 12'               | want deny-exit2 "an environment prefix" "$P"
B 'env gh pr ready 12'                                    | want deny-exit2 "the env wrapper" "$P"
B 'command gh pr ready 12'                                | want deny-exit2 "the command wrapper" "$P"
B 'timeout 9 gh pr ready 12'                              | want deny-exit2 "the timeout wrapper" "$P"
B '/usr/bin/gh pr ready 12'                               | want deny-exit2 "a first word that is a path to gh" "$P"
B 'gh pr ready 12 # --undo'                               | want deny-exit2 "--undo only inside a comment" "$P"
B 'gh pr ready 1?'                                        | want deny-exit2 "a glob character" "$P"
B 'gh pr ready 12 --frobnicate'                           | want deny-exit2 "a flag the reader does not know" "$P"
B 'gh pr ready 12 --undo --undo=false'                    | want deny-json  "the LAST --undo wins: --undo --undo=false is a ready call" "$P"
B 'gh pr ready 12 --undo=false'                           | want deny-json  "--undo=false is a ready call" "$P"
B 'gh pr ready 12 --undo=false --undo'                    | want allow      "the last --undo is true: exempt" "$P"
B 'gh pr ready 12 --undo=maybe'                           | want deny-exit2 "--undo with a value that is not a boolean" "$P"
B 'gh pr ready 012'                                       | want deny-json  "012 is 12 (integer): the call needs a receipt" "$P"
B 'gh pr ready 12 -R github.com/AcmeOrg/acme-app'         | want deny-json  "-R HOST/OWNER/REPO with the default host: the host is not the owner" "$P"
B 'gh pr ready 12 -RAcmeOrg/acme-app'                     | want deny-json  "-R attached to its value" "$P"
B 'gh pr ready 12 -R ghe.example.com/AcmeOrg/acme-app'    | want allow      "the same name on another host is not this project's gate" "$P"
B 'gh pr ready 12 -R acme-app'                            | want deny-exit2 "-R with no owner is not readable" "$P"
noreceipts; receipt cutover true 10 12
B 'gh pr ready 012'                                       | want allow "012 with a fresh receipt for #12: integer compare" "$P"
echo "--- round 3: a tab or newline separator, -R=x, a mid-word quote, *.github.com"
TAB=$'\t'; NL=$'\n'; noreceipts
B "gh pr${TAB}ready 12"                                   | want deny-json  "a TAB between pr and ready (the filter runs on the decoded command)" "$P"
B "gh${TAB}pr ready 12"                                   | want deny-json  "a tab after gh" "$P"
B "gh pr${NL}ready 12"                                    | want deny-exit2 "a NEWLINE between the words" "$P"
B 'gh pr ready 12 -R=AcmeOrg/acme-app'                    | want deny-json  "-R=x (one leading = stripped from an attached short-flag value)" "$P"
B 'gh pr ready 12 -R "AcmeOrg/acme-app"x'                 | want deny-exit2 "a quote that closes mid-word" "$P"
B 'gh pr ready 12 -R A"cmeOrg/acme-app"'                  | want deny-exit2 "a quote that opens mid-word" "$P"
B 'gh pr ready 12 -R www.github.com/AcmeOrg/acme-app'     | want deny-json  "-R www.github.com/o/r: every *.github.com host is github.com" "$P"
B 'gh pr ready https://www.github.com/AcmeOrg/acme-app/pull/12' | want deny-json "the URL form on www.github.com" "$P"
B 'gh pr ready 12 -R ghe.example.com/AcmeOrg/acme-app'    | want allow "a different host is still another repository" "$P"
err="$(B 'echo "gh pr ready 12"' | CM_CONFIG="$P" "$HOOK" 2>&1 >/dev/null)"
printf '%s' "$err" | grep -q 'git commit -F' && echo "ok   the message for a first word that is not gh names git commit -F" || { echo "FAIL commit -F hint"; fail=1; : > "$ROOT/failed"; }
echo "--- one head read for the whole call, whatever the number of receipts"
noreceipts; for s in a b c d; do receipt "$s" false 10 12; done
rm -f "$ROOT/gh.calls"
B 'gh pr ready 12' | CM_CONFIG="$P" "$HOOK" >/dev/null 2>&1
n="$(wc -l < "$ROOT/gh.calls" 2>/dev/null | tr -d ' ')"
[ "${n:-0}" = 1 ] && echo "ok   gh is called ONCE for four receipts (the hook's gh time stays under its limit)" || { echo "FAIL gh called ${n:-0} times"; fail=1; : > "$ROOT/failed"; }
noreceipts
echo "--- allowed"
B 'gh pr ready 12 --undo'                                 | want allow "--undo as the one simple command's own argument" "$P"
B 'gh pr view 12'                                         | want allow "an unrelated command" "$P"
B 'echo "gh pr ready 12"'                                 | want deny-exit2 "another program that merely mentions the words: the first word is not exactly gh (ruled: readable or denied)" "$P"
B 'gh -R OtherOrg/other pr ready 3'                       | want allow "another organisation's repository" "$P"
payload Read 'gh pr ready 12'                             | want allow "another tool whose text mentions a ready call" "$P"
printf 'not json'                                          | want allow "garbage that holds no ready call" "$P"
echo "--- receipts"
noreceipts; receipt cutover false 10
B 'gh pr ready 12' | want deny-json "a red receipt" "$P"
noreceipts; receipt cutover true 7200
B 'gh pr ready 12' | want deny-json "a stale receipt" "$P"
noreceipts; receipt cutover true 10 13
B 'gh pr ready 12' | want deny-json "a clean fresh receipt for ANOTHER pull request (#13)" "$P"
noreceipts; receipt cutover true 10 12 "$H2"
B 'gh pr ready 12' | want deny-json "a clean fresh receipt for an OLDER head" "$P"
noreceipts; receipt cutover true 10 12
STUB_HEAD="$H2" B 'gh pr ready 12' | STUB_HEAD="$H2" want deny-json "the head has moved on since the receipt" "$P"
printf '{"step":"cutover","at":%s,"clean":true}' "$(date +%s)" > "$CM_HOME/receipts/cutover.acmeorg_acme-app_12.json"
B 'gh pr ready 12' | want deny-json "a hand-written receipt" "$P"
noreceipts; receipt cutover true 10 12
B 'gh pr ready 12'                         | want allow "a fresh clean receipt for this repo, number and head" "$P"
B 'gh -R AcmeOrg/acme-app pr ready 12'     | want allow "the same, -R before pr" "$P"
B 'gh pr ready 12'                         | want allow "the configured hook_step has it" "$S"
noreceipts; receipt other true 10 12
B 'gh pr ready 12' | want allow "no hook_step: any step's receipt will do" "$P"
B 'gh pr ready 12' | want deny-json "hook_step cutover set: another step's receipt does not count" "$S"
B 'gh pr ready 12' | CM_READY_HOOK_STEP=other want allow "env CM_READY_HOOK_STEP=other beats the config" "$S"
echo "--- fails closed: a broken install"
noreceipts; receipt cutover true 10 12
mkdir -p "$ROOT/nojq"; for t in bash env cat grep sed tr dirname basename printf git head awk sort wc date id mktemp rm mkdir python3 yq; do p="$(command -v "$t" 2>/dev/null)" && [ -n "$p" ] && ln -sf "$p" "$ROOT/nojq/$t"; done
HOOKRUN=(env PATH="$ROOT/nojq" bash "$HOOK")
B 'gh pr ready 12' | want deny-exit2 "no jq (even with a fresh receipt: the call cannot be read)" "$P"
B 'ls -la'         | want allow "no jq, a command that is not a ready call" "$P"
HOOKRUN=("$HOOK")
mk() { rm -rf "$ROOT/$1"; mkdir -p "$ROOT/$1/scripts/hooks"; cp "$SCRIPTS/hooks/ready-gate-hook.sh" "$ROOT/$1/scripts/hooks/"; }
mk nolib;  cp "$SCRIPTS/ready-gate.sh" "$ROOT/nolib/scripts/"; cp "$SCRIPTS/hooks/cmd-parse.py" "$ROOT/nolib/scripts/hooks/"
mk noparse; cp "$SCRIPTS/lib.sh" "$SCRIPTS/ready-gate.sh" "$ROOT/noparse/scripts/"
mk nogate; cp "$SCRIPTS/lib.sh" "$ROOT/nogate/scripts/"; cp "$SCRIPTS/hooks/cmd-parse.py" "$ROOT/nogate/scripts/hooks/"
for d in nolib noparse nogate; do
  HOOKRUN=("$ROOT/$d/scripts/hooks/ready-gate-hook.sh")
  B 'gh pr ready 12' | want deny-exit2 "$d: a piece of the install is missing (fails closed)" "$P"
  B 'gh pr view 12'  | want allow "$d: a command that is not a ready call" "$P"
done
HOOKRUN=("$HOOK")
echo "--- the refusal"
noreceipts
out="$(B 'gh pr ready 12' | CM_CONFIG="$P" "$HOOK")"
printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'scripts/ready-gate.sh <step> --repo acme-app --pr 12' && echo "ok   the refusal names the exact command to run" || { echo "FAIL refusal text"; fail=1; : > "$ROOT/failed"; }
[ "$fail" = 0 ] && [ ! -e "$ROOT/failed" ]
