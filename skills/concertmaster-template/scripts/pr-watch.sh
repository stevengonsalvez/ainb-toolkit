#!/usr/bin/env bash
# pr-watch.sh: wait on ONE pull request at ONE head until it reaches a state someone acts on, then print it and exit.
# A watch that woke on any comment woke while CI was still running, and turns were spent polling by hand.
#
#   scripts/pr-watch.sh <pr> <40-hex head sha> [--interval <s>] [--max <s>]
#
# It exits only on a terminal state, one line on stdout:
#   merged | closed                         the PR is finished
#   head-moved <new sha>                    a push replaced the head: the verdict and the gates of the old head are void
#   ready checks=<pass>/<total> review=<the first line of scripts/review-verdict.sh, a passing one>
#   review-posted checks=<pass>/<total> review=<that first line, not passing: CHANGES_REQUESTED, NONE, UNNOTED ...>
#                                           every check run at the head is finished (success, failure, cancelled,
#                                           timed out, skipped, neutral, action required) AND the review of record's
#                                           machine line is posted at this head by a login in merge.in_session_review_authors
#                                           (read from the comments, so an author lane on a host without the merging lane's
#                                           journal still wakes; the review= field is the gate's own reading, which counts
#                                           only journaled ids and may say NONE there); a failed check or a CHANGES_REQUESTED is still "ready":
#                                           the watch ends, the reader judges
#   timeout <what is still pending>         --max passed first (exit 3): re-arm or look
# Each pass is one `gh pr view` (hard rule 19: --interval defaults to 180 s and may not be under 60), plus one
# review-verdict.sh call once the checks are finished. A failed gh call is retried next pass, never in a loop.
# Liveness: every pass writes `<epoch> <interval> <pid>` to $CM_HOME/watch/pr-<pr>.alive (scripts/watch-check.sh); a
# terminal state removes it, a timeout leaves it to age into WATCH DEAD. --max: default 1800 s, at most 3600 s; the
# deadline is checked before every read. A head that is not 40 hex, a rollup that is not a list, or no check at all
# (unless merge.per_repo.<repo>.wait_for_checks is false) is still pending, never ready. Only QUEUED runs left: the
# evidence command's reading decides (it waives runs that will never start, the billing case).
#   error <review-verdict line>             the verdict can never come (config unreadable, repo out of scope): exit 1
# Exit: 0 a terminal state; 1 error; 3 timeout; 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:-}"; HEAD="${2:-}"; shift 2 2>/dev/null || true
[[ "$PR" =~ ^[0-9]+$ && "$HEAD" =~ ^[0-9a-f]{40}$ ]] || { cm_warn "usage: pr-watch.sh <pr> <40-hex head sha> [--interval <s>] [--max <s>]"; exit 2; }
INTERVAL=180; MAX=1800
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) [[ "${2:-}" =~ ^[0-9]+$ ]] || exit 2; INTERVAL="$2"; shift ;;
    --max) [[ "${2:-}" =~ ^[0-9]+$ ]] && [ "$2" -le 3600 ] || { cm_warn "pr-watch.sh: --max takes whole seconds, at most 3600"; exit 2; }; MAX="$2"; shift ;;
    *) cm_warn "pr-watch.sh: unknown arg: $1"; exit 2 ;;
  esac
  shift
done
[ "$INTERVAL" -ge "${CM_PR_WATCH_MIN_INTERVAL:-60}" ] || { cm_warn "pr-watch.sh: --interval under 60 s spends the shared GitHub budget (hard rule 19)"; exit 2; }
SLUG="$CM_ORG/$CM_REPO"
AUTHORS="$(cm_cfg_json '.merge.in_session_review_authors | arrays' '[]')"
DIR="$CM_HOME/watch"; mkdir -p "$DIR" || exit 1
start="$(date +%s)"; pending="no read yet"
# a repo with no CI (merge.per_repo.<repo>.wait_for_checks: false) is finished with no check at all
WAIT_CHECKS="$(cm_cfg_json ".merge.per_repo[\"$CM_REPO\"].wait_for_checks | tostring" '"true"')"
finish() { rm -f -- "$DIR/pr-$PR.alive"; echo "$1"; exit "${2:-0}"; }   # a terminal state: the stamp goes with the watch
while :; do
  [ $(( $(date +%s) - start )) -le "$MAX" ] || { echo "timeout $pending"; exit 3; }
  printf '%s %s %s\n' "$(date +%s)" "$INTERVAL" "$$" > "$DIR/pr-$PR.alive"
  if v="$(cm_timeout "${CM_GH_TIMEOUT:-60}" gh pr view "$PR" -R "$SLUG" --json state,headRefOid,statusCheckRollup,comments 2>/dev/null)" \
     && jq -e '.state | type == "string"' >/dev/null 2>&1 <<<"$v"; then
    state="$(jq -r '.state' <<<"$v")"; cur="$(jq -r '.headRefOid // ""' <<<"$v")"
    case "$state" in MERGED) finish merged ;; CLOSED) finish closed ;; esac
    if ! [[ "$cur" =~ ^[0-9a-f]{40}$ ]]; then pending="the head is unreadable ($cur)"
    elif [ "$cur" != "$HEAD" ]; then finish "head-moved $cur"
    elif ! jq -e '.statusCheckRollup | type == "array"' >/dev/null 2>&1 <<<"$v"; then pending="the check rollup is unreadable"
    else
      # a check run is finished when its status is COMPLETED; a status context when its state is not PENDING or EXPECTED
      read -r total ndone ok queued < <(jq -r '[.statusCheckRollup[]
          | if .__typename == "StatusContext" then {fin: ((.state // "") | IN("PENDING", "EXPECTED") | not), ok: (.state == "SUCCESS"), q: false}
            else {fin: ((.status // "") == "COMPLETED"), ok: ((.conclusion // "") | IN("SUCCESS", "SKIPPED", "NEUTRAL")), q: ((.status // "") == "QUEUED")} end]
        | "\(length) \(map(select(.fin)) | length) \(map(select(.ok)) | length) \(map(select(.fin | not) | select(.q | not)) | length)"' <<<"$v")
      fin=0
      if [ "$total" = 0 ]; then [ "$WAIT_CHECKS" = '"false"' ] && fin=1 || pending="no check has started at $HEAD yet"
      elif [ "$ndone" = "$total" ]; then fin=1
      elif [ "$queued" = 0 ]; then
        # only QUEUED runs left: the evidence command waives runs that will never start (the billing case); use its reading
        ev="$(cm_timeout "${CM_GH_TIMEOUT:-60}" "$HERE/pr-evidence.sh" "$PR" "$HEAD" --json 2>/dev/null </dev/null)" || true
        if jq -e '(.reasons | type == "array") and ([.reasons[] | strings | select(startswith("checks-not-finished"))] | length == 0)' >/dev/null 2>&1 <<<"$ev"; then fin=1
        else pending="checks $ndone/$total finished (the rest queued)"; fi
      else pending="checks $ndone/$total finished"
      fi
      if [ "$fin" = 1 ]; then
        rv="$(cm_timeout "${CM_GH_TIMEOUT:-60}" "$HERE/review-verdict.sh" "$PR" "$HEAD" 2>/dev/null </dev/null | head -n 1)"
        case "$rv" in
          # a verdict that can never change (config unreadable, repo out of scope) ends the watch as an error
          *config-unreadable*|*repo-out-of-scope*) finish "error $rv" 1 ;;
        esac
        # the machine line comes last (references/lanes.md § Review of record): until it is posted at this head the review
        # is not done (the grammar of scripts/review-verdict.sh: APPROVED needs the full head, CHANGES_REQUESTED 7 to 40 hex)
        posted="$(jq -r --argjson who "$AUTHORS" --arg h "$HEAD" '[.comments[]?
            | select(((.author.login // "") | ascii_downcase) as $l | $who | map(ascii_downcase) | index($l))
            | .body | capture("\\Ain-session review: (/codex:review|/review) (?<v>APPROVED|CHANGES_REQUESTED) at (?<s>[0-9a-f]{7,40})\\s*\\z")?
            | select(.s as $s | if .v == "APPROVED" then $s == $h else ($h | startswith($s)) end)] | length' <<<"$v" 2>/dev/null)"
        if [ "${posted:-0}" -gt 0 ] 2>/dev/null; then
          # "ready" only when the gate's own reading passes; any other reading is "review-posted" (the reader judges)
          case "$rv" in
            "CLEAN codex=APPROVED "*|"MINOR codex=APPROVED "*|"CLEAN codex=DEGRADED "*|"MINOR codex=DEGRADED "*) finish "ready checks=$ok/$total review=$rv" ;;
            *) finish "review-posted checks=$ok/$total review=${rv:-unread}" ;;
          esac
        fi
        pending="review of record at $HEAD"
      fi
    fi
  else
    pending="gh pr view failed (retried next pass)"
  fi
  [ $(( $(date +%s) - start + INTERVAL )) -le "$MAX" ] || { echo "timeout $pending"; exit 3; }
  sleep "$INTERVAL"
done
