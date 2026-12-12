#!/usr/bin/env bash
# pr-watch.sh: wait on ONE pull request at ONE head until it reaches a state someone acts on, then print it and exit.
# A watch that woke on any comment woke while CI was still running, and turns were spent polling by hand.
#
#   scripts/pr-watch.sh <pr> <40-hex head sha> [--interval <s>] [--max <s>]
#
# It exits only on a terminal state, one line on stdout:
#   merged | closed                         the PR is finished
#   head-moved <new sha>                    a push replaced the head: the verdict and the gates of the old head are void
#   ready checks=<p>/<t> review=<line>      every check finished and passed (or never starts and the evidence command
#                                           waived it), the review of record's machine line is posted at this head, and
#                                           scripts/review-verdict.sh exits 0 with a passing pair for THIS head
#   checks-red checks=<p>/<t> review=<line> the same, but a check finished without passing: the reader judges
#   review-posted checks=<p>/<t> review=<line>  the machine line is posted but the gate's reading for this head does not
#                                           pass (CHANGES_REQUESTED, NONE, UNNOTED ...). The machine line is read from the
#                                           comments (a login in merge.in_session_review_authors), so an author lane on a
#                                           host without the merging lane's journal still wakes; review= is the gate's
#                                           own reading, which counts only journaled ids
#   error <review-verdict line>             the verdict can never come (config unreadable, repo out of scope): exit 1
#   timeout <what is still pending>         --max passed first (exit 3): re-arm or look
# Still pending, never terminal: a head that is not 40 hex, a rollup that is not a list of objects (or a status context
# with no state), no check at all (unless merge.per_repo.<repo>.wait_for_checks is false), QUEUED runs the evidence command
# does not positively waive (billing mode at this head, enough never-start runs, no check, API or evaluation failure), and a
# gate reading that is empty, failed or for another head.
# Each pass is one `gh pr view` (hard rule 19: --interval defaults to 180 s and may not be under 60), plus one bounded
# review-verdict.sh call once the checks are finished. A failed gh call is retried next pass, never in a loop.
# --max: default 1800 s, at most 3600 s; the deadline is checked before every read after the first.
# Liveness: every pass writes `<epoch> <interval> <pid>` to $CM_HOME/watch/pr-<pr>.alive (scripts/watch-check.sh); a
# terminal state removes it, a timeout leaves it to age into WATCH DEAD. The stamp is written to a new file and renamed
# over the old name (a symlink there is replaced, never followed); $CM_HOME/watch must be a real directory (mode 0700).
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
    --max) if ! [[ "${2:-}" =~ ^[0-9]+$ ]] || [ "$2" -gt 3600 ]; then cm_warn "pr-watch.sh: --max takes whole seconds, at most 3600"; exit 2; fi
           MAX="$2"; shift ;;
    *) cm_warn "pr-watch.sh: unknown arg: $1"; exit 2 ;;
  esac
  shift
done
[ "$INTERVAL" -ge "${CM_PR_WATCH_MIN_INTERVAL:-60}" ] || { cm_warn "pr-watch.sh: --interval under 60 s spends the shared GitHub budget (hard rule 19)"; exit 2; }
SLUG="$CM_ORG/$CM_REPO"
AUTHORS="$(cm_cfg_json '.merge.in_session_review_authors | arrays' '[]')"
umask 077
DIR="$CM_HOME/watch"; mkdir -p "$DIR" || exit 1
[ -d "$DIR" ] && [ ! -L "$DIR" ] || { cm_warn "pr-watch.sh: $DIR is not a directory (a symlink is refused)"; exit 1; }
# the stamp goes to a new file first (mktemp never follows a link), then is renamed over the name
stamp() { local t; t="$(mktemp "$DIR/.pr-$PR.alive.XXXXXX")" && printf '%s %s %s\n' "$(date +%s)" "$INTERVAL" "$$" > "$t" && mv -f -- "$t" "$DIR/pr-$PR.alive"; }
pending="no read yet"
# a repo with no CI (merge.per_repo.<repo>.wait_for_checks: false) is finished with no check at all
WAIT_CHECKS="$(cm_cfg_json ".merge.per_repo[\"$CM_REPO\"].wait_for_checks | tostring" '"true"')"
finish() { printf '%s\n' "$1" || exit 1; rm -f -- "$DIR/pr-$PR.alive"; exit "${2:-0}"; }   # a terminal state: the stamp goes with the watch, only once the line is out (a failed print keeps it, exit 1)
start="$(date +%s)"; first=1
while :; do
  # the first pass always reads (--max 0 is one pass, however slow the setup); later ones only before the deadline
  [ "$first" = 1 ] || [ $(( $(date +%s) - start )) -le "$MAX" ] || { echo "timeout $pending"; exit 3; }
  first=0
  stamp
  if v="$(cm_timeout "${CM_GH_TIMEOUT:-60}" gh pr view "$PR" -R "$SLUG" --json state,headRefOid,statusCheckRollup,comments 2>/dev/null)" \
     && jq -e '.state | type == "string"' >/dev/null 2>&1 <<<"$v"; then
    state="$(jq -r '.state' <<<"$v")"; cur="$(jq -r '.headRefOid // ""' <<<"$v")"
    case "$state" in MERGED) finish merged ;; CLOSED) finish closed ;; esac
    if ! [[ "$cur" =~ ^[0-9a-f]{40}$ ]]; then pending="the head is unreadable ($cur)"
    elif [ "$cur" != "$HEAD" ]; then finish "head-moved $cur"
    elif ! jq -e '.statusCheckRollup | type == "array"' >/dev/null 2>&1 <<<"$v"; then pending="the check rollup is unreadable"
    else
      # a check run is finished when its status is COMPLETED; a status context when its state is not PENDING or EXPECTED
      read -r total ndone ok queued nq < <(jq -r '[.statusCheckRollup[] | objects
          | if .__typename == "StatusContext" then {fin: ((.state // "") | IN("PENDING", "EXPECTED") | not), ok: (.state == "SUCCESS"), q: false}
            else {fin: ((.status // "") == "COMPLETED"), ok: ((.conclusion // "") | IN("SUCCESS", "SKIPPED", "NEUTRAL")), q: ((.status // "") == "QUEUED")} end]
        | "\(length) \(map(select(.fin)) | length) \(map(select(.ok)) | length) \(map(select(.fin | not) | select(.q | not)) | length) \(map(select(.q)) | length)"' <<<"$v" 2>/dev/null)
      fin=0; waived=0
      # an element that is not an object, a status context with no state, or a failed read: never a finished rollup
      if ! [[ "${total:-}" =~ ^[0-9]+$ && "${ndone:-}" =~ ^[0-9]+$ && "${ok:-}" =~ ^[0-9]+$ && "${queued:-}" =~ ^[0-9]+$ && "${nq:-}" =~ ^[0-9]+$ ]] \
         || [ "$total" != "$(jq '.statusCheckRollup | length' <<<"$v" 2>/dev/null)" ] \
         || jq -e '[.statusCheckRollup[] | select(.__typename == "StatusContext" and ((.state // "") == ""))] | length > 0' >/dev/null 2>&1 <<<"$v"; then
        pending="the check rollup is unreadable"
      elif [ "$total" = 0 ]; then [ "$WAIT_CHECKS" = '"false"' ] && fin=1 || pending="no check has started at $HEAD yet"
      elif [ "$ndone" = "$total" ]; then fin=1
      elif [ "$queued" = 0 ]; then
        # only QUEUED runs left: waived only on a positive signal from the evidence command (billing mode at this head, every
        # queued run's id among its never-start runs, and no check, API or evaluation failure among its reasons)
        ev="$(cm_timeout "${CM_GH_TIMEOUT:-60}" "$HERE/pr-evidence.sh" "$PR" "$HEAD" --json 2>/dev/null </dev/null)" || true
        # the queued runs by their check-run id, picked by the same rule that counted nq (the details url is this repo's
        # https://github.com/<org>/<repo>/actions/runs/<run>/job/<id>, as pr-evidence.sh reads it); a queued run with no
        # such url cannot be waived (one id, or "none", per queued run: the same select as nq, so none is skipped)
        qids="$(jq -c --arg slug "$(tr '[:upper:]' '[:lower:]' <<<"$SLUG")" '[.statusCheckRollup[] | objects | select(.__typename != "StatusContext" and (.status // "") == "QUEUED")
                 | ((.detailsUrl // "") | strings | capture("\\Ahttps://github\\.com/(?<r>[^/]+/[^/]+)/actions/runs/[0-9]+/job/(?<id>[0-9]+)(\\?.*)?\\z")?
                    | select((.r | ascii_downcase) == $slug) | .id | tonumber) // "none"]' <<<"$v" 2>/dev/null)" || qids='["none"]'
        if jq -e --arg h "$HEAD" --argjson q "$qids" '.mode == "billing" and .head == $h
             and ($q | length > 0) and ($q | all(type == "number")) and ((.neverstart | arrays) as $n | $q | all(. as $i | $n | index($i)))
             and (.reasons | type == "array") and ([.reasons[] | select((type != "string") or startswith("checks-") or startswith("api-error") or . == "evaluation-failed")] | length == 0)' \
             >/dev/null 2>&1 <<<"$ev"; then fin=1; waived=1
        else pending="checks $ndone/$total finished (the rest queued)"; fi
      else pending="checks $ndone/$total finished"
      fi
      if [ "$fin" = 1 ]; then
        rvrc=0; rvout="$(cm_timeout "${CM_GH_TIMEOUT:-60}" "$HERE/review-verdict.sh" "$PR" "$HEAD" 2>/dev/null </dev/null)" || rvrc=$?
        rv="${rvout%%$'\n'*}"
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
          case "$rv" in
            # a reading for another head (a push between the reads) or no reading at all: not a terminal state
            *" head=$HEAD") ;;
            *) rv="" ;;
          esac
          if [ -z "$rv" ]; then pending="the gate's reading at $HEAD (it read nothing usable)"
          # "ready" only when the gate passes (exit 0, a passing pair) AND every check passed or was waived
          elif [ "$rvrc" = 0 ] && case "$rv" in "CLEAN codex=APPROVED "*|"MINOR codex=APPROVED "*|"CLEAN codex=DEGRADED "*|"MINOR codex=DEGRADED "*) true ;; *) false ;; esac; then
            # every check passed, or every one that is not a waived never-start run passed
            if [ "$ok" = "$total" ] || { [ "$waived" = 1 ] && [ $((ok + nq)) = "$total" ]; }; then finish "ready checks=$ok/$total review=$rv"
            else finish "checks-red checks=$ok/$total review=$rv"; fi
          else finish "review-posted checks=$ok/$total review=$rv"; fi
        else pending="review of record at $HEAD"; fi
      fi
    fi
  else
    pending="gh pr view failed (retried next pass)"
  fi
  [ $(( $(date +%s) - start + INTERVAL )) -le "$MAX" ] || { echo "timeout $pending"; exit 3; }
  sleep "$INTERVAL"
done
