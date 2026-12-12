#!/usr/bin/env bash
# pr-evidence.sh <pr> <head sha> [--json]: merge-gate evidence for one PR, pinned to <head sha>.
# Read the head once; pass the same 40-hex sha here, to review-verdict.sh and to
# --match-head-commit. A PR whose head is not <head sha> (read before and after the other calls)
# is NOT_READY. Missing or malformed arguments: exit 2.
#
# The repo is $CM_REPO (default github.main_repo); its policy is cfg.merge.per_repo.<repo>:
#   base             the base branch the PR must target (default main)
#   guard_check      a check that must finish green (null: none). In billing mode a guard run that
#                    GitHub never started is waived; a guard that really ran must be green.
#   local_gates      true: a "Local gates @<sha12>: PASS" comment from a login in
#                    cfg.merge.in_session_review_authors is required at head
#   wait_for_checks  false: a run that has not finished (queued, in progress, cancelled) is not
#                    waited for (a repo whose hosted CI is dormant)
#   billing_fallback {never_start_labels, never_start_workflows}: billing mode turns on by itself
#                    while at least one run on the head has the billing shape, off once none has
#   required_checks  [{name, workflow, app (default github-actions), when (always|tests|relay)}]:
#                    each must exist as a run on the head of that app whose Actions run has that
#                    caller workflow file, with the caller and every referenced (reusable) workflow
#                    file railed. `when` follows test_paths (a mirror of pr.yml's path filter).
#                    Only a pull_request run of exactly this PR counts (Actions run event
#                    pull_request, pull_requests == [this PR]): a push, workflow_dispatch or schedule
#                    run on the head sha is NOT_READY missing-check=<name>(not-pr-run), and an event
#                    that cannot be told is NOT_READY api-error=required-event-<check run id>. A run
#                    that finished skipped or neutral (path filter, `if:`) checked nothing: if no
#                    other run of the check counts, NOT_READY required-skipped=<name>, with or
#                    without required_checks_must_pass. wait_for_checks, ignored_checks and the
#                    billing waiver keep their meaning for every other state of the run.
#   required_checks_must_pass  true: a required check must also have finished success, and never
#                    through a billing or never-start waiver
#   billing_fallback.expires_at  YYYY-MM-DD (UTC): after it, billing mode is off
# Billing mode waives ONLY, by check-run id: (1) runs with the strict billing shape, ALL of: app
# github-actions; head_sha the head; conclusion failure; its Actions job has an empty steps list,
# runner_id 0 or null and the same head_sha; an annotation with level failure, path ".github" and a
# message starting with GitHub's "The job was not started because recent account payments have
# failed"; (2) with billing_fallback, queued runs that can never start: app github-actions, head_sha
# the head, job queued with an empty steps list and no runner, every job label in
# never_start_labels, caller workflow file in never_start_workflows (config-check: each one a rail
# path), and the caller plus every referenced workflow file railed.
# Before any of that, github-actions check runs that share a name are deduped per (check run name,
# caller workflow file): runs older than the newest VERDICT run are dropped. Newest means the
# Actions run's created_at, then the run id (the tie-break of two runs created in the same second),
# then the job's run_attempt (orders the attempts of one run); never started_at. A verdict run is
# completed, really executed (job has steps and a runner) and not skipped, cancelled or stale.
# A run is NEVER dropped when it
#   - is not completed (a re-run of an older run still in progress keeps the check waiting);
#   - finished red at or after the newest verdict run finished (a completed_at that is not a
#     whole-second ISO 8601 UTC timestamp, or is missing, counts as after): a re-run that fails
#     after the newer run's green is the newest real execution. A completed run with an empty
#     conclusion is red, as everywhere else in this script;
#   - is not a pull_request event run, or its pull_requests is not exactly this PR (GitHub lists
#     the currently open PRs with the same head and branch, and pull_request_target, push and
#     workflow_dispatch runs too, so [A,B], [] or another event is shared or unknown ownership);
#   - does not prove it ran for THIS PR: pull_requests == [this PR] is not proof (a closed sibling
#     PR's run reports the one open PR), so the run needs at least one referenced_workflows entry
#     and every entry's ref must be the run-time merge ref refs/pull/<this PR>/merge (compared
#     exactly: no prefix, no case folding). So only runs of workflows that call local reusable
#     workflows (pr.yml, release-javascript-benchmark.yml) can ever be deduped. Runs of plain
#     workflows (mobile.yml, wsl-pluglyd-e2e.yml, node-server-tests.yml, pr-test-loc.yml, cloud-*,
#     dependency-security) have no referenced_workflows and are NEVER deduped: a stale red there
#     stays red (fail closed); their jobs list is not even fetched;
#   - was created less than 120 seconds after the PR's last base change on its timeline
#     (base_ref_changed, automatic_base_change_succeeded, automatic_base_change_failed or
#     base_ref_deleted; the latest created_at counts). A retargeted PR keeps runs that validated
#     its old base; they neither supersede nor are superseded. The run's own pull_requests
#     base.ref cannot tell, GitHub fills it from the PR's current state. No such event: every
#     run may dedupe. Timeline unreadable (API error, empty, null or non-JSON page, a non-object
#     element, a base change event without a valid created_at): nothing is deduped;
#   - shares its key with an ambiguous job: the Actions API gives no stable job key, so when a run
#     holds two jobs of the same name and attempt (or a job without a name) the whole key is not
#     deduped.
# Known limitation: the key is the check run
# display name inside a workflow file, because the Actions API has no stable job key. A job
# renamed between runs of the same PR can therefore hide an older red. Assumption: your
# workflows keep job names stable across runs and do not name jobs per event or matrix value in a
# way that collides or changes between runs.
# A newer run that is skipped, unfinished, cancelled or billing-shaped never hides an older red
# either: it stays and is judged by the normal rules below. Apps other than github-actions and
# names that appear once are untouched; a duplicate whose run, job or workflow cannot be resolved
# is NOT_READY (fail closed).
# Every other run keeps the normal rules (unfinished, cancelled or red blocks), whatever its name.
# Any API error is NOT_READY (fail closed).
# The review gate is part of this result (issue #130): the script runs review-verdict.sh (its sibling,
# same CM_REPO) for the pinned head itself, one command for both verdicts. NOT_READY with
# review=<reason> unless that script exits 0 AND its first line is exactly
# "CLEAN|MINOR codex=APPROVED|DEGRADED head=<this head>". Fail closed on a missing or non-executable
# script, no output, any other exit code (usage, API error, head-moved, config, scope, timeout after
# $CM_REVIEW_VERDICT_TIMEOUT seconds, default 60), a different head or any other first line. --json
# adds the first line as the "review" field. The grammar lives in review-verdict.sh.
# MERGE_READY needs all of: open, non-draft, mergeable, base as above, the repo in
# github.only_repos, the config readable, a policy for the repo, the guard as above, every required
# check present, no red run, no unfinished run outside cfg.merge.gates.ignored_checks (unless
# wait_for_checks is false), no changed file under a cfg.deploy.rails path, the local gates comment
# when the policy asks for it, the review gate above.
# Exit 0 only for MERGE_READY.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:-}"; HEAD="${2:-}"; JSON=0; [ "${3:-}" = "--json" ] && JSON=1
[[ "$PR" =~ ^[0-9]+$ && "$HEAD" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: pr-evidence.sh <pr> <40-hex head sha> [--json]" >&2; exit 2; }
not_ready() { # <reason>: early exit, same output shape as the full result
  if [ "$JSON" -eq 1 ]; then jq -cn --arg pr "$PR" --arg h "$HEAD" --arg r "$1" '{pr: ($pr | tonumber), head: $h, result: "NOT_READY", reasons: [$r]}'
  else echo "NOT_READY: $1"; fi
  exit 1
}
if [ "$CM_CFG_BROKEN" -ne 0 ] || cm_repo_excluded "$CM_REPO"; then not_ready "repo-out-of-scope-or-config-unreadable=$CM_REPO"; fi
SLUG="$CM_ORG/$CM_REPO"
IGNORED="$(cm_cfg_json '.merge.gates.ignored_checks | arrays' '[]')"
POLICY="$(printf '%s' "$CM_CFG_JSON" | jq -c --arg r "$CM_REPO" '.merge.per_repo[$r] // null | objects // null' 2>/dev/null || echo null)"
AUTHORS="$(cm_cfg_json '.merge.in_session_review_authors | arrays' '[]')"

VIEW="$(gh pr view "$PR" -R "$SLUG" --json number,isDraft,mergeable,headRefOid,baseRefName,state,statusCheckRollup,comments,changedFiles)" || not_ready "api-error=pr-view"
[ "$(jq -r '.headRefOid // ""' <<<"$VIEW")" = "$HEAD" ] || not_ready "head-moved: expected $HEAD"
# Paginated: `pr view --json files` stops at 100. Renames list both paths.
PAGES="$(gh api --paginate "repos/$SLUG/pulls/$PR/files" --jq '.[] | {filename, previous_filename}')" || not_ready "api-error=files"
FILES="$(jq -r '.filename, (.previous_filename // empty)' <<<"$PAGES")"
NFILES="$(jq -s 'length' <<<"$PAGES")"
# Check runs of the head commit, by id. Across check suites GitHub returns superseded runs next to
# fresh ones (a draft toggle on the same head adds a suite); github-actions duplicates are reduced
# below to the newest per (name, caller workflow file).
RUNS="$(gh api --paginate "repos/$SLUG/commits/$HEAD/check-runs?per_page=100" 2>/dev/null \
  | jq -c -s '[.[].check_runs[]
    | {id, name, status, conclusion, head_sha, app: (.app.slug // ""),
       url: (.details_url // ""), done: .completed_at}]' 2>/dev/null)" \
  || not_ready "api-error=check-runs"
jq -e 'type == "array"' <<<"$RUNS" >/dev/null 2>&1 || not_ready "api-error=check-runs"

BILLING_MSG="The job was not started because recent account payments have failed"
CACHE="$(mktemp -d "${TMPDIR:-/tmp}/cm-evidence.XXXXXX")" || not_ready "no-temp-dir"
# shellcheck disable=SC2064  # the path is fixed now on purpose
trap "rm -rf -- '${CACHE:?}'" EXIT
# job_json <check-run id>: the Actions job of a check run (cached), 3 on an API error.
# For Actions the job id IS the check-run id (verified live on plugly 868b85ff3); the job's
# check_run_url must point back at that id, else 3, so a divergence fails closed.
job_json() {
  local f="$CACHE/job-$1.json"
  if [ ! -s "$f" ]; then
    gh api "repos/$SLUG/actions/jobs/$1" > "$f" 2>/dev/null || return 3
    # -s: exactly one document (jq -e judges only the last of several)
    jq -e -s --arg id "$1" 'length == 1 and (.[0] | type) == "object"
      and ((.[0].check_run_url // "") | endswith("/check-runs/" + $id))' \
      "$f" >/dev/null 2>&1 || { : > "$f"; return 3; }
  fi
  cat "$f"
}
# railed <path>: true when a cfg.deploy.rails glob covers the repo path (`**` matches like `*`).
railed() {
  local g
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    # shellcheck disable=SC2254
    case "$1" in $g) return 0 ;; esac
  done < <(jq -r '.deploy.rails[]?.paths[]?' <<<"$CM_CFG_JSON")
  return 1
}
# run_workflow <check-run id>: prints the caller workflow file of the check run's Actions run
# (".github/workflows/x.yml"). Returns 1 when that file or any reusable workflow the run references
# (`referenced_workflows`, which is where a called job is really defined) is not a rail path, or is a
# workflow of another repository. 3 on an API error or a run without `referenced_workflows`.
run_workflow() {
  local job rid f ref own
  job="$(job_json "$1")" || return 3
  rid="$(jq -r '.run_id // empty' <<<"$job")"; [[ "$rid" =~ ^[0-9]+$ ]] || return 3
  f="$CACHE/run-$rid.json"
  if [ ! -s "$f" ]; then
    gh api "repos/$SLUG/actions/runs/$rid" > "$f" 2>/dev/null || return 3
  fi
  jq -e -s 'length == 1 and (.[0] | type) == "object"' "$f" >/dev/null 2>&1 || return 3
  jq -e '(.path | type) == "string" and (.path | length) > 0 and (.referenced_workflows | type) == "array"' "$f" >/dev/null 2>&1 || return 3
  railed "$(jq -r '.path' "$f")" || return 1
  own="$(cm_lower "$SLUG")/"
  # A referenced workflow counts only when pinned to the commit the caller itself ran at: the part
  # after @ is a 40-hex sha (equal to the `sha` field when GitHub gives one), and it is the PR head,
  # or the reference was resolved at this PR's merge ref (a local `uses: ./...` on a pull_request
  # run is pinned to the merge commit). A branch, tag or other commit (`@refs/heads/evil`) never counts.
  local at sha rref
  while IFS=$'\t' read -r ref sha rref; do
    case "$(cm_lower "$ref")" in "$own"*) ;; *) return 1 ;; esac
    at="${ref##*@}"; [ "$at" != "$ref" ] || return 1
    [[ "$at" =~ ^[0-9a-f]{40}$ ]] || return 1
    [ -z "$sha" ] || [ "$sha" = "$at" ] || return 1
    [ "$at" = "$HEAD" ] || [ "$rref" = "refs/pull/$PR/merge" ] || return 1
    ref="${ref:${#own}}"; ref="${ref%%@*}"
    railed "$ref" || return 1
  done < <(jq -r '.referenced_workflows[] | [(.path // ""), (.sha // ""), (.ref // "")] | @tsv' "$f")
  jq -r '.path' "$f"
}
# run_is_pr_run <check-run id>: 0 when the Actions run behind the check run is a pull_request run of
# exactly this PR (event pull_request, pull_requests == [this PR]: [], [A,B] or another event is no
# proof it validated this PR), 1 when the event is not pull_request, 2 when it is a pull_request run
# of another, no or several PRs, 3 when the event cannot be told (job or run
# unreadable, event missing, null or empty, pull_requests missing or not a list of objects with a
# number). Reads the run object run_workflow cached, so call it after run_workflow succeeded.
run_is_pr_run() {
  local job rid f
  job="$(job_json "$1")" || return 3
  rid="$(jq -r '.run_id // empty' <<<"$job")"; [[ "$rid" =~ ^[0-9]+$ ]] || return 3
  f="$CACHE/run-$rid.json"; [ -s "$f" ] || return 3
  jq -e -s 'length == 1 and (.[0] | type) == "object"
    and ((.[0].event | type) == "string") and (.[0].event | length) > 0
    and ((.[0].pull_requests | type) == "array")
    and all(.[0].pull_requests[]; type == "object" and (.number | type) == "number")' "$f" >/dev/null 2>&1 || return 3
  jq -e '.event == "pull_request"' "$f" >/dev/null 2>&1 || return 1
  jq -e --argjson pr "$PR" '(.pull_requests | map(.number)) == [$pr]' "$f" >/dev/null 2>&1 || return 2
}
# billing_shaped <check-run id>: 0 when the run has the strict billing shape, 1 when not, 3 on an API error.
billing_shaped() {
  local job ann
  job="$(job_json "$1")" || return 3
  jq -e --arg h "$HEAD" '(.steps | type) == "array" and (.steps | length) == 0 and ((.runner_id // 0) == 0) and .head_sha == $h' <<<"$job" >/dev/null 2>&1 || return 1
  ann="$(gh api --paginate "repos/$SLUG/check-runs/$1/annotations" 2>/dev/null | jq -c -s 'add // []' 2>/dev/null)" || return 3
  jq -e 'type == "array"' <<<"$ann" >/dev/null 2>&1 || return 3
  jq -e --arg m "$BILLING_MSG" 'any(.[]; .annotation_level == "failure" and .path == ".github" and ((.message // "") | startswith($m)))' <<<"$ann" >/dev/null 2>&1
}
# never_start <check-run id>: 0 when a queued run can never start (billing mode only): its job is
# queued with no steps and no runner on this head, every label is in billing_fallback.never_start_labels
# and its workflow file is in billing_fallback.never_start_workflows (each of them railed). 1 when
# not, 3 on an API error.
never_start() {
  local job wf rc
  job="$(job_json "$1")" || return 3
  jq -e --arg h "$HEAD" --argjson pol "$POLICY" '(.status == "queued") and (.steps | type) == "array" and (.steps | length) == 0
      and ((.runner_id // 0) == 0) and .head_sha == $h and ((.labels // []) | length) > 0
      and all(.labels[]; . as $l | ($pol.billing_fallback.never_start_labels // []) | index($l))' <<<"$job" >/dev/null 2>&1 || return 1
  rc=0; wf="$(run_workflow "$1")" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  jq -e --arg w "$wf" --argjson pol "$POLICY" '($pol.billing_fallback.never_start_workflows // []) | index($w)' <<<'null' >/dev/null 2>&1
}
# run_jobs <run id>: the jobs of an Actions run, every attempt, as one JSON array. One API call per
# run (cached). 3 on an API error.
run_jobs() {
  local f="$CACHE/jobs-$1.json"
  if [ ! -s "$f" ]; then
    gh api --paginate "repos/$SLUG/actions/runs/$1/jobs?filter=all&per_page=100" 2>/dev/null \
      | jq -c -s '[.[].jobs[]]' > "$f" 2>/dev/null || { : > "$f"; return 3; }
  fi
  cat "$f"
}
# run_meta <check-run id> <details url>: prints "<caller workflow file> TAB <run created_at> TAB
# <attempt> TAB <run id> TAB <pull request numbers as JSON> TAB <run event> TAB <ran> TAB
# <ambiguous> TAB <owned>" for the Actions run behind a check run. The run id comes from the
# details url (/actions/runs/<run>/job/<check-run id>) and is only believed when that run's job
# list holds the check run id with a check_run_url pointing back. A run that is not owned (below)
# can never be deduped, so its job list is not fetched: attempt 0, ran and ambiguous false. The
# attempt is the job's (the run object knows only its latest); ran is true when the job has
# steps and a runner; ambiguous is true when the job has no name or another job of that run
# attempt has the same name; owned is true when every referenced_workflows entry (and there is at
# least one) has ref refs/pull/<this PR>/merge. 3 on an API error or a field that is missing or
# malformed.
run_meta() {
  local rid jobs job att f out ran amb own re='/actions/runs/([0-9]+)/job/([0-9]+)(\?.*)?$'
  [[ "$2" =~ $re ]] && [ "${BASH_REMATCH[2]}" = "$1" ] || return 3
  rid="${BASH_REMATCH[1]}"
  f="$CACHE/run-$rid.json"
  if [ ! -s "$f" ]; then
    gh api "repos/$SLUG/actions/runs/$rid" > "$f" 2>/dev/null || return 3
  fi
  jq -e -s 'length == 1 and (.[0] | type) == "object"' "$f" >/dev/null 2>&1 || return 3
  own="$(jq -r --arg ref "refs/pull/$PR/merge" '
    (.referenced_workflows | type) == "array" and (.referenced_workflows | length) > 0
    and all(.referenced_workflows[]; .ref == $ref)' "$f" 2>/dev/null)" || return 3
  case "$own" in true|false) ;; *) return 3 ;; esac
  att=0; ran=false; amb=false
  if [ "$own" = true ]; then
    # Only a run that can be owned needs its job: the rest is never deduped (a plain workflow has
    # no referenced_workflows), so the jobs list is not fetched for it.
    jobs="$(run_jobs "$rid")" || return 3
    job="$(jq -c --argjson id "$1" --argjson rid "$rid" '
      [.[] | select(.id == $id and .run_id == $rid
                    and ((.check_run_url // "") | endswith("/check-runs/" + ($id | tostring))))]
      | if length == 1 then .[0] else empty end' <<<"$jobs" 2>/dev/null)" || return 3
    [ -n "$job" ] || return 3
    att="$(jq -r '.run_attempt // empty' <<<"$job")"; [[ "$att" =~ ^[0-9]+$ ]] || return 3
    ran="$(jq -r '(.steps | type) == "array" and (.steps | length) > 0
                  and ((.runner_id // 0) > 0)' <<<"$job")" || return 3
    amb="$(jq -r --argjson j "$job" '
      (($j.name | type) != "string")
      or ([.[] | select(.name == $j.name and .run_attempt == $j.run_attempt)] | length) > 1' \
      <<<"$jobs")" || return 3
  fi
  out="$(jq -r --arg a "$att" --arg r "$rid" '
    select((.path | type) == "string" and (.path | length) > 0
           and ((.event | type) == "string") and (.event | length) > 0
           and ((.pull_requests | type) == "array")
           and ((.created_at // "") | test("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z$")))
    | [.path, .created_at, $a, $r, (.pull_requests | map(.number) | sort | tojson), .event]
    | @tsv' \
    "$f" 2>/dev/null)" || return 3
  [ -n "$out" ] || return 3
  printf '%s\t%s\t%s\t%s\n' "$out" "$ran" "$amb" "$own"
}
# Dedupe (see the header): only github-actions names that occur more than once need a lookup.
META='[]'
DUPS="$(jq -r '[.[] | select(.app == "github-actions")] | group_by(.name)[] | select(length > 1)
  | .[] | "\(.id)\t\(.url)"' <<<"$RUNS")" || not_ready "evaluation-failed=run-dups"
while IFS=$'\t' read -r id url; do
  [ -n "$id" ] || continue
  rc=0; m="$(run_meta "$id" "$url")" || rc=$?
  [ "$rc" = 0 ] || not_ready "api-error=run-lookup-$id"
  IFS=$'\t' read -r mwf mcr matt mrid mprs mev mran mamb mown <<<"$m"
  META="$(jq -c --argjson i "$id" --arg w "$mwf" --arg c "$mcr" --argjson a "$matt" \
    --argjson r "$mrid" --arg p "$mprs" --arg e "$mev" --argjson n "$mran" --argjson b "$mamb" \
    --argjson o "$mown" \
    '. + [{id: $i, wf: $w, created: $c, attempt: $a, rid: $r, prs: $p, event: $e, ran: $n,
           amb: $b, own: $o}]' \
    <<<"$META")" || not_ready "evaluation-failed=run-meta"
done <<<"$DUPS"
# GitHub fills a run's pull_requests from the PR's CURRENT state, so a retarget is read from the PR
# timeline: the last base_ref_changed event. Only fetched when there are duplicates; unreadable
# means no dedupe at all (TLOK=0).
TLOK=0; LASTBASE=""
if [ "$META" != '[]' ]; then
  if TL="$(gh api --paginate "repos/$SLUG/issues/$PR/timeline?per_page=100" 2>/dev/null \
        | jq -c -s 'if length > 0 and all(.[]; type == "array") then add
                    else error("timeline") end' 2>/dev/null)" \
     && LASTBASE="$(jq -r '
          if (type == "array" and all(.[]; type == "object")) | not then error("timeline")
          else [.[] | select(.event | IN("base_ref_changed", "automatic_base_change_succeeded",
                                    "automatic_base_change_failed", "base_ref_deleted"))
            | .created_at] as $t
            | if any($t[]; (type != "string")
                           or (test("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z$") | not))
              then error("created_at") else (($t | max) // "") end end' <<<"$TL" 2>/dev/null)"; then
    TLOK=1
  fi
fi
[ "$TLOK" = 1 ] || META='[]'
# Per (name, workflow), among the pull_request runs that are owned by this PR (header) and were
# created more than 120 seconds after the last base change, drop the completed runs older than the
# newest verdict run by [created_at, run id, attempt], except a red that finished at or after it
# did.
# A key with an ambiguous job, or with no verdict run, drops nothing. Every run outside the
# candidate list is never dropped (see the header).
RUNS="$(jq -c --argjson m "$META" --arg mine "[$PR]" --arg lb "$LASTBASE" '
  ($m | INDEX(.id)) as $mi
  | ($lb | if . == "" then null else fromdateiso8601 end) as $lbs
  | def iso: if type == "string"
               and test("^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z$") then . else null end;
  [.[] | select($mi[.id | tostring] != null) | $mi[.id | tostring] as $x
     | select($x.prs == $mine and $x.event == "pull_request" and $x.own
              and ($lbs == null or ($x.created | fromdateiso8601) > $lbs + 120))
     | (.status == "completed") as $comp
     | {id, k: [.name, $x.wf], t: [$x.created, $x.rid, $x.attempt], amb: $x.amb, comp: $comp,
        done: (.done | iso),
        v: ($comp and $x.ran
            and ((.conclusion // "") | IN("", "skipped", "cancelled", "stale") | not)),
        red: ($comp and ((.conclusion // "")
                         | IN("success", "neutral", "skipped", "cancelled", "stale") | not))}] as $c
  | ($c | group_by(.k)
     | map(. as $g
           | if any($g[]; .amb) then []
             else ([$g[] | select(.v) | .t] | max) as $b
               | if $b == null then []
                 else ([$g[] | select(.v and .t == $b) | .done]) as $bd
                   | (if any($bd[]; . == null) then null else ($bd | min) end) as $bdone
                   | [$g[] | select(.comp and .t < $b
                                    and ((.red and (.done == null or $bdone == null
                                                    or .done >= $bdone)) | not)) | .id]
                 end
             end)
     | add // []) as $drop
  | [.[] | select(.id as $i | ($drop | index($i)) == null)]' <<<"$RUNS")" \
  || not_ready "evaluation-failed=run-dedupe"
SKIPWAIT="$(jq -r 'if .wait_for_checks == false then 1 else 0 end' <<<"$POLICY")"
FALLBACK="$(jq -r 'if (.billing_fallback // false) == false then 0 else 1 end' <<<"$POLICY")"
# The fallback expires: past billing_fallback.expires_at (YYYY-MM-DD, UTC) billing mode is off.
if [ "$FALLBACK" = 1 ]; then
  EXP="$(jq -r '.billing_fallback.expires_at? // empty' <<<"$POLICY" 2>/dev/null || true)"
  # a real calendar date only: `date` must print the same string back (2026-99-99 is refused)
  if ! [[ "$EXP" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || [ "$(cm_date_roundtrip "$EXP")" != "$EXP" ] \
     || [[ "$(date -u +%F)" > "$EXP" ]]; then FALLBACK=0; fi
fi
WAIVED='[]'; NEVERSTART='[]'
if [ "$SKIPWAIT" = 1 ] || [ "$FALLBACK" = 1 ]; then
  for id in $(jq -r --arg h "$HEAD" '.[] | select(.app == "github-actions" and .head_sha == $h and .status == "completed" and .conclusion == "failure") | .id' <<<"$RUNS"); do
    rc=0; billing_shaped "$id" || rc=$?
    case "$rc" in
      0) WAIVED="$(jq -c --argjson i "$id" '. + [$i]' <<<"$WAIVED")" ;;
      1) ;;
      *) not_ready "api-error=billing-check-$id" ;;
    esac
  done
fi
# Billing mode: the repo never waits for hosted checks, or its fallback sees GitHub's billing shape.
BILLING_MODE=0
if [ "$SKIPWAIT" = 1 ] || { [ "$FALLBACK" = 1 ] && [ "$(jq 'length' <<<"$WAIVED")" -gt 0 ]; }; then BILLING_MODE=1; fi
if [ "$BILLING_MODE" = 1 ] && [ "$FALLBACK" = 1 ]; then
  for id in $(jq -r --arg h "$HEAD" '.[] | select(.app == "github-actions" and .head_sha == $h and .status == "queued") | .id' <<<"$RUNS"); do
    rc=0; never_start "$id" || rc=$?
    case "$rc" in
      0) NEVERSTART="$(jq -c --argjson i "$id" '. + [$i]' <<<"$NEVERSTART")" ;;
      1) ;;
      *) not_ready "api-error=never-start-check-$id" ;;
    esac
  done
fi
# Which tests pr.yml runs for this diff: mirrors pr-code-change-scope.mjs on origin/main through
# cfg.merge.per_repo.<repo>.test_paths (an empty diff counts as code, as there).
TP="$(jq -c '.test_paths // null' <<<"$POLICY")"
case "$TP" in null|"{"*) ;; *) not_ready "test-paths-eval: test_paths is not a map" ;; esac
NEEDS_TESTS=1; NEEDS_RELAY=1
if [ "$TP" != null ]; then
  TPOUT="$(jq -r -s --argjson tp "$TP" '
    def docs: . as $f | (($tp.docs_only_files // []) | index($f)) or any(($tp.docs_only_prefixes // [])[]; . as $p | $f | startswith($p))
                        or (($tp.docs_only_regex // "") as $r | $r != "" and ($f | test($r)));
    def irrelevant: . as $f | any(($tp.desktop_irrelevant_prefixes // [])[]; . as $p | $f | startswith($p));
    [.[] | .filename, (.previous_filename // empty)] as $files
    | (($files | length) == 0 or any($files[]; (docs | not) and (irrelevant | not))) as $t
    | ($t and (($files | length) == 0 or any($files[]; (startswith("src/renderer/") | not) and (docs | not)))) as $r
    | "\(if $t then 1 else 0 end) \(if $r then 1 else 0 end)"' <<<"$PAGES" 2>"$CACHE/tp.err")" \
    || not_ready "test-paths-eval: $(head -c 160 "$CACHE/tp.err" | tr '\n\t' '  ')"
  case "$TPOUT" in
    "0 0") NEEDS_TESTS=0; NEEDS_RELAY=0 ;;
    "1 0") NEEDS_TESTS=1; NEEDS_RELAY=0 ;;
    "1 1") NEEDS_TESTS=1; NEEDS_RELAY=1 ;;
    *) not_ready "test-paths-eval: unexpected result '$TPOUT'" ;;
  esac
fi
MUST_PASS="$(jq -r 'if .required_checks_must_pass == true then 1 else 0 end' <<<"$POLICY")"
# Required checks: each (when its `when` applies: always, tests, relay) must exist as a run on the
# head, of its app, from its workflow file, with every workflow file of that run railed. With
# required_checks_must_pass it must also have finished success, and never through a waiver.
MISSING=""; NOTGREEN=""; SKIPPED=""
while IFS=$'\t' read -r rname rapp rwf rwhen; do
  [ -n "$rname" ] || continue
  case "$rwhen" in tests) [ "$NEEDS_TESTS" = 1 ] || continue ;; relay) [ "$NEEDS_RELAY" = 1 ] || continue ;; esac
  found=""; skipped=0; foreign=0; otherpr=0
  for id in $(jq -r --arg n "$rname" --arg a "$rapp" --arg h "$HEAD" '.[] | select(.name == $n and .app == $a and .head_sha == $h) | .id' <<<"$RUNS"); do
    rc=0; wf="$(run_workflow "$id")" || rc=$?
    case "$rc" in 0) ;; 1) continue ;; *) not_ready "api-error=required-check-$id" ;; esac
    [ "$wf" = "$rwf" ] || continue
    # Only a pull_request run of this PR counts; a push, workflow_dispatch or schedule run on the head sha does not.
    rc=0; run_is_pr_run "$id" || rc=$?
    case "$rc" in 0) ;; 1) foreign=1; continue ;; 2) otherpr=1; continue ;; *) not_ready "api-error=required-event-$id" ;; esac
    # A skipped or neutral run (path filter, `if:`) did not check anything: it never satisfies the check.
    if jq -e --argjson i "$id" '.[] | select(.id == $i) | (.conclusion | IN("skipped", "neutral"))' <<<"$RUNS" >/dev/null 2>&1; then skipped=1; continue; fi
    found="$id"; break
  done
  if [ -z "$found" ]; then
    if [ "$skipped" = 1 ]; then
      SKIPPED="${SKIPPED:+$SKIPPED|}$rname"
      [ "$MUST_PASS" != 1 ] || NOTGREEN="${NOTGREEN:+$NOTGREEN|}$rname"
    elif [ "$foreign" = 1 ]; then MISSING="${MISSING:+$MISSING|}$rname(not-pr-run)"
    elif [ "$otherpr" = 1 ]; then MISSING="${MISSING:+$MISSING|}$rname(not-this-pr)"
    else MISSING="${MISSING:+$MISSING|}$rname"; fi
    continue
  fi
  if [ "$MUST_PASS" = 1 ] && ! jq -e --argjson i "$found" --argjson w "$WAIVED" --argjson ns "$NEVERSTART" \
      '.[] | select(.id == $i) | .status == "completed" and .conclusion == "success" and (($w + $ns) | index($i) | not)' <<<"$RUNS" >/dev/null 2>&1; then
    NOTGREEN="${NOTGREEN:+$NOTGREEN|}$rname"
  fi
done < <(jq -r '(.required_checks // [])[] | [.name, (.app // "github-actions"), (.workflow // ""), (.when // "always")] | @tsv' <<<"$POLICY")

# The review gate (#130): review-verdict.sh for this same head, in the same call, so one command carries
# both verdicts. Default deny: RVWHY is cleared only by a script that exists, is executable, exits 0 and
# prints exactly a passing pair for THIS head as its first line. The exit code is read right here
# (never through a pipe) and every other outcome is a reason. It runs before the head is read again
# below, so a push while it ran is head-moved-during-check.
RVS="$HERE/review-verdict.sh"
RVWHY="not-run"; RVLINE=""; RVHINT=""
if [ ! -f "$RVS" ] || [ ! -x "$RVS" ]; then
  RVWHY="script-missing"
else
  RVT="${CM_REVIEW_VERDICT_TIMEOUT:-60}"; [[ "$RVT" =~ ^[1-9][0-9]*$ ]] || RVT=60
  rc=0; RVOUT="$(cm_timeout "$RVT" env CM_REPO="$CM_REPO" CM_ORG="$CM_ORG" "$RVS" "$PR" "$HEAD" 2>"$CACHE/rv.err" </dev/null)" || rc=$?
  # its one "hint: " line (why nothing counted: no exact journal entry, an unreadable journal) joins the reason
  RVHINT="$(grep -m1 '^hint: ' "$CACHE/rv.err" 2>/dev/null | cut -c7-126 | LC_ALL=C tr -c '[:print:]\n' '?')" || RVHINT=""
  # First line only, printable characters only, at most 200 bytes: it goes into a reason. Linear in the
  # output size (${RVOUT%%$'\n'*} is quadratic on a multi-MB line), and head -c reads from a here-string,
  # not a pipe, so a huge output cannot SIGPIPE a writer into a pipefail abort. rc was read above.
  RVLINE="$(head -c 200 <<<"$RVOUT" | LC_ALL=C tr -c '[:print:]\n' '?')"; RVLINE="${RVLINE%%$'\n'*}"
  RVRE='^(CLEAN|MINOR) codex=(APPROVED|DEGRADED) head=([0-9a-f]{40})$'
  if [ "$rc" -ne 0 ]; then RVWHY="${RVLINE:-no-output} (rc=$rc)${RVHINT:+ [$RVHINT]}"
  elif [ -z "$RVLINE" ]; then RVWHY="no-output (rc=0)"
  elif ! [[ "$RVLINE" =~ $RVRE ]]; then RVWHY="bad-line: $RVLINE"
  elif [ "${BASH_REMATCH[3]}" != "$HEAD" ]; then RVWHY="wrong-head: $RVLINE"
  else RVWHY=""
  fi
  # its WARNING line (journal rows about this PR and head that are not an exact entry) joins a reason that already
  # fails, so the lane sees why its entry did not count; a passing verdict is never turned into a failing one by it
  RVWARN="$(grep -m1 '^WARNING: ' <<<"$RVOUT" | cut -c1-200 | LC_ALL=C tr -c '[:print:]\n' '?')" || RVWARN=""
  [ -z "$RVWHY" ] || [ -z "$RVWARN" ] || RVWHY="$RVWHY [$RVWARN]"
fi

# The head must not have moved while the files and runs were read.
H2="$(gh pr view "$PR" -R "$SLUG" --json headRefOid 2>/dev/null | jq -r '.headRefOid // ""' 2>/dev/null)" || H2=""
[ "$H2" = "$HEAD" ] || not_ready "head-moved-during-check: expected $HEAD"

# Rails: a changed file matching any rail glob needs the owner (`**` matches like `*`).
RAILS=""
while IFS=$'\t' read -r rname rglob; do
  [ -n "$rglob" ] || continue
  while IFS= read -r f; do
    # shellcheck disable=SC2254
    case "$f" in $rglob) RAILS="${RAILS:+$RAILS,}$rname"; break ;; esac
  done <<<"$FILES"
done < <(jq -r '.deploy.rails[]? | .name as $n | .paths[]? | [$n, .] | @tsv' <<<"$CM_CFG_JSON")

RESULT="$(jq -c --argjson ignored "$IGNORED" --arg rails "$RAILS" --argjson nfiles "$NFILES" --argjson broken "$CM_CFG_BROKEN" \
  --argjson policy "$POLICY" --argjson authors "$AUTHORS" --arg repo "$CM_REPO" --argjson runs "$RUNS" --argjson waived "$WAIVED" \
  --argjson neverstart "$NEVERSTART" --argjson billing "$BILLING_MODE" --argjson skipwait "$SKIPWAIT" --arg missing "$MISSING" --arg notgreen "$NOTGREEN" --arg skipped "$SKIPPED" \
  --arg rvwhy "$RVWHY" --arg rvline "$RVLINE" '
  . as $p
  | ($p.headRefOid[0:12]) as $h
  | ($authors | map(ascii_downcase)) as $who
  | ($billing == 1) as $billing
  | def rstate: if (.id as $i | ($waived + $neverstart) | index($i)) then "billing"
        elif .status != "completed" then "notrun"
        elif ((.conclusion // "") | IN("success", "neutral", "skipped")) then "green"
        elif ((.conclusion // "") | IN("cancelled", "stale")) then "notrun"
        else "red" end;
    def sstate: if .state == "SUCCESS" then "green" elif (.state | IN("PENDING", "EXPECTED")) then "notrun" else "red" end;
    ([$runs[] | {n: .name, s: rstate}] + [$p.statusCheckRollup[]? | select(.__typename == "StatusContext") | {n: .context, s: sstate}]) as $all
  | ($policy.guard_check // null) as $gname
  | [$all[] | select(.n == $gname)] as $guards
  | ([$all[] | select(.s == "red") | .n]) as $red
  | ([$all[] | select(.s == "notrun" and (.n as $n | ($ignored | index($n)) == null) and ($skipwait != 1)) | .n]) as $waiting
  | ($policy.base // "main") as $base
  | [ (if $policy == null then "no-merge-policy=\($repo)" else empty end),
      (if $p.state != "OPEN" then "state=\($p.state)" else empty end),
      (if $p.isDraft then "draft" else empty end),
      (if $p.mergeable != "MERGEABLE" then "mergeable=\($p.mergeable)" else empty end),
      (if ($p.baseRefName // "") != $base then "base=\($p.baseRefName // "none")" else empty end),
      (if $gname == null then empty
       elif ($guards | length) == 0 then "guards=missing"
       elif all($guards[]; .s == "green") then empty
       elif $billing and all($guards[]; .s == "green" or .s == "billing") then empty
       else "guards=" + ([$guards[] | .s] | join("|")) end),
      (if $missing != "" then "missing-check=" + $missing else empty end),
      (if $notgreen != "" then "required-not-green=" + $notgreen else empty end),
      (if $skipped != "" then "required-skipped=" + $skipped else empty end),
      (if ($red | length) > 0 then "checks-red=" + ($red | join("|")) else empty end),
      (if ($waiting | length) > 0 then "checks-not-finished=" + ($waiting | join("|")) else empty end),
      (if $broken == 1 then "config-unreadable" else empty end),
      (if $nfiles != $p.changedFiles then "files-unverified=\($nfiles)/\($p.changedFiles)" else empty end),
      (if $rails != "" then "rail=" + $rails else empty end),
      (if ($policy.local_gates != false) and ([$p.comments[] | select(((.author.login // "") | ascii_downcase) as $l | $who | index($l))
            | .body | select(test("^Local gates @" + $h + ": PASS[ \t]*(\r?\n|$)"))] | length) == 0
         then "no-local-gates@\($h)" else empty end),
      (if $rvwhy != "" then "review=" + $rvwhy else empty end) ] as $why
  | {pr: $p.number, head: $p.headRefOid, mode: (if $billing then "billing" else "normal" end), waived: $waived, neverstart: $neverstart, review: $rvline,
     result: (if ($why | length) == 0 then "MERGE_READY" else "NOT_READY" end), reasons: $why}' <<<"$VIEW")" || not_ready "evaluation-failed"

if [ "$JSON" -eq 1 ]; then printf '%s\n' "$RESULT"
else jq -r 'if .result == "MERGE_READY" then "MERGE_READY" + (if .mode == "billing" then " (billing mode, waived \(.waived | length), never-start \(.neverstart | length))" else "" end) else "NOT_READY: " + (.reasons | join(", ")) end' <<<"$RESULT"; fi
jq -e '.result == "MERGE_READY"' <<<"$RESULT" >/dev/null
