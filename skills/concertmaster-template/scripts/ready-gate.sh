#!/usr/bin/env bash
# ready-gate.sh: the hard gate before any "ready" call. No ready call without a clean pre-flight AND a clean staging
# versus production parity diff, and a receipt that proves both, fresh.
#
#   scripts/ready-gate.sh <step>            # run preflight/<step>.yaml and scripts/parity.sh, write the receipt
#   scripts/ready-gate.sh --check <step>    # read only: is there a fresh, clean receipt for this step?
#
# preflight/<step>.yaml (ready_gate.dir, default `preflight` under the skill directory): `checks:`, each {name, cmd,
# expect | expect_re}. A check is a read-only command; it is clean when it exits 0 and its trimmed standard output
# equals `expect` (or matches `expect_re`). Each check runs under ready_gate.check_timeout_s (default 60). A missing or
# empty file, a check with no name, command or expectation, and a failing, mismatching or timed-out check are all red.
# scripts/parity.sh must exit 0 too; no pair configured is red.
#
# The receipt is $CM_HOME/receipts/<step>.json: {step, at, clean, checks: [{name, ok}], parity: {ok, lines}}. It is
# written for a red run too (clean false), so a red run replaces an older clean receipt. It holds no command output
# apart from the parity lines, which are key names only.
# `--check` passes only when the receipt exists, is clean and is at most ready_gate.max_age_min old (default 60).
# `cm-post.sh ready` and scripts/hooks/ready-gate-hook.sh call it, so freshness is defined in one place.
#
# Clock: CM_NOW (epoch seconds) overrides now, for tests.
# Exit: 0 clean (run) or fresh and clean (--check); 1 red, or refused by --check (the reason on stdout); 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SKILL="$(cd "$HERE/.." && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'ready-gate: %s\n' "$1" >&2; exit "${2:-2}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 2
command -v yq >/dev/null 2>&1 || die "missing dependency: yq" 2
mode=run
case "${1:-}" in -h|--help) sed -n '2,22p' "$0"; exit 0 ;; --check) mode=check; shift ;; esac
[ $# -eq 1 ] || die "usage: ready-gate.sh [--check] <step>" 2
step="$1"
[[ $step =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || die "usage: the step is lower case letters, digits and hyphens" 2
NOW="${CM_NOW:-$(date +%s)}"
case "$NOW" in ''|*[!0-9]*) die "CM_NOW is not epoch seconds" 2 ;; esac
RDIR="$CM_HOME/receipts"; RECEIPT="$RDIR/$step.json"

if [ "$mode" = check ]; then
  [ -f "$RECEIPT" ] || { echo "refused: no receipt for step '$step' (run scripts/ready-gate.sh $step)"; exit 1; }
  max="$(cm_cfg .ready_gate.max_age_min 60)"; [[ $max =~ ^[1-9][0-9]*$ ]] || max=60
  v="$(jq -r --argjson now "$NOW" --argjson max "$max" --arg s "$step" '
        if (type != "object") or .step != $s or (.at | type) != "number" then "unreadable"
        elif .clean != true then "red"
        elif ($now - .at) > ($max * 60) then "stale"
        elif ($now - .at) < -60 then "unreadable"
        else "ok" end' "$RECEIPT" 2>/dev/null)" || v=unreadable
  case "$v" in
    ok) echo "ok: fresh clean receipt for step '$step'"; exit 0 ;;
    red) echo "refused: the receipt for step '$step' is red (see scripts/ready-gate.sh $step)"; exit 1 ;;
    stale) echo "refused: the receipt for step '$step' is older than $max minutes (run scripts/ready-gate.sh $step again)"; exit 1 ;;
    *) echo "refused: the receipt for step '$step' is unreadable"; exit 1 ;;
  esac
fi

dir="$(cm_cfg .ready_gate.dir preflight)"; case "$dir" in /*) ;; *) dir="$SKILL/$dir" ;; esac
spec="$dir/$step.yaml"
tmo="$(cm_cfg .ready_gate.check_timeout_s 60)"; [[ $tmo =~ ^[1-9][0-9]*$ ]] || tmo=60
results="[]"; clean=1
if [ ! -f "$spec" ]; then
  echo "red: no preflight file for step '$step' ($spec)"; clean=0
else
  checks="$(yq -o=json -I=0 '.checks // []' "$spec" 2>/dev/null)"
  if ! printf '%s' "$checks" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
    echo "red: $spec has no checks"; clean=0
  else
    n="$(printf '%s' "$checks" | jq 'length')"; i=0
    while [ "$i" -lt "$n" ]; do
      c="$(printf '%s' "$checks" | jq -c ".[$i]")"; i=$((i + 1))
      name="$(printf '%s' "$c" | jq -r '.name // empty | strings')"
      cmd="$(printf '%s' "$c" | jq -r '.cmd // empty | strings')"
      exp="$(printf '%s' "$c" | jq -r 'if (.expect | type) == "string" then .expect else empty end')"
      has_exp="$(printf '%s' "$c" | jq -r 'if (.expect | type) == "string" then 1 else 0 end')"
      exp_re="$(printf '%s' "$c" | jq -r '.expect_re // empty | strings')"
      ok=0
      if [ -z "$name" ] || [ -z "$cmd" ] || { [ "$has_exp" = 0 ] && [ -z "$exp_re" ]; }; then
        echo "red: check #$i in $spec needs a name, a cmd and an expect or expect_re"; name="${name:-check-$i}"
      else
        out="$(cm_timeout "$tmo" bash -c "$cmd" </dev/null 2>/dev/null)"; rc=$?
        out="$(printf '%s' "$out" | sed -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//')"
        if [ "$rc" != 0 ]; then echo "red: $name (the command exited $rc)"
        elif [ "$has_exp" = 1 ] && [ "$out" != "$exp" ]; then echo "red: $name (the output is not the expected one)"
        elif [ -n "$exp_re" ] && ! printf '%s' "$out" | grep -Eq -- "$exp_re"; then echo "red: $name (the output does not match expect_re)"
        else ok=1; echo "ok:  $name"; fi
      fi
      [ "$ok" = 1 ] || clean=0
      results="$(printf '%s' "$results" | jq -c --arg n "$name" --argjson ok "$ok" '. + [{name: $n, ok: ($ok == 1)}]')"
    done
  fi
fi

plines="$("$HERE/parity.sh" 2>&1)"; prc=$?
pok=false; [ "$prc" = 0 ] && pok=true
[ "$pok" = true ] || clean=0
printf '%s\n' "$plines" | sed 's/^/parity: /'
[ "$pok" = true ] && echo "ok:  parity" || echo "red: parity (exit $prc)"

mkdir -p "$RDIR" 2>/dev/null || die "cannot create $RDIR" 2
cflag=false; [ "$clean" = 1 ] && cflag=true
tmp="$(mktemp "$RDIR/.receipt.XXXXXX")" || die "cannot write in $RDIR" 2
if jq -n --arg s "$step" --argjson at "$NOW" --argjson clean "$cflag" --argjson checks "$results" --argjson pok "$pok" \
     --argjson lines "$(printf '%s\n' "$plines" | jq -R . | jq -sc .)" \
     '{step: $s, at: $at, clean: $clean, checks: $checks, parity: {ok: $pok, lines: $lines}}' > "$tmp" && mv "$tmp" "$RECEIPT"; then :; else rm -f "$tmp"; die "cannot write the receipt" 2; fi
if [ "$clean" = 1 ]; then echo "clean: receipt written for step '$step'"; exit 0; fi
echo "red: receipt written for step '$step' with clean=false"; exit 1
