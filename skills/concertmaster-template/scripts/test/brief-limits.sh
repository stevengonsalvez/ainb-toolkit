#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# brief-limits.sh (test): every brief-shaped place carries the brief rules in the same words: a time box and a wait cap,
# CI output printed to the job log (not only the job summary), and the lane leave line; every placeholder they use is in the
# placeholder map, and the config example gives the limits real values. A text lint, so a template edit cannot drop or reword
# them. THE LINT IS TESTED TOO: the same checks run on mutated copies of the files (a rule line deleted, a map row deleted, a
# limit value removed) and each mutant must FAIL, so the lint cannot pass with the limits removed.
# Reads the skill's own files only; no network, no git.
#
#   scripts/test/brief-limits.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SK="$HERE/../.."
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
command -v yq >/dev/null 2>&1 || { echo "missing dependency: yq" >&2; exit 1; }
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-brief-limits.XXXXXX")" || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
for f in "$SK/references/lanes.md" "$SK/references/review-briefs.md" "$SK/config.example.yaml"; do [ -r "$f" ] || { echo "cannot read $f" >&2; exit 1; }; done

# the text of one "## <heading prefix>" section; the footer template holds a "## Rules" line inside its fence, so it is cut by range
range() { awk -v a="$2" -v b="$3" 'index($0, "## " a) == 1 {on=1; next} index($0, "## " b) == 1 {on=0} on' "$1"; }

# lint <lanes.md> <review-briefs.md> <config>: prints one line per failed check, nothing when the three files are clean
lint() {
  local lanes="$1" review="$2" cfg="$3" foot lead map p used
  foot="$(range "$lanes" "Common footer" "Lead charter")"; lead="$(range "$lanes" "Standing lead footer" "Standing lane rules")"
  has() { [ -n "$2" ] && grep -qF -- "$3" <<<"$2" || echo "$1"; }
  has "common footer: time box"                 "$foot" 'Time box: finish this task within {{time_box_min}} minutes.'
  has "common footer: wait cap"                 "$foot" 'Wait cap: never wait more than {{wait_cap_min}} minutes'
  has "common footer: CI output to the job log" "$foot" 'printed to the job LOG'
  has "common footer: not only the job summary" "$foot" 'not only written to the job'
  has "common footer: lane leave line"          "$foot" 'Leave without asking, report after: {{lane_leave}}.'
  has "lead footer: subagent briefs carry both" "$lead" 'carries a time box and a wait cap'
  has "lead footer: CI output to the log"       "$lead" 'job log, not only to the job summary'
  has "review briefs: time box"                 "$(cat "$review")" 'Time box: finish the review in {{review_time_box_min}} minutes'
  has "review briefs: wait cap"                 "$(cat "$review")" 'Wait cap: never wait more than {{wait_cap_min}}'
  has "review briefs: CI read from the log"     "$(cat "$review")" 'job LOG'
  # every placeholder the three briefs use for these limits is a row of the placeholder map
  map="$(sed -n '/^## Placeholder map/,/^## Reporting contract/p' "$lanes")"
  used="$(printf '%s\n%s\n' "$foot" "$lead" | grep -o '{{\(time_box_min\|wait_cap_min\|lane_leave\)}}' | sort -u)"
  [ -n "$used" ] || echo "footers use no limit placeholder at all"
  for p in $used; do grep -qF -- "\`$p\`" <<<"$map" || grep -qF -- "$p" <<<"$map" || echo "placeholder map lacks $p"; done
  for p in time_box_min wait_cap_min lane_leave; do grep -qF -- "{{$p}}" <<<"$map" || echo "placeholder map lacks {{$p}}"; done
  # the config gives the limits real values
  yq -e '(.brief_limits.time_box_min | tag) == "!!int" and .brief_limits.time_box_min > 0' "$cfg" >/dev/null 2>&1 || echo "config: brief_limits.time_box_min is not a positive whole number"
  yq -e '(.brief_limits.wait_cap_min | tag) == "!!int" and .brief_limits.wait_cap_min > 0' "$cfg" >/dev/null 2>&1 || echo "config: brief_limits.wait_cap_min is not a positive whole number"
  yq -e '.lane_leave | tag == "!!seq" and length >= 1' "$cfg" >/dev/null 2>&1 || echo "config: lane_leave is not a non-empty list"
}

LANES="$SK/references/lanes.md"; REVIEW="$SK/references/review-briefs.md"; CFG="$SK/config.example.yaml"
OUT="$(lint "$LANES" "$REVIEW" "$CFG")"
[ -z "$OUT" ] && pass "the shipped files pass the lint" || fail "the shipped files pass the lint" "$(printf '%s' "$OUT" | tr '\n' ';')"

# mutants: each removes one thing the lint is meant to guard, and the lint must report something
mutant() { # <name> <file kind: lanes|review|cfg> <sed expression>
  local l="$LANES" r="$REVIEW" c="$CFG" out
  case "$2" in
    lanes) sed -e "$3" "$LANES" > "$ROOT/lanes.md"; l="$ROOT/lanes.md" ;;
    review) sed -e "$3" "$REVIEW" > "$ROOT/review.md"; r="$ROOT/review.md" ;;
    cfg) sed -e "$3" "$CFG" > "$ROOT/cfg.yaml"; c="$ROOT/cfg.yaml" ;;
  esac
  out="$(lint "$l" "$r" "$c")"
  [ -n "$out" ] && pass "the lint FAILS when $1" || fail "the lint FAILS when $1" "it passed with that change"
}
mutant "the footer time box line is deleted"          lanes  '/Time box: finish this task within/,/carry on with what does not depend on it\./d'
mutant "the footer wait cap wording is changed"       lanes  's/Wait cap: never wait more than/Wait for as long as needed than/'
mutant "the CI-log rule is deleted"                   lanes  '/printed to the job LOG/,/summary, and you read it from the log\./d'
mutant "the lane leave line is deleted"               lanes  '/Leave without asking, report after: {{lane_leave}}/d'
mutant "the lead footer sentence is deleted"          lanes  '/^Every brief a lead writes for a subagent/,/from CI to the job log, not only to the job summary\./d'
mutant "the placeholder map row for the limits is deleted" lanes '/^| `{{time_box_min}}`/d'
mutant "the placeholder map row for lane_leave is deleted" lanes '/^| `{{lane_leave}}`/d'
mutant "the review brief wait cap is deleted"         review '/Wait cap: never wait more than/d'
mutant "the review brief time box is deleted"         review '/Time box: finish the review in/d'
mutant "brief_limits has no values"                   cfg    's/^  time_box_min: 90/  time_box_min:/; s/^  wait_cap_min: 20/  wait_cap_min:/'
mutant "brief_limits holds a word, not a number"      cfg    's/^  wait_cap_min: 20/  wait_cap_min: soon/'
mutant "lane_leave is emptied"                        cfg    '/^  - local-read/d; /^  - fixture-read/d; /^  - ci-read/d; /^  - draft-pr/d'
printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
