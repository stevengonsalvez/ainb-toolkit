#!/usr/bin/env bash
# lane-wake-check.sh: a standing lane that has work queued for it and has gone quiet past its loop is stalled, whatever its
# comment says (#247 P-T2). A runner step. A lane whose loop stopped (empty prompt, no wake armed) keeps an "idle, waiting"
# comment and a live process, so lane-health.sh calls it "idle: fine" and runtime-check.sh, which reads only local Claude
# transcripts, never sees a lane on another host or another agent vendor. This check reads the fleet CLI only (no ssh), on
# every host, for every agent vendor.
#
#   scripts/lane-wake-check.sh [--ledger <file>]
#
# Per standing lane in the ledger (workers.<id>.standing exactly true; never asleep, gone, repurposed, parked or
# blocked-on-owner), and on a host marked hosts.per_host.<h>.cli_only every live worker (presence only):
#   its agent terminals  `plugly terminal list --json` on the lane's host (only an answer with ok true and not truncated),
#                        matched by worktree path (path, worktree or worktreePath; trailing slashes ignored), any agentIdentity;
#                        when the ledger row has a terminal handle (workers.<id>.terminal), only that terminal
#   quiet                now minus the newest lastOutputAt of those terminals
#   limit                2 x the lane's loop: workers.<id>.loopIntervalMin, else lanes[<lane>].loop_minutes, else
#                        schedule.lane_loop_minutes (30)
#   queued               ledger queue.items with state queued or granted for the lane, plus lanes.<lane>.queue entries
#                        (the same definition scripts/stall.sh uses)
# Output, one line each, nothing for a healthy fleet:
#   IDLE-WITH-WORK <id> <host> agent=<agent> quiet=<m>m limit=<m>m queued=<n>   no output past its loop and work waiting:
#                                                                               its wake is gone; nudge or resume it
#   NO-AGENT <id> <host> queued=<n>                                             work waiting and no agent terminal at all
#   QUIET-UNKNOWN <id> <host> queued=<n>                                        work waiting, no lastOutputAt to judge by
#                                                                               (or one more than a minute in the future)
#   UNREAD <host>: <why>                                                        that host's terminals were not read: its
#                                                                               lanes are not judged (never "fine")
#   UNREAD <id>: <why>                                                          a ledger row this check cannot judge: no path,
#                                                                               standing not boolean, a host, lane or terminal
#                                                                               that is not a string or is blank, a host that
#                                                                               is not a plain name ([A-Za-z0-9._-]), a terminal
#                                                                               two live rows on one host claim
# Known limit: the ledger terminal is trusted as the lane agent. If it names a busy sibling in the same worktree (a dead lead
# whose handle was rewritten to a live child), the lane reads as fine; scripts/test/lane-wake-check.sh pins that fixture.
# A standing lane with nothing queued is never flagged for quiet (idle is its normal state); on a cli_only host it is
# still NO-AGENT when no agent terminal is there. A lane held on the owner (cm:waiting-owner in its comment) is held by
# scripts/stall.sh: read that hold before nudging a flagged lane.
# Exit: 0 nothing flagged; 1 a lane flagged; 3 nothing flagged but a host was not read; 2 usage or an unreadable ledger.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PLUGLY="$(cm_cli)" || exit 2
LEDGER="${CM_LEDGER:-$CM_HOME/ledger.json}"
while [ $# -gt 0 ]; do
  case "$1" in
    --ledger) LEDGER="${2:-}"; shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) cm_warn "lane-wake-check.sh: unknown arg: $1"; exit 2 ;;
  esac
  shift
done
jq -e 'type == "object"' "$LEDGER" >/dev/null 2>&1 || { cm_warn "lane-wake-check.sh: cannot read the ledger $LEDGER"; exit 2; }
NOWMS="${CM_NOW_MS:-$(( $(date +%s) * 1000 ))}"
DEF_LOOP="$(cm_cfg .schedule.lane_loop_minutes 30)"; [[ "$DEF_LOOP" =~ ^[0-9]+$ ]] || DEF_LOOP=30
LANES_CFG="$(cm_cfg_json '.lanes | arrays' '[]')"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-wake.XXXXXX")" || { cm_warn "lane-wake-check.sh: cannot create a temp dir"; exit 1; }
trap 'rm -rf -- "${TMP:?}"' EXIT

CO="$(cm_cli_only_hosts | jq -R . | jq -sc .)" || CO='[]'
# the rows to judge, one JSON object per line: {id, host, path, lane, loop, queued, std (standing), co} or {id, host, bad}
# shellcheck disable=SC2016  # jq program
jq -c --argjson cfg "$LANES_CFG" --argjson def "$DEF_LOOP" --argjson co "$CO" "$CM_JQ_STATE_DEFS"'
  def lc: tostring | ascii_downcase;
  def live: (.state | cm_state_asleep | not) and (.state | cm_state_dead | not)
            and ((.state | cm_state_norm) | IN("parked", "blocked-on-owner") | not);
  def blank: type == "string" and (test("\\S") | not);
  . as $L
  # a terminal handle two live rows both claim names no one lane: both rows are UNREAD
  | ([ ($L.workers // {})[]? | objects | select(live) | select(.terminal | strings | blank | not)
       | "\(if .host == null then "local" else .host end)\u0001\(.terminal)" ]
     | group_by(.) | map(select(length > 1) | .[0])) as $dup
  | ([ ($L.queue.items // [])[]? | select(type == "object" and ((.state // "") | IN("queued", "granted"))) | (.lane // "") | lc ]) as $qi
  | (($L.lanes | objects) // {}) as $ll
  | ($L.workers // {}) | to_entries[]
  | .key as $id | .value as $w
  | select(($w | type) == "object")
  | select($w | live)
  # a garbled host, lane or terminal is UNREAD, never skipped and never widened (null or absent keeps its default)
  | (if $w.host == null then "local" else $w.host end) as $host
  | ($co | index($host) != null) as $onco
  | if ($w | has("standing")) and ($w.standing | type) != "boolean" then {id: $id, bad: "standing not boolean"}
    elif ($w.standing == true | not) and ($onco | not) then empty
    elif ($host | type) != "string" then {id: $id, bad: "host not a string"}
    elif ($host | blank) then {id: $id, bad: "empty host"}
    elif ($host | test("\\A[A-Za-z0-9._-]+\\z") | not) then {id: $id, bad: "host not a plain name"}
    elif $w.lane != null and ($w.lane | type) != "string" then {id: $id, bad: "lane not a string"}
    elif ($w.lane | blank) then {id: $id, bad: "empty lane"}
    elif $w.terminal != null and ($w.terminal | type) != "string" then {id: $id, bad: "terminal not a string"}
    elif ($w.terminal | blank) then {id: $id, bad: "empty terminal"}
    elif ($w.terminal != null) and ($dup | index("\($host)\u0001\($w.terminal)")) != null then {id: $id, bad: "terminal \($w.terminal) claimed by two rows"}
    else
      (($w.lane // $id) | tostring) as $lane
      | (($w.path // $w.worktree // $w.worktreePath // "") | tostring | sub("/+$"; "")) as $path
      | if $path == "" then {id: $id, host: $host, bad: "no path"}
        else
          ([ $cfg[]? | select(type == "object" and ((.name // "") | tostring) == $lane) | .loop_minutes ] | first) as $cl
          | (if ($w.loopIntervalMin | type) == "number" and $w.loopIntervalMin > 0 then $w.loopIntervalMin
             elif ($cl | type) == "number" and $cl > 0 then $cl else $def end) as $loop
          | ([ $qi[] | select(. == ($lane | lc)) ] | length) as $nq
          | ($ll[$lane].queue // [] | if type == "array" then length else 0 end) as $nl
          | {id: $id, host: $host, path: $path, lane: $lane, loop: $loop, queued: ($nq + $nl), std: ($w.standing == true), co: $onco,
             term: $w.terminal}
        end
    end' "$LEDGER" > "$TMP/lanes.ndjson" 2>/dev/null \
  || { cm_warn "lane-wake-check.sh: cannot read the ledger workers"; exit 2; }

flagged=0; unread=0; sel=()
bad="$(jq -r 'select(.bad) | "UNREAD \(.id): \(.bad)"' "$TMP/lanes.ndjson")"
[ -z "$bad" ] || { printf '%s\n' "$bad"; unread=1; }
while IFS= read -r host; do
  [ -n "$host" ] || continue
  cm_cli_host_into sel "$host"
  # a listing counts only when the CLI says ok and did not cut it short: a partial list read as complete hides a dead lane
  if ! cm_timeout "${CM_HOST_TIMEOUT:-30}" "$PLUGLY" terminal list ${sel[@]+"${sel[@]}"} --json </dev/null >"$TMP/t.json" 2>"$TMP/t.err" \
     || ! jq -e -s 'length == 1 and (.[0] | .ok == true and (.result.truncated == null or .result.truncated == false) and (.result.terminals | type == "array"))' "$TMP/t.json" >/dev/null 2>&1; then
    echo "UNREAD $host: $( { head -c 120 "$TMP/t.err"; jq -r -s 'if length != 1 then " \(length) JSON documents, not one" elif .[0].ok != true then " ok is not true" elif (.[0].result.truncated == null or .[0].result.truncated == false) | not then " list truncated" else empty end' "$TMP/t.json" 2>/dev/null; } | tr '\n' ' ')"
    unread=1; continue
  fi
  # judged: a standing lane with work queued (quiet test), and on a cli_only host every live worker (presence test only:
  # lane-health.sh cannot probe that host, so a worker with no agent terminal there is reported here or by nobody)
  # shellcheck disable=SC2016  # jq program
  out="$(jq -r --slurpfile t "$TMP/t.json" --arg host "$host" --argjson now "$NOWMS" '
    select(.bad == null and .host == $host and ((.std and .queued > 0) or .co))
    | . as $l
    | [ $t[0].result.terminals[] | select(((.worktreePath // "") | tostring | sub("/+$"; "")) == $l.path
                                           and ((.agentIdentity // "") | tostring) != "") ] as $all
    # the ledger terminal handle, when present, names the lane agent: a busy sibling in the worktree never stands in for it
    | (if $l.term == null then $all else [ $all[] | select(.handle == $l.term) ] end) as $ts
    | if ($ts | length) == 0 and $l.term != null and ([ $t[0].result.terminals[] | select(.handle == $l.term) ] | length) == 0
      then "NO-AGENT \($l.id) \($host) queued=\($l.queued) ledger-terminal-\($l.term)-not-found"
      elif ($ts | length) == 0 then "NO-AGENT \($l.id) \($host) queued=\($l.queued)"
      elif ($l.std and $l.queued > 0 | not) then empty
      else ([ $ts[] | .lastOutputAt | select(type == "number") ] | max) as $last
        | if $last == null then "QUIET-UNKNOWN \($l.id) \($host) queued=\($l.queued)"
          elif $last > $now + 60000 then "QUIET-UNKNOWN \($l.id) \($host) queued=\($l.queued) lastOutputAt-in-the-future"
          elif ($now - $last) > (2 * $l.loop * 60000) then
            "IDLE-WITH-WORK \($l.id) \($host) agent=\([ $ts[] | .agentIdentity ] | unique | join(",")) quiet=\((($now - $last) / 60000) | floor)m limit=\(2 * $l.loop)m queued=\($l.queued)"
          else empty end end' "$TMP/lanes.ndjson")" || { echo "UNREAD $host: terminal list not judged"; unread=1; continue; }
  [ -z "$out" ] || { printf '%s\n' "$out"; flagged=1; }
done < <(jq -r 'select(.bad == null) | .host' "$TMP/lanes.ndjson" | sort -u)
[ "$flagged" = 0 ] || exit 1
[ "$unread" = 0 ] || exit 3
exit 0
