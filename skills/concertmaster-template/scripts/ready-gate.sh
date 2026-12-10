#!/usr/bin/env bash
# ready-gate.sh: the hard gate before any "ready" call. No ready call without a clean pre-flight AND a clean staging
# versus production parity diff, and a receipt that proves both, fresh, for THIS pull request at THIS head.
#
#   scripts/ready-gate.sh <step> --repo <repo> --pr <number>           # run preflight/<step>.yaml and scripts/parity.sh, write the receipt
#   scripts/ready-gate.sh --check <step> --repo <repo> --pr <number> [--head <sha>]   # read only: is there a fresh, clean receipt for this subject?
#
# The subject is `<github.org>/<repo>#<number>` plus the pull request's CURRENT head commit, which the script reads itself
# (lib.sh cm_pr_head, gh): a caller never supplies the head. A receipt names all three and only a receipt for the same repo, number and
# head passes, so a receipt for one pull request or an older head cannot be used for another. If the head moves while a run is
# in progress the run is refused and no receipt is written. `--check` alone may be given `--head <sha>` by a caller that has already
# read it from gh (the ready-gate hook, once per call); it is a read check and writes nothing.
#
# preflight/<step>.yaml (ready_gate.dir, default `preflight` under the skill directory): `checks:`, each {name, cmd,
# expect | expect_re}. A check is a read-only command; it is clean when it exits 0 and its trimmed standard output
# equals `expect` (or matches `expect_re`). Each check runs under ready_gate.check_timeout_s (default 60). A missing or
# empty file, a file of more than one YAML document, a check with no name, command or expectation, and a failing, mismatching or
# timed-out check are all red. scripts/parity.sh must exit 0 too; no pair configured is red.
#
# The receipt is $CM_HOME/receipts/<step>.<org>_<repo>_<number>.json: {version, step, key, head, at, clean, checks: [{name, ok}],
# parity: {ok, lines}}. A run removes the earlier receipt for the subject FIRST, then writes a receipt for a red run too (clean
# false), so a failed or interrupted run can never leave an earlier green receipt in place. It holds no command output apart
# from the parity lines, which are key names only.
# `--check` passes only for a receipt of exactly that shape (the key set is fixed, `checks` is non-empty, every check is ok,
# parity.ok is true, clean is true, key and head equal the subject's) and at most ready_gate.max_age_min old (default 60). A
# hand-written or edited receipt that does not meet all of that is refused.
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
case "${1:-}" in -h|--help) sed -n '2,30p' "$0"; exit 0 ;; --check) mode=check; shift ;; esac
step="${1:-}"; [ $# -ge 1 ] && shift
repo=""; pr=""; given_head=""
while [ $# -gt 0 ]; do
  case "$1" in
    --head) [ "$mode" = check ] || die "usage: --head is only for --check" 2; [ $# -ge 2 ] || die "usage: --head needs a sha" 2; given_head="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || die "usage: --repo needs a name" 2; repo="$2"; shift 2 ;;
    --pr) [ $# -ge 2 ] || die "usage: --pr needs a number" 2; pr="$2"; shift 2 ;;
    *) die "usage: ready-gate.sh [--check] <step> --repo <repo> --pr <number>" 2 ;;
  esac
done
[ -n "$step" ] && [ -n "$repo" ] && [ -n "$pr" ] || die "usage: ready-gate.sh [--check] <step> --repo <repo> --pr <number>" 2
[[ $step =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || die "usage: the step is lower case letters, digits and hyphens" 2
[[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || die "usage: bad repo name" 2
[[ $pr =~ ^[1-9][0-9]*$ ]] || die "usage: the pr is a number" 2
[ -n "$CM_ORG" ] || die "github.org is not set" 2
NOW="${CM_NOW:-$(date +%s)}"
case "$NOW" in ''|*[!0-9]*) die "CM_NOW is not epoch seconds" 2 ;; esac
KEY="$(printf '%s' "$CM_ORG/$repo" | tr '[:upper:]' '[:lower:]')#$pr"
RDIR="$CM_HOME/receipts"
RECEIPT="$RDIR/$step.$(printf '%s' "$KEY" | tr -c 'a-z0-9\n-' '_').json"
# a run starts by removing the earlier receipt for this subject: nothing that fails from here on (not even an unreadable head) can leave an old green one in place
[ "$mode" = run ] && rm -f -- "$RECEIPT"
if [ -n "$given_head" ]; then
  # a caller that has already read the head from gh (the ready-gate hook, which checks several receipts for one call) passes it, so gh is
  # called once. Why this is safe: it is a READ check and writes nothing; a run refuses --head; cm-post.sh ready never passes it and reads
  # the head itself; the hook reads the head itself and passes what it read; a caller that supplies an OLD sha only gets an answer about
  # that old sha (the receipt names a head, and an older one does not match the receipt of the current one)
  [[ $given_head =~ ^[0-9a-f]{40}$ ]] || die "usage: --head is a 40 character lower case hex sha" 2
  HEAD="$given_head"
else
HEAD="$(cm_pr_head "$repo" "$pr")" || { [ "$mode" = check ] && { echo "refused: the head of $KEY could not be read, so no receipt can be matched to it"; exit 1; }; die "the head of $KEY could not be read (gh); no receipt written" 1; }
fi

if [ "$mode" = check ]; then
  [ -f "$RECEIPT" ] || { echo "refused: no receipt for step '$step' and $KEY at its current head (run scripts/ready-gate.sh $step --repo $repo --pr $pr)"; exit 1; }
  max="$(cm_cfg .ready_gate.max_age_min 60)"; [[ $max =~ ^[1-9][0-9]*$ ]] || max=60
  # a strict shape: exactly these keys, a non-empty list of checks that are ALL ok, parity ok, clean true, and the same step, key and head
  v="$(jq -r --argjson now "$NOW" --argjson max "$max" --arg s "$step" --arg k "$KEY" --arg h "$HEAD" '
        def okcheck: type == "object" and (keys == ["name", "ok"]) and (.name | type == "string" and length > 0) and .ok == true;
        if (type != "object") or ((keys | sort) != ["at", "checks", "clean", "head", "key", "parity", "step", "version"]) then "unreadable"
        elif .version != 1 or .step != $s or (.at | type) != "number" or (.key | type) != "string" or (.head | type) != "string" then "unreadable"
        elif (.clean | type) != "boolean" or (.checks | type) != "array" or (.parity | type) != "object" or ((.parity | keys | sort) != ["lines", "ok"]) then "unreadable"
        elif .key != $k then "other-subject"
        elif .head != $h then "other-head"
        elif .clean != true then "red"
        elif (.checks | length) == 0 or ((.checks | all(okcheck)) | not) or .parity.ok != true then "inconsistent"
        elif ($now - .at) > ($max * 60) then "stale"
        elif ($now - .at) < -60 then "unreadable"
        else "ok" end' "$RECEIPT" 2>/dev/null)" || v=unreadable
  case "$v" in
    ok) echo "ok: fresh clean receipt for step '$step', $KEY at ${HEAD:0:12}"; exit 0 ;;
    red) echo "refused: the receipt for step '$step' is red (see scripts/ready-gate.sh $step --repo $repo --pr $pr)"; exit 1 ;;
    stale) echo "refused: the receipt for step '$step' is older than $max minutes (run scripts/ready-gate.sh $step --repo $repo --pr $pr again)"; exit 1 ;;
    other-subject) echo "refused: the receipt is for another pull request"; exit 1 ;;
    other-head) echo "refused: the receipt is for an older head of $KEY (the head is now ${HEAD:0:12}); run scripts/ready-gate.sh $step --repo $repo --pr $pr again"; exit 1 ;;
    inconsistent) echo "refused: the receipt says clean but its checks or parity are not all ok, or it has no checks"; exit 1 ;;
    *) echo "refused: the receipt for step '$step' is unreadable or not of the expected shape"; exit 1 ;;
  esac
fi

dir="$(cm_cfg .ready_gate.dir preflight)"; case "$dir" in /*) ;; *) dir="$SKILL/$dir" ;; esac
spec="$dir/$step.yaml"
tmo="$(cm_cfg .ready_gate.check_timeout_s 60)"; [[ $tmo =~ ^[1-9][0-9]*$ ]] || tmo=60
results="[]"; clean=1
if [ ! -f "$spec" ]; then
  echo "red: no preflight file for step '$step' ($spec)"; clean=0
else
  docs="$(yq -o=json -I=0 '.' "$spec" 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${docs:-0}" != 1 ]; then echo "red: $spec is not exactly one YAML document ($docs found)"; clean=0; checks='[]'
  else checks="$(yq -o=json -I=0 '.checks // []' "$spec" 2>/dev/null)"; fi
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

# the head must not have moved while the checks ran
HEAD2="$(cm_pr_head "$repo" "$pr")" || { echo "red: the head of $KEY could not be read again after the checks; no receipt written"; exit 1; }
[ "$HEAD2" = "$HEAD" ] || { echo "red: the head of $KEY moved from ${HEAD:0:12} to ${HEAD2:0:12} during the run; no receipt written"; exit 1; }
mkdir -p "$RDIR" 2>/dev/null || die "cannot create $RDIR" 2
cflag=false; [ "$clean" = 1 ] && cflag=true
tmp="$(mktemp "$RDIR/.receipt.XXXXXX")" || die "cannot write in $RDIR" 2
if jq -n --arg s "$step" --arg k "$KEY" --arg h "$HEAD" --argjson at "$NOW" --argjson clean "$cflag" --argjson checks "$results" --argjson pok "$pok" \
     --argjson lines "$(printf '%s\n' "$plines" | jq -R . | jq -sc .)" \
     '{version: 1, step: $s, key: $k, head: $h, at: $at, clean: $clean, checks: $checks, parity: {ok: $pok, lines: $lines}}' > "$tmp" && mv "$tmp" "$RECEIPT"; then :; else rm -f "$tmp"; die "cannot write the receipt" 2; fi
if [ "$clean" = 1 ]; then echo "clean: receipt written for step '$step', $KEY at ${HEAD:0:12}"; exit 0; fi
echo "red: receipt written for step '$step' with clean=false"; exit 1
