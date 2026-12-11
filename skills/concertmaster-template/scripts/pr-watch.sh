#!/usr/bin/env bash
# pr-watch.sh: wait on ONE pull request at ONE head until it reaches a state someone acts on, then print it and exit.
# A watch that woke on any comment woke while CI was still running, and turns were spent polling by hand.
#
#   scripts/pr-watch.sh <pr> <40-hex head sha> [--interval <s>] [--max <s>]
#
# It exits only on a terminal state, one line on stdout:
#   merged | closed                         the PR is finished
#   head-moved <new sha>                    a push replaced the head: the verdict and the gates of the old head are void
#   ready checks=<pass>/<total> review=<the first line of scripts/review-verdict.sh>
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
# Liveness: every pass writes `<epoch> <interval> <pid>` to $CM_HOME/watch/pr-<pr>.alive (scripts/watch-check.sh).
#   error <review-verdict line>             the verdict can never come (config unreadable, repo out of scope): exit 1
# Exit: 0 a terminal state; 1 error; 3 timeout; 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:-}"; HEAD="${2:-}"; shift 2 2>/dev/null || true
[[ "$PR" =~ ^[0-9]+$ && "$HEAD" =~ ^[0-9a-f]{40}$ ]] || { cm_warn "usage: pr-watch.sh <pr> <40-hex head sha> [--interval <s>] [--max <s>]"; exit 2; }
INTERVAL=180; MAX=3600
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) [[ "${2:-}" =~ ^[0-9]+$ ]] || exit 2; INTERVAL="$2"; shift ;;
    --max) [[ "${2:-}" =~ ^[0-9]+$ ]] || exit 2; MAX="$2"; shift ;;
    *) cm_warn "pr-watch.sh: unknown arg: $1"; exit 2 ;;
  esac
  shift
done
[ "$INTERVAL" -ge "${CM_PR_WATCH_MIN_INTERVAL:-60}" ] || { cm_warn "pr-watch.sh: --interval under 60 s spends the shared GitHub budget (hard rule 19)"; exit 2; }
SLUG="$CM_ORG/$CM_REPO"
AUTHORS="$(cm_cfg_json '.merge.in_session_review_authors | arrays' '[]')"
DIR="$CM_HOME/watch"; mkdir -p "$DIR" || exit 1
start="$(date +%s)"; pending="no read yet"
while :; do
  printf '%s %s %s\n' "$(date +%s)" "$INTERVAL" "$$" > "$DIR/pr-$PR.alive"
  if v="$(cm_timeout "${CM_GH_TIMEOUT:-60}" gh pr view "$PR" -R "$SLUG" --json state,headRefOid,statusCheckRollup,comments 2>/dev/null)" \
     && jq -e '.state | type == "string"' >/dev/null 2>&1 <<<"$v"; then
    state="$(jq -r '.state' <<<"$v")"; cur="$(jq -r '.headRefOid' <<<"$v")"
    case "$state" in MERGED) echo merged; exit 0 ;; CLOSED) echo closed; exit 0 ;; esac
    [ "$cur" = "$HEAD" ] || { echo "head-moved $cur"; exit 0; }
    # a check run is finished when its status is COMPLETED; a status context when its state is not PENDING or EXPECTED
    read -r total done ok < <(jq -r '[.statusCheckRollup[]?
        | if .__typename == "StatusContext" then {fin: ((.state // "") | IN("PENDING", "EXPECTED") | not), ok: (.state == "SUCCESS")}
          else {fin: ((.status // "") == "COMPLETED"), ok: ((.conclusion // "") | IN("SUCCESS", "SKIPPED", "NEUTRAL"))} end]
      | "\(length) \(map(select(.fin)) | length) \(map(select(.ok)) | length)"' <<<"$v")
    if [ "$done" = "$total" ]; then
      rv="$("$HERE/review-verdict.sh" "$PR" "$HEAD" 2>/dev/null | head -n 1)"
      # the machine line comes last (references/lanes.md § Review of record): until it is posted at this head the review is
      # not done (the grammar of scripts/review-verdict.sh: APPROVED needs the full head, CHANGES_REQUESTED 7 to 40 hex)
      posted="$(jq -r --argjson who "$AUTHORS" --arg h "$HEAD" '[.comments[]?
          | select(((.author.login // "") | ascii_downcase) as $l | $who | map(ascii_downcase) | index($l))
          | .body | capture("\\Ain-session review: (/codex:review|/review) (?<v>APPROVED|CHANGES_REQUESTED) at (?<s>[0-9a-f]{7,40})\\s*\\z")?
          | select(.s as $s | if .v == "APPROVED" then $s == $h else ($h | startswith($s)) end)] | length' <<<"$v" 2>/dev/null)"
      case "$rv" in
        # a verdict that can never change (config unreadable, repo out of scope) ends the watch as an error
        *config-unreadable*|*repo-out-of-scope*) echo "error $rv"; exit 1 ;;
      esac
      if [ "${posted:-0}" -gt 0 ] 2>/dev/null; then echo "ready checks=$ok/$total review=${rv:-unread}"; exit 0; fi
      pending="review of record at $HEAD"
    else
      pending="checks $done/$total finished"
    fi
  else
    pending="gh pr view failed (retried next pass)"
  fi
  [ $(( $(date +%s) - start + INTERVAL )) -le "$MAX" ] || { echo "timeout $pending"; exit 3; }
  sleep "$INTERVAL"
done
