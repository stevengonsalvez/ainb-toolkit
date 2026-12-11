#!/usr/bin/env bash
# review-round.sh: the review cap. A pull request gets at most review.max_rounds review rounds (default 3, and never more than
# 3), one round per head. At the cap the concertmaster writes the residual risk and proceeds, or stops; it never opens another round.
#
#   scripts/review-round.sh <repo> <pr>                              # how many rounds are recorded; says "cap reached" at the cap
#   scripts/review-round.sh <repo> <pr> <head> --round N [--reset]   # start round N for this head: records it, or refuses past the cap
#
# <head> is the FULL 40 character lower case hex head sha; a short one is refused (two spellings of one head must never count
# as two rounds, and a short sha can be matched by a second commit). Rounds are lines in $CM_HOME/review-rounds.jsonl:
# {key, head, at}, where key is `<github.org>/<repo>#<pr>`, so the same repo name under another org or the same number in another repo is
# another thread. A head already recorded is the same round (a re-run is a no-op, never a new round). Round 1 carries the threat
# model and the full acceptance list; rounds 2 and 3 read the delta only (references/review-briefs.md).
#
# --round N is MANDATORY with a head: the round the caller believes this is (it knows it from the PR's own record). When N is 2
# or more the state must already hold at least N-1 rounds for this PR: a missing or shortened state file (a wiped $CM_HOME, a
# restored backup) would otherwise restart the count at 1 and hand out a fresh cap. It is then refused, unless --reset says the
# loss is known and accepted. Without --round a start is refused (exit 2), so the safeguard cannot be skipped by leaving it out.
# The key is lower case (`org/repo#number`), because GitHub names are not case sensitive.
# Reads and writes of the file run under a lock: the directory `<state file>.lock` (mkdir) holding the owner's pid (a renamed file). A lock
# whose pid is no longer running (or that has had no pid for CM_REVIEW_LOCK_GRACE_S, default 5 s) is broken under a second lock,
# `<lock>.breaker`, after reading the pid again; one held by a live process is waited for and then refused, naming the lock path.
# No `mv -T`: the same code runs on Linux and stock macOS.
#
# Exit: 0 a round was recorded or already was, or the count was read; 1 refused: the cap is reached and this head is a new round
# (the line "cap reached: rule the residual risk or stop" is printed), or the state does not support --round N; 2 usage, a bad head, a
# cap config above 3. Config: review.max_rounds (whole number 1 to 3; default 3). Env CM_REVIEW_MAX_ROUNDS wins. Clock: CM_NOW.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'review-round: %s\n' "$1" >&2; exit "${2:-1}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
case "${1:-}" in -h|--help) sed -n '2,30p' "$0"; exit 0 ;; esac
pos=(); roundn=""; reset=0
while [ $# -gt 0 ]; do
  case "$1" in
    --round) [ $# -ge 2 ] || die "usage: --round needs a number" 2; roundn="$2"; shift 2 ;;
    --reset) reset=1; shift ;;
    -*) die "usage: review-round.sh <repo> <pr> [<head> [--round N] [--reset]]" 2 ;;
    *) pos+=("$1"); shift ;;
  esac
done
[ "${#pos[@]}" -ge 2 ] && [ "${#pos[@]}" -le 3 ] || die "usage: review-round.sh <repo> <pr> [<head> [--round N] [--reset]]" 2
repo="${pos[0]}"; pr="${pos[1]}"; head="${pos[2]:-}"
[[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || die "usage: bad repo name" 2
[[ $pr =~ ^[1-9][0-9]*$ ]] || die "usage: the pr is a number" 2
[ -n "$CM_ORG" ] || die "github.org is not set: the state is keyed on org/repo#number" 2
[[ $CM_ORG =~ ^[A-Za-z0-9._-]+$ ]] || die "github.org is not a plain name" 2
if [ -n "$head" ]; then [[ $head =~ ^[0-9a-f]{40}$ ]] || die "usage: the head is the full 40 character lower case hex sha" 2; fi
[ -z "$roundn" ] || [[ $roundn =~ ^[1-9]$ ]] || die "usage: --round is a number from 1 to 9" 2
[ -z "$roundn" ] || [ -n "$head" ] || die "usage: --round goes with a head" 2
[ -z "$head" ] || [ -n "$roundn" ] || die "usage: --round N is mandatory with a head (the round the PR's own record says this is); without it a lost state file would restart the count" 2
max="${CM_REVIEW_MAX_ROUNDS:-$(cm_cfg .review.max_rounds 3)}"
[[ $max =~ ^[1-9][0-9]*$ ]] || die "review.max_rounds must be a whole number of 1 to 3, got '$max'" 2
[ "$max" -le 3 ] || die "review.max_rounds is $max: a cap above 3 is refused (the cap is 3)" 2
FILE="$CM_HOME/review-rounds.jsonl"
NOW="${CM_NOW:-$(date +%s)}"
KEY="$(printf '%s' "$CM_ORG/$repo" | tr '[:upper:]' '[:lower:]')#$pr"
CAP="cap reached: rule the residual risk or stop"

LOCKDIR="$FILE.lock"
LOCK_TRIES="${CM_REVIEW_LOCK_TRIES:-100}"; [[ $LOCK_TRIES =~ ^[1-9][0-9]*$ ]] || LOCK_TRIES=100
# test-only pauses (CM_TEST=1): HOLD sits inside the lock between the cap check and the write, STALE_PAUSE sits between seeing a dead owner and breaking its lock
pause() { [ "${CM_TEST:-}" = 1 ] && [[ ${1:-} =~ ^[0-9]+$ ]] && sleep "$1"; return 0; }
BREAKER="$LOCKDIR.breaker"
# take: `mkdir` the lock (atomic on every filesystem and OS, no `mv -T`), then put our pid in it by renaming a file (a file rename is
# atomic everywhere). A lock seen with no pid is a start still taking it, never a dead one, until it is LOCK_GRACE seconds old.
LOCK_GRACE="${CM_REVIEW_LOCK_GRACE_S:-5}"; [[ $LOCK_GRACE =~ ^[0-9]+$ ]] || LOCK_GRACE=5
take() {
  mkdir "$LOCKDIR" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$LOCKDIR/pid.$$" 2>/dev/null && mv -f -- "$LOCKDIR/pid.$$" "$LOCKDIR/pid" 2>/dev/null && return 0
  rm -f -- "${LOCKDIR:?}/pid" "${LOCKDIR:?}/pid.$$" 2>/dev/null; rmdir -- "$LOCKDIR" 2>/dev/null; return 1
}
age_of() { local m; m="$(stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1" 2>/dev/null)" || { echo 0; return; }; echo $(( $(date +%s) - m )); }
# stale <pid or empty>: the lock's owner is gone (a pid not running, or no pid past the grace)
stale() { if [[ ${1:-} =~ ^[0-9]+$ ]]; then ! kill -0 "$1" 2>/dev/null; else [ -d "$LOCKDIR" ] && [ "$(age_of "$LOCKDIR")" -gt "$LOCK_GRACE" ]; fi; }
# break_stale <pid seen>: one breaker at a time (the `mkdir` of $BREAKER is a second lock). Under it the pid is read AGAIN and the lock is
# removed only when it still holds the same dead owner. While a stale lock exists no start can create a new one, and breakers run one by
# one, so a lock taken after the old one went can never be removed and two starts never hold the lock together (#249). A breaker that died
# holding $BREAKER leaves an empty directory; one older than 60 s is removed. shortcut: two starts that both find such a dead breaker in
# the same instant can, in a tiny window, remove a fresh one; it needs a breaker to die mid-break first.
break_stale() {
  local seen="${1:-}" now
  pause "${CM_REVIEW_STALE_PAUSE_S:-}"
  if ! mkdir "$BREAKER" 2>/dev/null; then
    [ "$(age_of "$BREAKER")" -le 60 ] || rmdir -- "$BREAKER" 2>/dev/null
    return 0
  fi
  now="$(head -n 1 "$LOCKDIR/pid" 2>/dev/null)"
  if [ "$now" = "$seen" ] && stale "$now"; then rm -f -- "${LOCKDIR:?}"/pid* 2>/dev/null; rmdir -- "$LOCKDIR" 2>/dev/null; fi
  rmdir -- "$BREAKER" 2>/dev/null
  return 0
}
release() { [ "$(head -n 1 "$LOCKDIR/pid" 2>/dev/null)" = "$$" ] || return 0; rm -f "$LOCKDIR/pid" 2>/dev/null; rmdir "$LOCKDIR" 2>/dev/null; }
lock() {
  local n=0 holder
  mkdir -p "$CM_HOME" 2>/dev/null || die "cannot create $CM_HOME" 1
  while ! take; do
    holder="$(head -n 1 "$LOCKDIR/pid" 2>/dev/null)"
    # a lock whose recorded pid is no longer running was left by a start that died
    if stale "$holder"; then break_stale "$holder"; continue; fi
    n=$((n + 1))
    [ "$n" -le "$LOCK_TRIES" ] || die "the review state is locked: $LOCKDIR is held by $([ -n "$holder" ] && echo "pid $holder, which is running" || echo "an unknown start"); if it is a leftover remove that directory" 1
    sleep 0.1
  done
  trap release EXIT
}
heads_of() { # the recorded heads for this key, one per line, sorted and unique
  [ -s "$FILE" ] || return 0
  jq -r --arg k "$KEY" 'select(.key == $k) | .head' "$FILE" 2>/dev/null | sort -u || return 1
}

if [ -z "$head" ]; then
  heads="$(heads_of)" || die "$FILE is not a JSON lines file" 1
  n=0; [ -n "$heads" ] && n="$(printf '%s\n' "$heads" | wc -l | tr -d ' ')"
  printf 'rounds %s of %s for %s\n' "$n" "$max" "$KEY"
  [ "$n" -lt "$max" ] || echo "$CAP"
  exit 0
fi

lock
if [ -s "$FILE" ] && ! jq -e . "$FILE" >/dev/null 2>&1; then die "$FILE is not a JSON lines file" 1; fi
heads="$(heads_of)" || die "$FILE is not a JSON lines file" 1
n=0; [ -n "$heads" ] && n="$(printf '%s\n' "$heads" | wc -l | tr -d ' ')"
# the same head is the same round
if [ -n "$heads" ] && printf '%s\n' "$heads" | grep -qxF -- "$head"; then
  printf 'round already recorded for %s: %s of %s for %s\n' "$head" "$n" "$max" "$KEY"
  exit 0
fi
# a caller that says this is round N or later needs a state that holds N-1 rounds
if [ -n "$roundn" ] && [ "$roundn" -ge 2 ] && [ "$n" -lt $((roundn - 1)) ] && [ "$reset" = 0 ]; then
  [ -e "$FILE" ] && why="the state holds $n round(s) for $KEY" || why="there is no state file ($FILE)"
  die "refused: this is round $roundn but $why; a lost or shortened state would restart the cap. Check the PR's own record; pass --reset only if the loss is known and accepted" 1
fi
if [ "$n" -ge "$max" ]; then
  printf 'refused: %s has had %s of %s rounds. %s\n' "$KEY" "$n" "$max" "$CAP"
  exit 1
fi
pause "${CM_REVIEW_HOLD_S:-}"   # test only: hold the lock between the cap check and the write
jq -nc --arg k "$KEY" --arg h "$head" --argjson at "$NOW" '{key: $k, head: $h, at: $at}' >> "$FILE" || die "cannot write $FILE" 1
n=$((n + 1))
printf 'round %s of %s for %s (head %s)\n' "$n" "$max" "$KEY" "$head"
if [ "$n" = 1 ]; then echo "round 1: the threat model and the full acceptance list"; else echo "round $n: read the delta since the last head only"; fi
[ "$n" -lt "$max" ] || echo "last round: at the cap the concertmaster writes the residual risk and proceeds, or stops"
exit 0
