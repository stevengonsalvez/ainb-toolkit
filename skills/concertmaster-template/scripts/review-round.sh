#!/usr/bin/env bash
# review-round.sh: the review cap. A pull request gets at most review.max_rounds review rounds (default 3), one round per
# head. At the cap the concertmaster writes the residual risk and proceeds, or stops; it never opens another round.
#
#   scripts/review-round.sh <repo> <pr>                 # how many rounds are recorded; says "cap reached" at the cap
#   scripts/review-round.sh <repo> <pr> <head-sha>      # start the round for this head: records it, or refuses past the cap
#
# Rounds are lines in $CM_HOME/review-rounds.jsonl: {repo, pr, head, at}. A head already recorded is the same round
# (a re-run is a no-op, never a new round). Round 1 carries the threat model and the full acceptance list; rounds 2 and
# 3 read the delta only (references/review-briefs.md).
#
# Exit: 0 a round was recorded or already was, or the count was read; 1 refused: the cap is reached and this head is a
# new round (the line "cap reached: rule the residual risk or stop" is printed); 2 usage.
# Config: review.max_rounds (whole number, 1 or more; default 3). Env CM_REVIEW_MAX_ROUNDS wins. Clock: CM_NOW.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'review-round: %s\n' "$1" >&2; exit "${2:-1}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
case "${1:-}" in -h|--help) sed -n '2,15p' "$0"; exit 0 ;; esac
[ $# -ge 2 ] && [ $# -le 3 ] || die "usage: review-round.sh <repo> <pr> [<head-sha>]" 2
repo="$1"; pr="$2"; head="${3:-}"
[[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || die "usage: bad repo name" 2
[[ $pr =~ ^[1-9][0-9]*$ ]] || die "usage: the pr is a number" 2
if [ -n "$head" ]; then [[ $head =~ ^[0-9a-f]{7,40}$ ]] || die "usage: the head is a 7 to 40 character lower case hex sha" 2; fi
max="${CM_REVIEW_MAX_ROUNDS:-$(cm_cfg .review.max_rounds 3)}"
[[ $max =~ ^[1-9][0-9]*$ ]] || die "review.max_rounds must be a whole number of 1 or more, got '$max'" 2
FILE="$CM_HOME/review-rounds.jsonl"
NOW="${CM_NOW:-$(date +%s)}"

heads=""
if [ -s "$FILE" ]; then
  heads="$(jq -r --arg r "$repo" --argjson p "$pr" 'select(.repo == $r and .pr == $p) | .head' "$FILE" 2>/dev/null)" \
    || die "$FILE is not a JSON lines file" 1
fi
n=0; [ -n "$heads" ] && n="$(printf '%s\n' "$heads" | sort -u | wc -l | tr -d ' ')"
CAP="cap reached: rule the residual risk or stop"

if [ -z "$head" ]; then
  printf 'rounds %s of %s for %s#%s\n' "$n" "$max" "$repo" "$pr"
  [ "$n" -lt "$max" ] || echo "$CAP"
  exit 0
fi
# the same head is the same round
if [ -n "$heads" ] && printf '%s\n' "$heads" | grep -qxF -- "$head"; then
  printf 'round already recorded for %s: %s of %s for %s#%s\n' "$head" "$n" "$max" "$repo" "$pr"
  exit 0
fi
if [ "$n" -ge "$max" ]; then
  printf 'refused: %s#%s has had %s of %s rounds. %s\n' "$repo" "$pr" "$n" "$max" "$CAP"
  exit 1
fi
mkdir -p "$CM_HOME" 2>/dev/null || die "cannot create $CM_HOME" 1
jq -nc --arg r "$repo" --argjson p "$pr" --arg h "$head" --argjson at "$NOW" '{repo: $r, pr: $p, head: $h, at: $at}' >> "$FILE" \
  || die "cannot write $FILE" 1
n=$((n + 1))
printf 'round %s of %s for %s#%s (head %s)\n' "$n" "$max" "$repo" "$pr" "$head"
if [ "$n" = 1 ]; then echo "round 1: the threat model and the full acceptance list"; else echo "round $n: read the delta since the last head only"; fi
[ "$n" -lt "$max" ] || echo "last round: at the cap the concertmaster writes the residual risk and proceeds, or stops"
exit 0
