#!/usr/bin/env bash
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# brief-limits.sh (test): every brief-shaped place carries the brief rules in the same words: a time box and a wait cap,
# CI output printed to the job log (not only the job summary), and the lane leave line; the placeholders they use are in
# the placeholder map and the config example. A text lint, so a template edit cannot drop or reword them. Reads the
# skill's own files only; no network, no git.
#
#   scripts/test/brief-limits.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$HERE/../.."
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
LANES="$SK/references/lanes.md"; REVIEW="$SK/references/review-briefs.md"; CFG="$SK/config.example.yaml"
for f in "$LANES" "$REVIEW" "$CFG"; do [ -r "$f" ] || { echo "cannot read $f" >&2; exit 1; }; done
# the text of one "## <heading prefix>" section of a file; the footer template holds a "## Rules" line inside its fence, so it is cut by range
range() { awk -v a="$2" -v b="$3" 'index($0, "## " a) == 1 {on=1; next} index($0, "## " b) == 1 {on=0} on' "$1"; }
has() { # has <label> <text> <fixed string>
  [ -n "$2" ] || { fail "$1" "section not found or empty"; return; }
  grep -qF -- "$3" <<<"$2" && pass "$1" || fail "$1" "missing: $3"
}
FOOT="$(range "$LANES" "Common footer" "Lead charter")"
LEAD="$(range "$LANES" "Standing lead footer" "Standing lane rules")"
has "common footer: time box"          "$FOOT" 'Time box: finish this task within {{time_box_min}} minutes.'
has "common footer: wait cap"          "$FOOT" 'Wait cap: never wait more than {{wait_cap_min}} minutes'
has "common footer: CI output to the job log" "$FOOT" 'printed to the job LOG'
has "common footer: not only the job summary" "$FOOT" 'not only written to the job'
has "common footer: lane leave line"   "$FOOT" 'Leave without asking, report after: {{lane_leave}}.'
has "lead footer: briefs for subagents carry both" "$LEAD" 'carries a time box and a wait cap'
has "lead footer: CI output to the log" "$LEAD" 'job log, not only to the job summary'
has "reviewer and author briefs: time box and wait cap" "$(cat "$REVIEW")" 'Wait cap: never wait more than {{wait_cap_min}}'
has "reviewer brief: CI read from the log" "$(cat "$REVIEW")" 'job LOG'
for p in time_box_min wait_cap_min lane_leave; do
  grep -qF "{{$p}}" <<<"$(sed -n '/^## Placeholder map/,/^## Reporting contract/p' "$LANES")" && pass "placeholder map names {{$p}}" || fail "placeholder map names {{$p}}" "not in the map"
done
grep -q '^brief_limits:' "$CFG" && grep -q '^lane_leave:' "$CFG" && pass "config example has brief_limits and lane_leave" || fail "config example" "brief_limits or lane_leave missing"
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
