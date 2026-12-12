#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# merge-gate.sh: tests for pr-evidence.sh, review-verdict.sh and the only_repos
# allowlist. A stub `gh` prints a saved `pr view` JSON, so nothing leaves the box.
#
#   scripts/test/merge-gate.sh            # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
export CM_CONFIG="$HERE/fixtures/config.allowlist.yaml"
unset CM_ORG CM_REPO CM_EXCLUDE_REPOS CM_ONLY_REPOS CM_HOME CM_PATH_MATCH
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-merge.XXXXXX")"
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
export HOME="$ROOT"
mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/gh" <<'S'
#!/usr/bin/env bash
# Stub gh: pr view prints $GH_FIXTURE (a second, headRefOid-only view prints $GH_HEAD2 when set);
# check runs, Actions jobs and annotations come from $GH_DIR/{runs,job-<id>,ann-<id>}.json.
a="$*"
printf '%s\n' "$a" >> "${GH_DIR:-/dev/null}/calls.log"
case "$a" in
  *"/issues/"*"/timeline"*) [ "${GH_API_FAIL:-}" = timeline ] && exit 1
                    # --paginate prints one JSON array per page, in order; no page file: an empty timeline.
                    if ls "$GH_DIR"/timeline-*.json >/dev/null 2>&1; then cat "$GH_DIR"/timeline-*.json; else echo '[]'; fi ;;
  *"/annotations"*) [ "${GH_API_FAIL:-}" = ann ] && exit 1; id="${a#*check-runs/}"; id="${id%%/*}"
                    if [ -f "$GH_DIR/ann-$id.json" ]; then cat "$GH_DIR/ann-$id.json"; else echo '[]'; fi ;;
  *"/actions/jobs/"*) [ "${GH_API_FAIL:-}" = jobs ] && exit 1; id="${a##*actions/jobs/}"; id="${id%% *}"
                    # Like GitHub: an Actions job id is its check-run id, and check_run_url points back.
                    { if [ -f "$GH_DIR/job-$id.json" ]; then cat "$GH_DIR/job-$id.json"
                      else printf '{"status":"completed","steps":[{"name":"run"}],"runner_id":7,"run_id":77,"labels":["acme-self-hosted"],"head_sha":"%s"}' "$GH_HEAD"; fi; } \
                      | jq -c --arg id "$id" '.check_run_url //= ("https://api.github.com/repos/o/r/check-runs/" + $id) | (if has("run_attempt") then . else .run_attempt = 1 end)' ;;
  *"/commits/"*"/check-runs"*) [ "${GH_API_FAIL:-}" = runs ] && exit 1
                    # Like GitHub: an Actions check run's details_url names its run and job (default run 77).
                    m="$(for f in "$GH_DIR"/job-*.json; do [ -f "$f" ] || continue; i="${f##*/job-}"; i="${i%.json}"
                         jq -c --arg i "$i" '{($i): .run_id}' "$f"; done | jq -s 'add // {}')"
                    jq -c --argjson m "$m" '.check_runs |= map(.details_url = "https://github.com/o/r/actions/runs/\($m[.id | tostring] // 77)/job/\(.id)")' "$GH_DIR/runs.json" ;;
  *"/actions/runs/"*"/jobs"*) [ "${GH_API_FAIL:-}" = jobs ] && exit 1; rid="${a#*actions/runs/}"; rid="${rid%%/*}"
                    # The jobs of one run: the job files of that run, plus the default job of every check run
                    # without a job file when the run is 77.
                    { for f in "$GH_DIR"/job-*.json; do [ -f "$f" ] || continue; i="${f##*/job-}"; i="${i%.json}"
                        jq -c --arg i "$i" '. + {id: ($i | tonumber)}' "$f"; done
                      if [ "$rid" = 77 ]; then jq -c '.check_runs[].id' "$GH_DIR/runs.json" | while read -r i; do
                        [ -f "$GH_DIR/job-$i.json" ] || printf '{"id":%s,"status":"completed","steps":[{"name":"run"}],"runner_id":7,"run_id":77,"labels":["acme-self-hosted"],"head_sha":"%s"}\n' "$i" "$GH_HEAD"; done; fi; } \
                      | jq -c -s --argjson rid "$rid" --argjson names "$(jq -c '[.check_runs[] | {(.id | tostring): .name}] | add // {}' "$GH_DIR/runs.json")" '{jobs: [.[] | select(.run_id == $rid) | (.name //= $names[.id | tostring]) | (.check_run_url //= ("https://api.github.com/repos/o/r/check-runs/" + (.id | tostring))) | (if has("run_attempt") then . else .run_attempt = 1 end)]}' ;;
  *"/actions/runs/"*) [ "${GH_API_FAIL:-}" = wfrun ] && exit 1; id="${a##*actions/runs/}"; id="${id%% *}"
                    { if [ -f "$GH_DIR/run-$id.json" ]; then cat "$GH_DIR/run-$id.json"; else echo '{"path":".github/workflows/pr.yml","referenced_workflows":[]}'; fi; } \
                      | jq -c 'if type != "object" then . else (if has("created_at") then . else .created_at = "2026-01-01T00:00:00Z" end) | (if has("pull_requests") or ((._nodefault // []) | index("pull_requests")) then . else .pull_requests = [{"number": 1, "base": {"ref": "main"}}] end) | (if has("event") or ((._nodefault // []) | index("event")) then . else .event = "pull_request" end) | del(._nodefault) end' ;;
  api*) cat "$GH_FILES" ;;
  *"--json headRefOid") if [ -n "${GH_HEAD2:-}" ]; then printf '{"headRefOid":"%s"}' "$GH_HEAD2"; else cat "$GH_FIXTURE"; fi ;;
  *) cat "$GH_FIXTURE" ;;
esac
S
chmod +x "$ROOT/bin/gh"
# Stub date: `date -u +%F` (today, UTC: billing_fallback.expires_at, config-check) prints $CM_TEST_TODAY, so no case
# depends on the day the suite runs on; every other call is the real date.
CM_REAL_DATE="$(command -v date)"; export CM_REAL_DATE
cat > "$ROOT/bin/date" <<'S'
#!/usr/bin/env bash
if [ "$*" = "-u +%F" ] && [ -n "${CM_TEST_TODAY:-}" ]; then printf '%s\n' "$CM_TEST_TODAY"; else exec "$CM_REAL_DATE" "$@"; fi
S
chmod +x "$ROOT/bin/date"
export PATH="$ROOT/bin:$PATH"
export CM_TEST_TODAY=2026-11-14
FAILS=0
ok() { printf 'PASS %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }

H=0123456789abcdef0123456789abcdef01234567
H12=${H:0:12}
GUARD='{"__typename":"CheckRun","name":"detect changes and check repository guards","status":"COMPLETED","conclusion":"SUCCESS"}'
# comment builders: c <association> <login> <body>
c() { jq -cn --arg a "$1" --arg l "$2" --arg b "$3" '{authorAssociation: $a, author: {login: $l}, body: $b, includesCreatedEdit: false}'; }
OPUS_CLEAN="$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN

No findings.")"
CODEX_OK="$(c OWNER acme-fleet-bot "in-session review: /codex:review APPROVED at $H")"
# pr-evidence.sh runs review-verdict.sh itself (#130): a PR is merge-ready only with BOTH the local
# gates comment and a passing review pair, so GATES carries all three comments.
LOCAL_GATES="{\"authorAssociation\":\"OWNER\",\"author\":{\"login\":\"acme-fleet-bot\"},\"body\":\"Local gates @$H12: PASS\"}"
REVIEWS="$OPUS_CLEAN,$CODEX_OK"
GATES="$LOCAL_GATES,$REVIEWS"
export GH_DIR="$ROOT/gh" GH_HEAD="$H"
mkdir -p "$GH_DIR"
# view <checks-json-array-body> <comments-json-array-body> <file-paths-space-separated> [state] [changedFiles] [base]
# CheckRun items become check runs of the head (ids 1000+, app github-actions, unless _id, _app or
# _sha say otherwise); StatusContext items stay in the rollup.
view() {
  local n=0 f
  : > "$ROOT/files.json"
  rm -f -- "$GH_DIR"/job-*.json "$GH_DIR"/ann-*.json "$GH_DIR"/run-*.json "$GH_DIR"/timeline-*.json
  for f in $3; do n=$((n + 1)); printf '{"filename":"%s","previous_filename":null}\n' "$f" >> "$ROOT/files.json"; done
  printf '{"number":1,"state":"%s","isDraft":false,"mergeable":"MERGEABLE","headRefOid":"%s","baseRefName":"%s","statusCheckRollup":[%s],"comments":[%s],"changedFiles":%s}' \
    "${4:-OPEN}" "$H" "${6:-main}" "$1" "$2" "${5:-$n}" > "$ROOT/view.json"
  # every comment gets a url, the k-th (from 0) "#issuecomment-<9000+k>" unless it has one; the merging lane's journal
  # then holds one entry for this head with every id (JIDS unset), the fields JIDS gives, or none (JIDS empty)
  local v; v="$(jq -c '.comments |= (to_entries | map(.value + {url: (.value.url // "https://github.com/AcmeOrg/acme-app/pull/1#issuecomment-\(9000 + .key)")}))' "$ROOT/view.json" 2>/dev/null)" \
    && printf '%s' "$v" > "$ROOT/view.json"
  rm -f -- "$HOME/.concertmaster/lanes/pr-sweeper/journal.md"
  local ids="${JIDS-all}"
  # the default entry is what the merging lane journals: the newest comment of each role
  [ "$ids" != all ] || ids="$(jq -r '[.comments[] | select(.author.login == "acme-fleet-bot") | {u: (.url | capture("issuecomment-(?<n>[0-9]+)$")? | .n), b: .body} | select(.u != null)] as $c
    | [ ([$c[] | select(.b | startswith("Review verdict @"))] | last | if . then "findings=\(.u)" else "findings=1" end),
        ([$c[] | select(.b | startswith("in-session review:"))] | last | if . then "line=\(.u)" else "line=1" end),
        ([$c[] | select(.b | startswith("Codex review unavailable @"))] | last | if . then "unavailable=\(.u)" else empty end) ] | join(" ")' "$ROOT/view.json" 2>/dev/null)"
  [ -z "$ids" ] || CM_HOME="$HOME/.concertmaster" "$HERE/../lane-journal.sh" append pr-sweeper "review #1 $H12 $ids" >/dev/null
  printf '[%s]' "$1" | jq -c --arg h "$H" '{check_runs: ([.[] | select(.__typename == "CheckRun")] | to_entries | map(.value as $c
    | {id: ($c._id // (1000 + .key)), name: $c.name, status: ($c.status | ascii_downcase),
       conclusion: (($c.conclusion // "") | ascii_downcase | if . == "" then null else . end),
       head_sha: ($c._sha // $h), started_at: ($c._started // null),
       completed_at: (if $c._done == "none" then null
                      else ($c._done // (if ($c.status | ascii_downcase) == "completed"
                                         then ((1794000000 + ($c._id // (1000 + .key))) | todate) else null end)) end),
       app: {slug: ($c._app // "github-actions")}}))}' > "$GH_DIR/runs.json"
  export GH_FIXTURE="$ROOT/view.json" GH_FILES="$ROOT/files.json"
}
# billjob <id>: that run has GitHub's billing shape (no steps, no runner, the .github annotation)
billjob() {
  printf '{"status":"completed","steps":[],"runner_id":0,"run_id":66,"labels":["ubuntu-latest"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-$1.json"
  printf '[{"annotation_level":"failure","path":".github","message":"The job was not started because recent account payments have failed or your spending limit needs to be increased."}]' > "$GH_DIR/ann-$1.json"
}
expect() { # name want_rc want_text cmd...
  local name="$1" rc="$2" text="$3" out got; shift 3
  out="$("$@" 2>&1)"; got=$?
  if [ "$got" -eq "$rc" ] && { [ -z "$text" ] || printf '%s' "$out" | grep -qF -- "$text"; }; then ok "$name"; else bad "$name (rc=$got out=$out)"; fi
}
expect_not() { # name want_rc forbidden_text cmd...: rc as given, forbidden_text absent from the output
  local name="$1" rc="$2" text="$3" out got; shift 3
  out="$("$@" 2>&1)"; got=$?
  if [ "$got" -eq "$rc" ] && ! printf '%s' "$out" | grep -qF -- "$text"; then ok "$name"; else bad "$name (rc=$got out=$out)"; fi
}
expect_re() { # name want_rc ERE cmd...: rc as given, output matches the extended regex
  local name="$1" rc="$2" re="$3" out got; shift 3
  out="$("$@" 2>&1)"; got=$?
  if [ "$got" -eq "$rc" ] && printf '%s' "$out" | grep -qE -- "$re"; then ok "$name"; else bad "$name (rc=$got out=$out)"; fi
}
EV="$HERE/../pr-evidence.sh"
RV="$HERE/../review-verdict.sh"

view "$GUARD" "$GATES" ''
expect "evidence: guards + gates comment is ready" 0 "MERGE_READY" "$EV" 1 "$H"
view "$GUARD" "" ''
expect "evidence: no gates comment is not ready" 1 "no-local-gates@$H12" "$EV" 1 "$H"
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"ci-red=MERGE_READY\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}" "" ''
expect "evidence: check name MERGE_READY cannot fake exit 0" 1 "NOT_READY" "$EV" 1 "$H"
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"ci-red=MERGE_READY\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}" "" ''
expect "evidence: --json NOT_READY exits 1" 1 '"result":"NOT_READY"' "$EV" 1 "$H" --json
view "$GUARD,{\"__typename\":\"StatusContext\",\"context\":\"legacy\",\"state\":\"FAILURE\"}" "$GATES" ''
expect "evidence: failing StatusContext blocks" 1 "checks-red=legacy" "$EV" 1 "$H"
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"tests\",\"status\":\"IN_PROGRESS\",\"conclusion\":\"\"}" "$GATES" ''
expect "evidence: running check blocks" 1 "checks-not-finished=tests" "$EV" 1 "$H"
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"tests\",\"status\":\"COMPLETED\",\"conclusion\":\"ACTION_REQUIRED\"}" "$GATES" ''
expect "evidence: ACTION_REQUIRED blocks" 1 "checks-red=tests" "$EV" 1 "$H"
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"slow job\",\"status\":\"QUEUED\",\"conclusion\":\"\"},{\"__typename\":\"CheckRun\",\"name\":\"skipme\",\"status\":\"COMPLETED\",\"conclusion\":\"SKIPPED\"}" "$GATES" ''
expect "evidence: ignored and skipped checks pass" 0 "MERGE_READY" "$EV" 1 "$H"
view "$GUARD" "$GATES" "mobile/modules/x/ios/Podfile src/a.ts"
expect "evidence: rail path forces owner" 1 "rail=signing" "$EV" 1 "$H"
view "$GUARD" "$GATES" "src/main/a.ts"
expect "evidence: non-rail path ok" 0 "MERGE_READY" "$EV" 1 "$H"
view "$GUARD" "$GATES" "src/a.ts" OPEN 126
expect "evidence: truncated file list is not ready" 1 "files-unverified=1/126" "$EV" 1 "$H"
view "$GUARD" "$GATES" "mobile/ios/Podfile"
expect "evidence: top-level mobile/ios is a rail" 1 "rail=native-mobile" "$EV" 1 "$H"
view "$GUARD" "{\"authorAssociation\":\"NONE\",\"author\":{\"login\":\"someone\"},\"body\":\"Local gates @$H12: PASS\"}" ''
expect "evidence: outsider gates comment ignored" 1 "no-local-gates" "$EV" 1 "$H"
view "$GUARD" "{\"authorAssociation\":\"OWNER\",\"author\":{\"login\":\"acme-fleet-bot\"},\"body\":\"Local gates @$H12: PASSING except tc\"}" ''
expect "evidence: PASSING is not PASS" 1 "no-local-gates" "$EV" 1 "$H"
view "$GUARD" "$GATES" '' MERGED
expect "evidence: merged PR is not ready" 1 "state=MERGED" "$EV" 1 "$H"

view "$GUARD" "$OPUS_CLEAN,$CODEX_OK" ''
expect "verdict: multi-line CLEAN plus codex APPROVED passes" 0 "CLEAN codex=APPROVED" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: MINOR
- nit"),$CODEX_OK" ''
expect "verdict: multi-line MINOR plus codex passes" 0 "MINOR codex=APPROVED" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: MAJOR"),$CODEX_OK" ''
expect "verdict: MAJOR blocks even with codex" 1 "MAJOR" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @aaaaaaaaaaaa: CLEAN"),$CODEX_OK" ''
expect "verdict: other head is NONE" 1 "NONE codex=APPROVED" "$RV" 1 "$H"
view "$GUARD" "$(c NONE outsider "Review verdict @$H12: CLEAN"),$CODEX_OK" ''
expect "verdict: outsider Opus verdict ignored" 1 "NONE" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN" ''
expect "codex: Opus alone without codex blocks" 1 "CLEAN codex=NONE" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "in-session review: /codex:review APPROVED at $H12")" ''
expect "codex: APPROVED with a 12-char sha blocks" 1 "codex=NONE" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "quoting the old line:
in-session review: /codex:review APPROVED at $H")" ''
expect "codex: the line inside a longer comment does not count" 1 "codex=NONE" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$(c OWNER someone-else "in-session review: /codex:review APPROVED at $H")" ''
expect "codex: a login outside in_session_review_authors blocks" 1 "codex=NONE" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$CODEX_OK,$(c OWNER acme-fleet-bot "in-session review: /codex:review CHANGES_REQUESTED at $H12")" ''
expect "codex: newest CHANGES_REQUESTED at head blocks" 1 "codex=CHANGES_REQUESTED" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "in-session review: /codex:review APPROVED at 0000000000000000000000000000000000000000")" ''
expect "codex: APPROVED at another head blocks" 1 "codex=NONE" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")" ''
expect "codex: /review without the unavailable note blocks" 1 "codex=UNNOTED" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "Codex review unavailable @$H12: weekly quota out, single Opus review"),$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")" ''
expect "codex: quota out degrades to the single Opus review" 0 "CLEAN codex=DEGRADED" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "Codex review unavailable @aaaaaaaaaaaa: quota"),$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")" ''
expect "codex: an unavailable note for another head does not degrade" 1 "codex=UNNOTED" "$RV" 1 "$H"
NOTE="$(c OWNER acme-fleet-bot "Codex review unavailable @$H12: quota")"
# the merging lane's entry names its codex line: a later degrade line it did not journal never overrides it
JIDS="findings=9000 line=9001 unavailable=9002" view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "in-session review: /codex:review CHANGES_REQUESTED at $H12"),$NOTE,$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")" ''
expect "codex: a codex CHANGES_REQUESTED is never overridden by the quota degrade" 1 "codex=CHANGES_REQUESTED" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$CODEX_OK,$(c OWNER acme-fleet-bot "Review verdict @$H: CRITICAL")" ''
expect "verdict: a newer CRITICAL with the full sha blocks an older CLEAN" 1 "CRITICAL" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$CODEX_OK,$(c OWNER acme-fleet-bot "Review verdict @$H12: Critical")" ''
expect "verdict: a newer lower-case Critical blocks" 1 "CRITICAL" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @${H:0:7}: CLEAN"),$CODEX_OK" ''
expect "verdict: CLEAN with a 7-char sha is not enough" 1 "SHORT-SHA" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$CODEX_OK" ''
expect "head: the expected head passes" 0 "head=$H" "$RV" 1 "$H"
expect "head: a moved head fails" 1 "head-moved" "$RV" 1 0000000000000000000000000000000000000000
expect "scope: a repo outside only_repos is refused (review)" 1 "repo-out-of-scope=other" env CM_REPO=other "$RV" 1 "$H"
expect "scope: a repo outside only_repos is refused (evidence)" 1 "repo-out-of-scope" env CM_REPO=other "$EV" 1 "$H"
expect "head: a missing head argument is a usage error" 2 "usage" "$RV" 1
expect "head: a short head argument is a usage error" 2 "usage" "$RV" 1 "$H12"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: MAJOR"),$CODEX_OK,$(c COLLABORATOR some-collab "Review verdict @$H12: CLEAN")" ''
expect "verdict: a collaborator CLEAN after a fleet MAJOR blocks" 1 "MAJOR" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER some-owner-login "Review verdict @$H12: CLEAN"),$CODEX_OK" ''
expect "verdict: an Opus verdict from a login outside the fleet authors is NONE" 1 "NONE codex=APPROVED" "$RV" 1 "$H"

# near-miss Opus words (#130): stdout stays the one verdict line and the exit code is unchanged; the hint
# goes to stderr. rv_out: stdout only; rv_err: stderr only (no pipes, so the exit code is not hidden)
rv_out() { "$RV" "$@" 2>/dev/null; }
# shellcheck disable=SC2069  # stderr only on purpose
rv_err() { "$RV" "$@" 2>&1 >/dev/null; }
for w in APPROVE Approved LGTM ok PASS passed Good SHIP; do
  W="$(printf '%s' "$w" | tr '[:lower:]' '[:upper:]')"
  view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: $w"),$CODEX_OK" ''
  expect "hint: '$w' still fails with exit 1" 1 "$W codex=APPROVED head=$H" "$RV" 1 "$H"
  expect "hint: '$w' stdout is exactly the one verdict line" 1 "$W codex=APPROVED head=$H" rv_out 1 "$H"
  if [ "$(rv_out 1 "$H")" = "$W codex=APPROVED head=$H" ]; then ok "hint: '$w' keeps stdout to the verdict line"; else bad "hint: '$w' stdout ($(rv_out 1 "$H"))"; fi
  if [ "$(rv_err 1 "$H")" = "hint: the Opus line for this head used a non-canonical word ($W); repost it with the word CLEAN (no findings) or MINOR (nits only)." ]; then ok "hint: '$w' hint is on stderr and nothing else is"; else bad "hint: '$w' stderr ($(rv_err 1 "$H"))"; fi
done
# gh answering with TWO JSON documents: whatever the second one yields is never printed as a hint
twodoc() { # twodoc <first comments> <second comments>: sets GH_FIXTURE to two pr view documents
  view "$GUARD" "$1" ''; cp "$ROOT/view.json" "$ROOT/two-a.json"
  view "$GUARD" "$2" ''; cp "$ROOT/view.json" "$ROOT/two-b.json"
  { cat "$ROOT/two-a.json"; echo; cat "$ROOT/two-b.json"; echo; } > "$ROOT/two.json"
  export GH_FIXTURE="$ROOT/two.json"
}
APPR_C="$(c OWNER acme-fleet-bot "Review verdict @$H12: APPROVE"),$CODEX_OK"
twodoc "$APPR_C" "$OPUS_CLEAN,$CODEX_OK"
if [ "$(rv_out 1 "$H")" = "APPROVE codex=APPROVED head=$H" ]; then ok "hint 2-doc: stdout stays the first document's one verdict line"; else bad "hint 2-doc: stdout ($(rv_out 1 "$H"))"; fi
expect "hint 2-doc: and it still exits 1" 1 "APPROVE codex=APPROVED head=$H" "$RV" 1 "$H"
if [ "$(rv_err 1 "$H")" = "hint: the Opus line for this head used a non-canonical word (APPROVE); repost it with the word CLEAN (no findings) or MINOR (nits only)." ]; then ok "hint 2-doc: stderr is the one hint line"; else bad "hint 2-doc: stderr ($(rv_err 1 "$H"))"; fi
expect_not "hint 2-doc: no pass-shaped text on stderr" 1 "codex=" rv_err 1 "$H"
twodoc "$(c OWNER acme-fleet-bot "Review verdict @$H12: MAJOR"),$CODEX_OK" "$OPUS_CLEAN,$CODEX_OK"
if [ "$(rv_out 1 "$H")" = "MAJOR codex=APPROVED head=$H" ]; then ok "hint 2-doc: no hint case, stdout is the one verdict line"; else bad "hint 2-doc: no hint case stdout ($(rv_out 1 "$H"))"; fi
if [ -z "$(rv_err 1 "$H")" ]; then ok "hint 2-doc: no hint case, a second document's verdict is not printed as a hint"; else bad "hint 2-doc: no hint case stderr ($(rv_err 1 "$H"))"; fi
view "$GUARD" "$GATES" ''
# the hint can not be read as a verdict: no "Review verdict @" line and no passing pair in it
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: APPROVE"),$CODEX_OK" ''
expect_not "hint: the hint holds no Review verdict line" 1 "Review verdict" rv_err 1 "$H"
expect_not "hint: the hint holds no passing-pair wording" 1 "codex=" rv_err 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: Approve with nits
- a"),$CODEX_OK" ''
expect "hint: a near-miss word followed by more text still gets the hint" 1 'non-canonical word (APPROVE)' rv_err 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$CODEX_OK,$(c OWNER acme-fleet-bot "Review verdict @$H12: APPROVE")" ''
expect "hint: the newest Opus line decides (CLEAN then APPROVE: hint)" 1 'non-canonical word (APPROVE)' rv_err 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: APPROVE"),$OPUS_CLEAN,$CODEX_OK" ''
expect_not "hint: APPROVE then a newer CLEAN passes with no hint" 0 "hint:" "$RV" 1 "$H"
view "$GUARD" "$OPUS_CLEAN,$CODEX_OK" ''
expect_not "hint: no hint when the verdict is fine (CLEAN)" 0 "hint:" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: MINOR"),$CODEX_OK" ''
expect_not "hint: no hint when the verdict is fine (MINOR)" 0 "hint:" "$RV" 1 "$H"
for w in MAJOR CRITICAL BLOCKER Banana; do
  view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: $w"),$CODEX_OK" ''
  expect_not "hint: no hint for the non-near-miss word $w" 1 "hint:" "$RV" 1 "$H"
done
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @${H:0:7}: CLEAN"),$CODEX_OK" ''
expect_not "hint: no hint for SHORT-SHA" 1 "hint:" "$RV" 1 "$H"
view "$GUARD" "$CODEX_OK" ''
expect_not "hint: no hint when there is no Opus line" 1 "hint:" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @aaaaaaaaaaaa: APPROVE"),$CODEX_OK" ''
expect_not "hint: no hint for a near-miss on another head" 1 "hint:" "$RV" 1 "$H"
view "$GUARD" "$(c NONE outsider "Review verdict @$H12: APPROVE"),$CODEX_OK" ''
expect_not "hint: no hint for a near-miss from a login outside the fleet authors" 1 "hint:" "$RV" 1 "$H"
view "$GUARD" "$(c OWNER acme-fleet-bot "Review verdict @$H12: APPROVE"),$CODEX_OK" ''
expect_not "hint: no hint when the expected head moved (the verdict is about another head)" 1 "hint:" "$RV" 1 0000000000000000000000000000000000000000
expect "hint: and a moved head still reports head-moved" 1 "head-moved" "$RV" 1 0000000000000000000000000000000000000000
expect "hint: pr-evidence still reports the APPROVE first line" 1 "review=APPROVE codex=APPROVED head=$H (rc=1)" "$EV" 1 "$H"

# ignored checks: skipped only while they have not run; a finished failure blocks
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"verify\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}" "$GATES" ''
expect "evidence: an ignored check that finished FAILURE blocks" 1 "checks-red=verify" "$EV" 1 "$H"
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"verify\",\"status\":\"COMPLETED\",\"conclusion\":\"CANCELLED\"}" "$GATES" ''
expect "evidence: an ignored check cancelled before it ran is skipped" 0 "MERGE_READY" "$EV" 1 "$H"
view "$GUARD,{\"__typename\":\"CheckRun\",\"name\":\"tests\",\"status\":\"COMPLETED\",\"conclusion\":\"CANCELLED\"}" "$GATES" ''
expect "evidence: a required check cancelled is not finished (plugly waits)" 1 "checks-not-finished=tests" "$EV" 1 "$H"
view "$GUARD" "{\"authorAssociation\":\"COLLABORATOR\",\"author\":{\"login\":\"some-collab\"},\"body\":\"Local gates @$H12: PASS\"}" ''
expect "evidence: a collaborator Local gates comment does not count" 1 "no-local-gates" "$EV" 1 "$H"

# per-repo policy
view "" "$GATES" ''
expect "per-repo: acme-tools needs no guard check" 0 "MERGE_READY" env CM_REPO=acme-tools "$EV" 1 "$H"
view "{\"__typename\":\"CheckRun\",\"name\":\"Check\",\"status\":\"QUEUED\",\"conclusion\":\"\"}" "$GATES" ''
expect "per-repo: acme-tools does not wait for a queued hosted check" 0 "MERGE_READY" env CM_REPO=acme-tools "$EV" 1 "$H"
view "{\"__typename\":\"CheckRun\",\"name\":\"Check\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}" "$GATES" ''
expect "per-repo: acme-tools blocks a hosted check that finished red" 1 "checks-red=Check" env CM_REPO=acme-tools "$EV" 1 "$H"
view "" "" ''
expect "per-repo: acme-tools still needs the local gates comment" 1 "no-local-gates" env CM_REPO=acme-tools "$EV" 1 "$H"
view "" "$REVIEWS" '' OPEN 0 develop
expect "per-repo: acme-docs needs no local gates" 0 "MERGE_READY" env CM_REPO=acme-docs "$EV" 1 "$H"
view "{\"__typename\":\"CheckRun\",\"name\":\"gitleaks secret scan\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}" "" '' OPEN 0 develop
expect "per-repo: acme-docs blocks a security check that finished red" 1 "checks-red=gitleaks secret scan" env CM_REPO=acme-docs "$EV" 1 "$H"
view "$GUARD" "$GATES" ''
expect "per-repo: a repo in only_repos with no policy is NOT_READY" 1 "no-merge-policy=acme-nopolicy" env CM_REPO=acme-nopolicy "$EV" 1 "$H"

# billing waiver: strict shape, per check-run id
BILL='{"__typename":"CheckRun","name":"check","status":"COMPLETED","conclusion":"FAILURE","_id":111}'
REAL='{"__typename":"CheckRun","name":"check","status":"COMPLETED","conclusion":"FAILURE","_id":222}'
view "$BILL" "$GATES" ''; billjob 111
expect "billing: a genuine billing-shaped run is waived (acme-tools)" 0 "MERGE_READY (billing mode, waived 1," env CM_REPO=acme-tools "$EV" 1 "$H"
view "$BILL,${REAL/\"check\"/\"check2\"}" "$GATES" ''; billjob 111
expect "billing: another failed run beside it still blocks" 1 "checks-red=check2" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$BILL,$REAL" "$GATES" ''; billjob 111
expect "billing: a same-name real failure beside the billing one blocks (repro A)" 1 "checks-red=check" env CM_REPO=acme-tools "$EV" 1 "$H"
view '{"__typename":"CheckRun","name":"thirdparty-sec","status":"COMPLETED","conclusion":"FAILURE","_id":111,"_app":"evil-app"}' "$GATES" ''; billjob 111
expect "billing: a third-party app failure is never waived (repro B)" 1 "checks-red=thirdparty-sec" env CM_REPO=acme-tools "$EV" 1 "$H"
view '{"__typename":"CheckRun","name":"check","status":"COMPLETED","conclusion":"FAILURE","_id":111,"_sha":"1111111111111111111111111111111111111111"}' "$GATES" ''; billjob 111
expect "billing: a run of another head_sha is never waived" 1 "checks-red=check" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$BILL" "$GATES" ''; billjob 111; printf '{"steps":[{"name":"echo"}],"runner_id":9,"head_sha":"%s"}' "$H" > "$GH_DIR/job-111.json"
expect "billing: a step-emitted billing annotation with steps>0 blocks" 1 "checks-red=check" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$BILL" "$GATES" ''; billjob 111; printf '[{"annotation_level":"failure","path":"src/x.sh","message":"The job was not started because recent account payments have failed"}]' > "$GH_DIR/ann-111.json"
expect "billing: the annotation must sit on .github" 1 "checks-red=check" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$BILL" "$GATES" ''; billjob 111; printf '[{"annotation_level":"warning","path":".github","message":"The job was not started because recent account payments have failed"}]' > "$GH_DIR/ann-111.json"
expect "billing: the annotation must be level failure" 1 "checks-red=check" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$BILL" "$GATES" ''; billjob 111
expect "billing: a jobs API error fails closed" 1 "api-error=billing-check-111" env CM_REPO=acme-tools GH_API_FAIL=jobs "$EV" 1 "$H"
expect "billing: an annotations API error fails closed" 1 "api-error=billing-check-111" env CM_REPO=acme-tools GH_API_FAIL=ann "$EV" 1 "$H"
expect "billing: a check-runs API error fails closed" 1 "api-error=check-runs" env CM_REPO=acme-tools GH_API_FAIL=runs "$EV" 1 "$H"
view "$BILL" "$GATES" ''; billjob 111
expect "billing: never waived for a repo that waits and has no fallback" 1 "checks-red=check" env CM_REPO=acme-strict "$EV" 1 "$H"
# reviewer repro harness shapes: detailsUrl and names carry no weight
view '{"__typename":"CheckRun","name":"thirdparty-sec","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://evil.example/job/111","_app":"evil-app"}' "$GATES" ''; billjob 111
expect "billing: a spoofed detailsUrl pointing at a billing job blocks" 1 "checks-red=thirdparty-sec" env CM_REPO=acme-tools "$EV" 1 "$H"

# plugly-style policy (acme-app: guard, waits, billing_fallback): both modes
GUARD_REAL='{"__typename":"CheckRun","name":"detect changes and check repository guards","status":"COMPLETED","conclusion":"SUCCESS","_id":500}'
GUARD_BILL='{"__typename":"CheckRun","name":"detect changes and check repository guards","status":"COMPLETED","conclusion":"FAILURE","_id":501}'
QUEUED='{"__typename":"CheckRun","name":"tests","status":"QUEUED","conclusion":""}'
view "$GUARD_REAL,$BILL" "$GATES" ''; billjob 111
expect "fallback: a billing run on the head turns billing mode on; real green guard" 0 "MERGE_READY (billing mode, waived 1" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,$QUEUED" "$GATES" ''; billjob 111
expect "fallback: billing mode still waits for an ordinary queued run" 1 "checks-not-finished=tests" "$EV" 1 "$H"
view "${GUARD_REAL/SUCCESS/FAILURE},$BILL" "$GATES" ''; billjob 111
expect "fallback: a guard that really ran and failed blocks" 1 "checks-red=detect changes" "$EV" 1 "$H"
view "$GUARD_BILL,$BILL" "$GATES" ''; billjob 111; billjob 501
expect "fallback: a billing-shaped guard is waived in billing mode" 0 "MERGE_READY (billing mode, waived 2," "$EV" 1 "$H"
view "$GUARD_REAL,$QUEUED" "$GATES" ''
expect "fallback: no billing run on the head is normal mode again: queued check waited for" 1 "checks-not-finished=tests" "$EV" 1 "$H"
view "$QUEUED" "$GATES" ''
expect "fallback: normal mode needs the guard" 1 "guards=missing" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,$REAL" "$GATES" ''; billjob 111
expect "fallback: a real failure blocks in billing mode too" 1 "checks-red=check" "$EV" 1 "$H"

# reviewer round 3: billing mode waives ONLY billing-shaped ids and never-start runs
view "$BILL" "$GATES" ''; billjob 111; printf '{"runner_id":null,"head_sha":"%s"}' "$H" > "$GH_DIR/job-111.json"
expect "billing: a job with no steps list at all is not billing-shaped" 1 "checks-red=check" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,{\"__typename\":\"CheckRun\",\"name\":\"tests (self-hosted)\",\"status\":\"IN_PROGRESS\",\"conclusion\":\"\"}" "$GATES" ''; billjob 111
expect "r3 C: a self-hosted run still in progress blocks in billing mode" 1 "checks-not-finished=tests (self-hosted)" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,{\"__typename\":\"CheckRun\",\"name\":\"tests\",\"status\":\"COMPLETED\",\"conclusion\":\"CANCELLED\"}" "$GATES" ''; billjob 111
expect "r3 D: a cancelled run blocks in billing mode" 1 "checks-not-finished=tests" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,{\"__typename\":\"CheckRun\",\"name\":\"vercel\",\"status\":\"QUEUED\",\"conclusion\":\"\",\"_app\":\"vercel\"}" "$GATES" ''; billjob 111
expect "r3 E: a queued third-party run blocks in billing mode" 1 "checks-not-finished=vercel" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,{\"__typename\":\"StatusContext\",\"context\":\"ci/legacy\",\"state\":\"PENDING\"}" "$GATES" ''; billjob 111
expect "r3 K: a pending commit status blocks in billing mode" 1 "checks-not-finished=ci/legacy" "$EV" 1 "$H"
# never-start: queued, no steps, no runner, every label listed, workflow listed (and railed)
NS='{"__typename":"CheckRun","name":"test / tests node 24 1/12","status":"QUEUED","conclusion":"","_id":700}'
nsjob() { # nsjob <id> <labels-json> <run id>
  printf '{"status":"queued","steps":[],"runner_id":0,"run_id":%s,"labels":%s,"head_sha":"%s"}' "$3" "$2" "$H" > "$GH_DIR/job-$1.json"
}
view "$GUARD_REAL,$BILL,$NS" "$GATES" ''; billjob 111; nsjob 700 '["blacksmith-x"]' 88
expect "never-start: a queued blacksmith run from pr.yml is waived in billing mode" 0 "never-start 1" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,$NS" "$GATES" ''; billjob 111; nsjob 700 '["blacksmith-x"]' 89; echo '{"path":".github/workflows/other.yml","referenced_workflows":[]}' > "$GH_DIR/run-89.json"
expect "never-start: a queued blacksmith run from an unrailed workflow blocks" 1 "checks-not-finished=test / tests node 24 1/12" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,$NS" "$GATES" ''; billjob 111; nsjob 700 '["acme-self-hosted"]' 88
expect "never-start: a queued plugly-linux run (it will start) blocks" 1 "checks-not-finished=test / tests node 24 1/12" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,$NS" "$GATES" ''; billjob 111; nsjob 700 '["blacksmith-x","acme-self-hosted"]' 88
expect "never-start: one listed label among others is not enough" 1 "checks-not-finished=test / tests node 24 1/12" "$EV" 1 "$H"
view "$GUARD_REAL,$NS" "$GATES" ''; nsjob 700 '["blacksmith-x"]' 88
expect "never-start: without billing mode a queued blacksmith run is waited for" 1 "checks-not-finished=test / tests node 24 1/12" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,${NS/\"QUEUED\"/\"IN_PROGRESS\"}" "$GATES" ''; billjob 111; nsjob 700 '["blacksmith-x"]' 88
expect "never-start: an in-progress run is never waived" 1 "checks-not-finished" "$EV" 1 "$H"
view "$GUARD_REAL,$BILL,$NS" "$GATES" ''; billjob 111; nsjob 700 '["blacksmith-x"]' 88
expect "never-start: a workflow-run API error fails closed" 1 "api-error=never-start-check-700" env GH_API_FAIL=wfrun "$EV" 1 "$H"
# required checks: by name, app and workflow file
REQ='{"__typename":"CheckRun","name":"unit","status":"COMPLETED","conclusion":"SUCCESS","_id":800}'
view "" "$GATES" ''
expect "required: a missing required check is NOT_READY" 1 "missing-check=unit" env CM_REPO=acme-req "$EV" 1 "$H"
view "$REQ" "$GATES" ''
expect "required: present from its workflow passes" 0 "MERGE_READY" env CM_REPO=acme-req "$EV" 1 "$H"
view "$REQ" "$GATES" ''; printf '{"status":"completed","steps":[{"name":"x"}],"runner_id":3,"run_id":90,"labels":["acme-self-hosted"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-800.json"; echo '{"path":".github/workflows/fake.yml","referenced_workflows":[]}' > "$GH_DIR/run-90.json"
expect "required: the same name from another workflow does not count" 1 "missing-check=unit" env CM_REPO=acme-req "$EV" 1 "$H"
view "${REQ/\"_id\":800/\"_id\":800,\"_app\":\"evil-app\"}" "$GATES" ''
expect "required: the same name from another app does not count" 1 "missing-check=unit" env CM_REPO=acme-req "$EV" 1 "$H"

MERGE=1111111111111111111111111111111111111111
# round 4: reusable workflows, required checks that must pass, test paths, expiry
G9='{"__typename":"CheckRun","name":"guard","status":"COMPLETED","conclusion":"SUCCESS","_id":900}'
U9='{"__typename":"CheckRun","name":"unit","status":"COMPLETED","conclusion":"SUCCESS","_id":901}'
R9='{"__typename":"CheckRun","name":"relay","status":"COMPLETED","conclusion":"SUCCESS","_id":902}'
# shellcheck disable=SC2329  # called through expect
PL() { env CM_REPO=acme-pl "$EV" 1 "$H"; }
view "$G9,$U9,$R9" "$GATES" 'src/a.ts'
expect "tests: a code PR with guard, unit and relay green passes" 0 "MERGE_READY" PL
view "$G9" "$GATES" 'src/a.ts'
expect "tests: a code PR whose test checks are absent is NOT_READY" 1 "missing-check=unit|relay" PL
view "$G9" "$GATES" 'docs/guide.md README.md'
expect "tests: a docs-only PR passes on the guard alone" 0 "MERGE_READY" PL
view "" "$GATES" 'docs/guide.md'
expect "tests: a docs-only PR still needs the guard" 1 "missing-check=guard" PL
view "$G9,$U9" "$GATES" 'src/renderer/a.tsx'
expect "tests: a renderer-only PR needs unit, not relay" 0 "MERGE_READY" PL
view "$G9" "$GATES" 'mobile/app/x.tsx'
expect "tests: a mobile-only PR needs the guard alone (desktop-irrelevant)" 0 "MERGE_READY" PL
view "$G9" "$GATES" 'mobile/app/x.tsx src/a.ts'
expect "tests: one code file beside docs or mobile needs the tests" 1 "missing-check=unit|relay" PL
view "$G9,$U9,${R9/SUCCESS/SKIPPED}" "$GATES" 'src/a.ts'
expect "must-pass: a skipped required check is not a pass" 1 "required-not-green=relay" PL
# X5: relay moved to a hosted runner fails with the billing shape: waived as a run, still not a pass
view "$G9,$U9,${R9/SUCCESS/FAILURE}" "$GATES" 'src/a.ts'; billjob 902
expect "X5: a billing-shaped required check is never a pass" 1 "required-not-green=relay" PL
# X1: relay moved to a never-start runner inside an unrailed reusable workflow
view "$G9,$U9,$BILL,{\"__typename\":\"CheckRun\",\"name\":\"relay\",\"status\":\"QUEUED\",\"conclusion\":\"\",\"_id\":902}" "$GATES" 'src/a.ts'; billjob 111; nsjob 902 '["blacksmith-x"]' 95
echo '{"path":".github/workflows/pr.yml","head_sha":"'"$H"'","referenced_workflows":[{"path":"AcmeOrg/acme-pl/.github/workflows/unit-tests.yml@'"$MERGE"'","sha":"'"$MERGE"'","ref":"refs/pull/1/merge"}]}' > "$GH_DIR/run-95.json"
expect "X1: a never-start job from an unrailed reusable workflow is not waived" 1 "checks-not-finished=relay" PL
expect "X1: and the required relay is not found through an unrailed reusable workflow" 1 "missing-check=relay" PL
# a railed reusable workflow passes
view "$G9,$U9,$R9,$BILL,{\"__typename\":\"CheckRun\",\"name\":\"shard 1/2\",\"status\":\"QUEUED\",\"conclusion\":\"\",\"_id\":903}" "$GATES" 'src/a.ts'; billjob 111; nsjob 903 '["blacksmith-x"]' 96
reuse() { # reuse <path after the repo> <@part> <sha> <ref>: run 96 references one workflow
  printf '{"path":".github/workflows/pr.yml","head_sha":"%s","referenced_workflows":[{"path":"AcmeOrg/acme-pl/%s@%s","sha":"%s","ref":"%s"}]}' "$H" "$1" "$2" "$3" "$4" > "$GH_DIR/run-96.json"
}
reuse .github/workflows/railed-reuse.yml "$MERGE" "$MERGE" refs/pull/1/merge
expect "reusable: a never-start job from a railed reusable workflow is waived" 0 "never-start 1" PL
reuse .github/workflows/railed-reuse.yml "$H" "$H" refs/heads/feature
expect "reusable: a reference pinned to the run head_sha is waived" 0 "never-start 1" PL
{ echo '"junk"'; cat "$GH_DIR/run-96.json"; echo; } > "$GH_DIR/run-96.json.new"; mv -f "$GH_DIR/run-96.json.new" "$GH_DIR/run-96.json"
expect "reusable: a run body with a leading junk document is NOT_READY" 1 "api-error=never-start-check-903" PL
reuse .github/workflows/railed-reuse.yml "$H" "$H" refs/heads/feature
cp "$GH_DIR/job-903.json" "$GH_DIR/job-903.ok"; { echo '{"check_run_url":1}'; cat "$GH_DIR/job-903.ok"; echo; } > "$GH_DIR/job-903.json"
expect "reusable: a job body with an erroring first document is NOT_READY" 1 "api-error=never-start-check-903" PL
mv -f "$GH_DIR/job-903.ok" "$GH_DIR/job-903.json"
reuse .github/workflows/railed-reuse.yml refs/heads/evil "$MERGE" refs/heads/evil
expect "X1e: a same-repo reusable workflow at a branch ref is never waived" 1 "checks-not-finished=shard 1/2" PL
reuse .github/workflows/railed-reuse.yml 2222222222222222222222222222222222222222 2222222222222222222222222222222222222222 refs/heads/main
expect "X1e: a reference pinned to another commit is never waived" 1 "checks-not-finished=shard 1/2" PL
reuse .github/workflows/railed-reuse.yml "$MERGE" 3333333333333333333333333333333333333333 refs/pull/1/merge
expect "X1e: the @sha and the sha field must agree" 1 "checks-not-finished=shard 1/2" PL
echo '{"path":".github/workflows/pr.yml","referenced_workflows":[{"path":"evilorg/x/.github/workflows/railed-reuse.yml@v1"}]}' > "$GH_DIR/run-96.json"
expect "reusable: a reusable workflow of another repository is never railed" 1 "checks-not-finished=shard 1/2" PL
echo '{"path":".github/workflows/pr.yml"}' > "$GH_DIR/run-96.json"
expect "reusable: a run without referenced_workflows fails closed (never-start)" 1 "api-error=never-start-check-903" PL
view "$G9,$U9,$R9" "$GATES" 'src/a.ts'; printf '{"status":"completed","steps":[{"name":"x"}],"runner_id":3,"run_id":97,"labels":["acme-self-hosted"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-900.json"; echo '{"path":".github/workflows/pr.yml"}' > "$GH_DIR/run-97.json"
expect "reusable: a run without referenced_workflows fails closed (required check)" 1 "api-error=required-check-900" PL
# expiry: past billing_fallback.expires_at billing mode is off
view "$GUARD_REAL,$BILL" "$GATES" ''; billjob 111
expect "expiry: an expired fallback no longer waives a billing run" 1 "checks-red=check" env CM_REPO=acme-exp "$EV" 1 "$H"
expect "expiry: the same run is waived while the fallback is current" 0 "MERGE_READY (billing mode" "$EV" 1 "$H"

# round 5: a test_paths evaluation error is NOT_READY with a reason (W13b, W14); a date that does
# not exist turns the fallback off (E3)
view "$GUARD" "$GATES" 'src/a.ts'
expect "W13b: a docs_only_regex that does not compile is NOT_READY with a reason" 1 "NOT_READY: test-paths-eval" env CM_REPO=acme-badre "$EV" 1 "$H"
expect "W13b: and --json still prints a result" 1 '"reasons":["test-paths-eval' env CM_REPO=acme-badre "$EV" 1 "$H" --json
expect "W14: a test_paths that is not a map is NOT_READY with a reason" 1 "test-paths-eval: test_paths is not a map" env CM_REPO=acme-tpstr "$EV" 1 "$H"
expect "W14: and --json still prints a result" 1 '"result":"NOT_READY"' env CM_REPO=acme-tpstr "$EV" 1 "$H" --json
view "$GUARD_REAL,$BILL" "$GATES" ''; billjob 111
expect "E3: an expires_at that is not a real date turns billing mode off" 1 "checks-red=check" env CM_REPO=acme-e3 "$EV" 1 "$H"

# dedupe: github-actions duplicates by (name, caller workflow file), newest Actions run wins
# drun <check id> <run id> <attempt>: the job of that check run; wfrun <run id> <workflow file> <created_at>
drun() { printf '{"status":"completed","steps":[{"name":"x"}],"runner_id":3,"run_id":%s,"run_attempt":%s,"labels":["acme-self-hosted"],"head_sha":"%s"}' "$2" "$3" "$H" > "$GH_DIR/job-$1.json"; }
wfrun() { local prs='[{"number":1,"base":{"ref":"main"}}]'; printf '{"path":"%s","created_at":"%s","pull_requests":%s,"event":"%s","referenced_workflows":[{"path":"o/r/.github/workflows/x.yml@%s","sha":"%s","ref":"%s"}]}' "$2" "$3" "${4:-$prs}" "${5:-pull_request}" "$H" "$H" "${6:-refs/pull/1/merge}" > "$GH_DIR/run-$1.json"; }
cr() { printf '{"__typename":"CheckRun","name":"unit","status":"COMPLETED","conclusion":"%s","_id":%s%s}' "$1" "$2" "${3:+,$3}"; }
ST="CM_REPO=acme-strict"
view "$(cr FAILURE 11),$(cr SUCCESS 12)" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe 1: a stale red hidden by a newer green of the same workflow is not red" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
view "$(cr SUCCESS 11),$(cr FAILURE 12)" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe 2: a newer red after an older green blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),{\"__typename\":\"CheckRun\",\"name\":\"unit\",\"status\":\"IN_PROGRESS\",\"conclusion\":\"\",\"_id\":12}" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe 3: a newer unfinished run waits, and the older red stays until a verdict run supersedes it" 1 "NOT_READY: checks-red=unit, checks-not-finished=unit" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),$(cr SUCCESS 12)" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/other.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe 4: the same job name in two workflows counts in both (older red still blocks)" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),$(cr SUCCESS 12),$(cr SUCCESS 13)" "$GATES" ''; drun 11 701 1; drun 12 702 1; drun 13 703 1
wfrun 701 .github/workflows/other.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z; wfrun 703 .github/workflows/pr.yml 2026-11-13T16:00:00Z
expect "dedupe 4: a third run only supersedes within its own workflow" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),$(cr SUCCESS 12)" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe 5: a run API error on a duplicate is NOT_READY" 1 "api-error=run-lookup-" env $ST GH_API_FAIL=wfrun "$EV" 1 "$H"
expect "dedupe 5: a job API error on a duplicate is NOT_READY" 1 "api-error=run-lookup-" env $ST GH_API_FAIL=jobs "$EV" 1 "$H"
printf '{"path":".github/workflows/pr.yml","created_at":null,"referenced_workflows":[]}' > "$GH_DIR/run-702.json"
expect "dedupe 5: a run without created_at is NOT_READY" 1 "api-error=run-lookup-12" env $ST "$EV" 1 "$H"
printf '{"created_at":"2026-11-13T16:56:00Z","referenced_workflows":[]}' > "$GH_DIR/run-702.json"
expect "dedupe 5: a run without a workflow path is NOT_READY" 1 "api-error=run-lookup-12" env $ST "$EV" 1 "$H"
rm -f -- "$GH_DIR/job-12.json"; printf '{"status":"completed","steps":[{"name":"x"}],"runner_id":3,"labels":["a"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-12.json"
wfrun 77 .github/workflows/pr.yml 2026-11-13T16:56:00Z   # no run id: the url names run 77, owned
expect "dedupe 5: a job without a run id is NOT_READY" 1 "api-error=run-lookup-12" env $ST "$EV" 1 "$H"
rm -f -- "$GH_DIR/run-77.json"
# 6: order by the Actions run created_at, then run_attempt; started_at (a skip suite starts later) is ignored
view "$(cr FAILURE 11 '"_started":"2026-11-13T17:30:00Z"'),$(cr SUCCESS 12 '"_started":"2026-11-13T16:00:00Z"')" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe 6: a later started_at on the older run does not make it newest" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),$(cr SUCCESS 12)" "$GATES" ''; drun 11 701 1; drun 12 701 2; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z
expect "dedupe 6: same run, attempt 2 green supersedes attempt 1 red" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
view "$(cr SUCCESS 11),$(cr FAILURE 12)" "$GATES" ''; drun 11 701 1; drun 12 701 2; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z
expect "dedupe 6: same run, attempt 2 red supersedes attempt 1 green" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),$(cr SUCCESS 12)" "$GATES" ''; drun 11 701 2; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe 6: a newer run beats an older run with a higher attempt that finished earlier" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),$(cr SUCCESS 12)" "$GATES" ''; drun 11 702 1; drun 12 701 2; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:13:00Z
expect "dedupe 6: runs created in the same second rank by run id before attempt (newer red blocks)" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(cr SUCCESS 11),$(cr FAILURE 12)" "$GATES" ''; drun 11 701 1; drun 12 701 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z
expect "dedupe: an exact tie keeps both, so the red still blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(cr FAILURE 11),$(cr SUCCESS 12 '"_app":"vercel"')" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z
expect "dedupe: another app is never deduped against github-actions" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"

# a newer run without a verdict (skipped, unfinished, cancelled, billing-shaped) never hides an older red
crn() { printf '{"__typename":"CheckRun","name":"%s","status":"%s","conclusion":"%s","_id":%s%s}' "$1" "$2" "$3" "$4" "${5:+,$5}"; }
OLDWF() { drun 11 701 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z; }
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SKIPPED 12)" "$GATES" ''; OLDWF; printf '{"status":"completed","steps":[],"runner_id":0,"run_id":702,"labels":["acme-self-hosted"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-12.json"
expect "verdict P1: a newer draft-toggle skip does not hide an older red" 1 "checks-red=unit" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit IN_PROGRESS '' 12)" "$GATES" ''; OLDWF; drun 12 702 1
expect "verdict P2: wait_for_checks false, a newer in-progress run does not hide an older red" 1 "checks-red=unit" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$(crn verify COMPLETED FAILURE 11),$(crn verify QUEUED '' 12)" "$GATES" ''; OLDWF; drun 12 702 1
expect "verdict P3: an ignored_checks name, a newer queued run does not hide an older red" 1 "checks-red=verify" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED CANCELLED 12)" "$GATES" ''; OLDWF; drun 12 702 1
expect "verdict P4: wait_for_checks false, a newer cancelled run does not hide an older red" 1 "checks-red=unit" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SKIPPED 12)" "$GATES" ''; OLDWF; printf '{"status":"completed","steps":[],"runner_id":0,"run_id":702,"labels":["acme-self-hosted"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-12.json"
expect "verdict P5: a required check (no must_pass) is not hidden by a newer skipped run" 1 "checks-red=unit" env CM_REPO=acme-req "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED FAILURE 12)" "$GATES" ''; OLDWF; billjob 12; printf '{"status":"completed","steps":[],"runner_id":0,"run_id":702,"run_attempt":1,"labels":["ubuntu-latest"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-12.json"
expect "verdict P6: billing mode, a newer billing-shaped red does not hide an older real red" 1 "checks-red=unit" env CM_REPO=acme-tools "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; OLDWF; drun 12 702 1
expect "verdict: a newer run that really executed and passed still supersedes" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; OLDWF; printf '{"status":"completed","steps":[{"name":"x"}],"runner_id":3,"run_id":702,"run_attempt":null,"head_sha":"%s"}' "$H" > "$GH_DIR/job-12.json"
expect "dedupe 5: a job without run_attempt is NOT_READY" 1 "api-error=run-lookup-12" env $ST "$EV" 1 "$H"

# pull request ownership: only runs whose pull_requests is exactly this PR (1) take part in the dedupe
PRRED() { view "$(cr FAILURE 11),$(cr SUCCESS 12)" "$GATES" ''; drun 11 701 1; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z "$1"; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z "$2"; }
PRRED '[{"number":1,"base":{"ref":"main"}}]' '[{"number":1,"base":{"ref":"main"}}]'
expect "dedupe pr: both runs exactly this PR dedupe as before" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
PRRED '[{"number":1,"base":{"ref":"main"}},{"number":2}]' '[{"number":1,"base":{"ref":"main"}},{"number":2}]'
expect "dedupe pr Q1: two PRs on one head both listed on both runs never dedupe (red blocks)" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
PRRED '[]' '[]'
expect "dedupe pr Q2: empty pull_requests on both runs never dedupe (red blocks)" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
PRRED '[{"number":1,"base":{"ref":"main"}}]' '[{"number":2}]'
expect "dedupe pr: a newer green of a different PR does not hide this PR's red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
PRRED '[{"number":1,"base":{"ref":"main"}}]' '[]'
expect "dedupe pr: a newer green of unknown ownership does not hide this PR's red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
PRRED '[]' '[{"number":1,"base":{"ref":"main"}}]'
expect "dedupe pr: an older red of unknown ownership is not dropped by this PR's green" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
PRRED '[{"number":1,"base":{"ref":"main"}}]' '[{"number":1,"base":{"ref":"main"}},{"number":2}]'
expect "dedupe pr: a newer green shared with another PR does not hide this PR's red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
PRRED '[{"number":2}]' '[{"number":1,"base":{"ref":"main"}}]'
expect "dedupe pr: an older red of a different PR is not dropped by this PR's green" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
PRRED '[{"number":1,"base":{"ref":"main"}}]' '[{"number":1,"base":{"ref":"main"}}]'; printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:56:00Z","pull_requests":null,"referenced_workflows":[]}' > "$GH_DIR/run-702.json"
expect "dedupe pr: a run without a pull_requests list is NOT_READY" 1 "api-error=run-lookup-12" env $ST "$EV" 1 "$H"
# the job in the run's job list must point back at the check run
PRRED '[{"number":1,"base":{"ref":"main"}}]' '[{"number":1,"base":{"ref":"main"}}]'; printf '{"status":"completed","steps":[{"name":"x"}],"runner_id":3,"run_id":702,"run_attempt":1,"check_run_url":"https://api.github.com/repos/o/r/check-runs/5","head_sha":"%s"}' "$H" > "$GH_DIR/job-12.json"
expect "dedupe jobs: a job whose check_run_url points at another check run is NOT_READY" 1 "api-error=run-lookup-12" env $ST "$EV" 1 "$H"
# waiver after dedupe: an old billing-shaped red superseded by a newer verdict green no longer turns
# billing mode on, so a queued never-start run still blocks
view "$GUARD_REAL,$(crn check COMPLETED FAILURE 11),$(crn check COMPLETED SUCCESS 12),$NS" "$GATES" ''
printf '{"status":"completed","steps":[],"runner_id":0,"run_id":701,"run_attempt":1,"labels":["ubuntu-latest"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-11.json"
cp "$GH_DIR/ann-111.json" "$GH_DIR/ann-11.json" 2>/dev/null || printf '[{"annotation_level":"failure","path":".github","message":"The job was not started because recent account payments have failed"}]' > "$GH_DIR/ann-11.json"
drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z; nsjob 700 '["blacksmith-x"]' 88
expect "dedupe waiver: a superseded billing-shaped red keeps billing mode off, the queued run blocks" 1 "NOT_READY: checks-not-finished=test / tests node 24 1/12" "$EV" 1 "$H"
view "$GUARD_REAL,$(crn check COMPLETED FAILURE 11),$NS" "$GATES" ''
printf '{"status":"completed","steps":[],"runner_id":0,"run_id":701,"run_attempt":1,"labels":["ubuntu-latest"],"head_sha":"%s"}' "$H" > "$GH_DIR/job-11.json"
printf '[{"annotation_level":"failure","path":".github","message":"The job was not started because recent account payments have failed"}]' > "$GH_DIR/ann-11.json"; nsjob 700 '["blacksmith-x"]' 88
expect "dedupe waiver: without the newer green the billing run still turns billing mode on" 0 "MERGE_READY (billing mode, waived 1, never-start 1)" "$EV" 1 "$H"

# fail-open round: re-runs, finish order, run event, ambiguous job names
RUNS2() { drun 11 701 "${1:-1}"; drun 12 702 1; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z; }
view "$(crn unit IN_PROGRESS '' 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2 2
expect "fail-open 1: an in-progress re-run of an older run beside a newer green keeps waiting" 1 "NOT_READY: checks-not-finished=unit" env $ST "$EV" 1 "$H"
view "$(crn unit QUEUED '' 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2 2
expect "fail-open 1: a queued re-run of an older run beside a newer green keeps waiting" 1 "NOT_READY: checks-not-finished=unit" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11 '"_done":"2027-01-01T00:00:00Z"'),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2 2
expect "fail-open 2: a re-run that finished red after the newer green keeps the red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11 '"_done":"2000-01-01T00:00:00Z"'),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2 2
expect "fail-open 2: a red that finished before the newer green is still superseded" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11 '"_done":"none"'),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2 2
expect "fail-open 2: a red with no completed_at is kept (fail closed)" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
for ev in push workflow_dispatch pull_request_target; do
  view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z '[{"number":1,"base":{"ref":"main"}}]' "$ev"
  expect "fail-open 3: a newer $ev run does not hide a pull_request red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
  view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z '[{"number":1,"base":{"ref":"main"}}]' "$ev"
  expect "fail-open 3: an older $ev red is not dropped by a pull_request green" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
done
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:56:00Z","pull_requests":[{"number":1,"base":{"ref":"main"}}],"event":null,"referenced_workflows":[]}' > "$GH_DIR/run-702.json"
expect "fail-open 3: a run without an event is NOT_READY" 1 "api-error=run-lookup-12" env $ST "$EV" 1 "$H"
# 4: two jobs of one name in one run are ambiguous, the key is not deduped
amb_job() { printf '{"name":"unit","status":"completed","steps":[{"name":"x"}],"runner_id":3,"run_id":701,"run_attempt":1,"head_sha":"%s"}' "$H" > "$GH_DIR/job-13.json"; }
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12),$(crn unit COMPLETED SUCCESS 13)" "$GATES" ''; RUNS2; amb_job
expect "fail-open 4: two jobs named alike in one workflow: a newer green of one does not hide the other's red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SKIPPED 12),$(crn unit COMPLETED SUCCESS 13)" "$GATES" ''; RUNS2; amb_job
expect "fail-open 4: a newer skip of one same-named job does not hide the other's red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2
expect "fail-open 4: with one job of that name per run the dedupe still applies" 0 "MERGE_READY" env $ST "$EV" 1 "$H"

# n1: a completed run with an empty conclusion is red, also when it is the older re-run
view "$(crn unit COMPLETED '' 11 '"_done":"2027-01-01T00:00:00Z"'),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2 2
expect "n1: a completed re-run with an empty conclusion that finished after the green is red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
# n2: a retarget is read from the PR timeline (the last base_ref_changed event); only runs created
# after it take part in the dedupe. The runs' own pull_requests base.ref is current state, not run-time.
tl() { printf '%s' "$2" > "$GH_DIR/timeline-$1.json"; }
BC() { printf '{"event":"base_ref_changed","created_at":"%s"}' "$1"; }
LBL='{"event":"labeled","created_at":"2026-11-13T15:00:00Z"}'
R701() { view "$(crn unit COMPLETED FAILURE 11),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2; }
R701; tl 1 "[$LBL]"
expect "timeline: no base change, dedupe as before" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
R701; tl 1 "[$LBL,$(BC 2026-11-13T16:30:00Z)]"
expect "timeline NP10: a retarget between the red and the green (both report the current base): red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$(BC 2026-11-13T17:30:00Z)]"
expect "timeline: a base change after both runs: neither supersedes, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$(BC 2026-11-13T16:00:00Z)]"
expect "timeline: a base change before both runs still dedupes" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
R701; tl 1 "[$LBL,$LBL]"; tl 2 "[$(BC 2026-11-13T16:30:00Z)]"
expect "timeline: the base change on page 2 is found" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$(BC 2026-11-13T16:00:00Z)]"; tl 2 "[$(BC 2026-11-13T16:30:00Z)]"
expect "timeline: the LAST base change counts, not the first" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$(BC 2026-11-13T16:30:00Z)]"; tl 2 "[$(BC 2026-11-13T16:00:00Z)]"
expect "timeline: the LAST base change is the latest by time, not by page order" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701
expect "timeline: an API error means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST GH_API_FAIL=timeline "$EV" 1 "$H"
R701; tl 1 'not json'
expect "timeline: a non-JSON timeline means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 '{"message":"Server Error"}'
expect "timeline: a non-array timeline means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$LBL]"; tl 2 '[{"event":"base_ref_changed"'
expect "timeline: a truncated second page means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 '[{"event":"base_ref_changed"}]'
expect "timeline: a base_ref_changed without created_at means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
# F1: pull_requests == [this PR] is not proof of ownership; every referenced_workflows ref must be refs/pull/1/merge
R701; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z '[{"number":1,"base":{"ref":"main"}}]' pull_request refs/pull/2/merge
expect "SIB: a closed sibling PR's green (reports [1], ran at refs/pull/2/merge) does not hide this PR's red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z '[{"number":1,"base":{"ref":"main"}}]' pull_request refs/pull/2/merge
expect "SIB: a sibling's older red is not dropped by this PR's green" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:56:00Z","pull_requests":[{"number":1}],"event":"pull_request","referenced_workflows":[]}' > "$GH_DIR/run-702.json"
expect "SIB: a run without any referenced_workflows is never owned, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:56:00Z","pull_requests":[{"number":1}],"event":"pull_request","referenced_workflows":[{"path":"o/r/a.yml@%s","sha":"%s","ref":"refs/pull/1/merge"},{"path":"o/r/b.yml@%s","sha":"%s","ref":"refs/pull/2/merge"}]}' "$H" "$H" "$H" "$H" > "$GH_DIR/run-702.json"
expect "SIB: one foreign ref among the referenced workflows means not owned, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
# O4 to O6: the ref is compared exactly (no prefix, no suffix, no case folding, no other number)
for r in refs/pull/1/merge-x refs/pull/1/head REFS/PULL/1/MERGE refs/pull/10/merge refs/pull/1/merge/ " refs/pull/1/merge"; do
  R701; wfrun 702 .github/workflows/pr.yml 2026-11-13T16:56:00Z '[{"number":1,"base":{"ref":"main"}}]' pull_request "$r"
  expect "ref: a newer green with ref '$r' does not hide the red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
done
# A run body holding two JSON documents is a lookup failure, not an owned or unowned run
for tail in null '{}'; do
  R701; wfrun 701 .github/workflows/pr.yml 2026-11-13T16:13:00Z; printf '\n%s\n' "$tail" >> "$GH_DIR/run-701.json"
  expect "own: a multi-document run body ($tail after the owned run) is NOT_READY" 1 "api-error=run-lookup-11" env $ST "$EV" 1 "$H"
done
# jq -e judges only the last document of a body: exactly one JSON object is required
RW() { printf '{"path":".github/workflows/pr.yml","created_at":"%s","pull_requests":[{"number":1}],"event":"pull_request","referenced_workflows":%s}' "$1" "$2"; }
GOODRW='[{"path":"o/r/x.yml@'"$H"'","sha":"'"$H"'","ref":"refs/pull/1/merge"}]'
R701; { RW 2026-11-13T16:13:00Z '[1]'; echo; RW bad "$GOODRW"; echo; } > "$GH_DIR/run-701.json"
expect "own: an erroring first document with an owned last one (Y+X) is NOT_READY" 1 "api-error=run-lookup-11" env $ST "$EV" 1 "$H"
R701; { echo '"junk"'; RW 2026-11-13T16:13:00Z "$GOODRW"; echo; } > "$GH_DIR/run-701.json"
expect "own: a leading string document before the owned run is NOT_READY" 1 "api-error=run-lookup-11" env $ST "$EV" 1 "$H"
# A plain workflow (no referenced_workflows) is never deduped and its jobs list is never fetched
R701; printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:56:00Z","pull_requests":[{"number":1}],"event":"pull_request","referenced_workflows":[]}' > "$GH_DIR/run-702.json"
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:13:00Z","pull_requests":[{"number":1}],"event":"pull_request"}' > "$GH_DIR/run-701.json"
: > "$GH_DIR/calls.log"
expect "lookup: plain workflow runs stay red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
if grep -q '/actions/runs/70[12]/jobs' "$GH_DIR/calls.log"; then bad "lookup: jobs list fetched for a run that can never be owned"; else ok "lookup: no jobs list fetched for runs that can never be owned"; fi
R701; : > "$GH_DIR/calls.log"
expect "lookup: owned runs still dedupe" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
if grep -q '/actions/runs/70[12]/jobs' "$GH_DIR/calls.log"; then ok "lookup: owned runs fetch their jobs"; else bad "lookup: owned runs did not fetch jobs"; fi
# F2: an empty, null or partly null timeline is unreadable, not "no base change"
R701; tl 1 ' '
expect "F2: a whitespace timeline body means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 'null'
expect "F2: a bare null timeline means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$LBL]"; tl 2 'null'
expect "F2: a null page after an array page means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 '[]'
expect "F2: a real empty timeline ([]) is no base change, dedupe as before" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
# F3: every kind of base change event counts
for ev in base_ref_changed automatic_base_change_succeeded automatic_base_change_failed base_ref_deleted; do
  R701; tl 1 "[{\"event\":\"$ev\",\"created_at\":\"2026-11-13T16:30:00Z\"}]"
  expect "F3: a $ev event between the red and the green: red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
done
# F4: completed_at must be a whole-second ISO 8601 UTC timestamp, else it is treated as missing (kept)
view "$(crn unit COMPLETED FAILURE 11 '"_done":"2000-01-01T00:00:00.5Z"'),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2
expect "F4: a red with fractional-second completed_at is kept" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11 '"_done":"2000-01-01T00:00:00Z"'),$(crn unit COMPLETED SUCCESS 12 '"_done":"2026-12-01T00:00:00.5Z"')" "$GATES" ''; RUNS2
expect "F4: a green with fractional-second completed_at keeps the older red" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
view "$(crn unit COMPLETED FAILURE 11 '"_done":"2000-01-01T00:00:00+00:00"'),$(crn unit COMPLETED SUCCESS 12)" "$GATES" ''; RUNS2
expect "F4: a completed_at with an offset instead of Z is kept" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
# D5: a red that finished in the same second as the green is kept
view "$(crn unit COMPLETED FAILURE 11 '"_done":"2026-12-01T00:00:00Z"'),$(crn unit COMPLETED SUCCESS 12 '"_done":"2026-12-01T00:00:00Z"')" "$GATES" ''; RUNS2
expect "D5: a red finishing in the same second as the green is kept" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
# F5 / T5: a run must be created more than 120 seconds after the last base change
R701; tl 1 "[$(BC 2026-11-13T16:13:00Z)]"
expect "T5: a run created in the same second as the base change is not deduped" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$(BC 2026-11-13T16:12:30Z)]"
expect "F5: a run created 30 seconds after the base change is not deduped" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$(BC 2026-11-13T16:11:00Z)]"
expect "F5: a run created exactly 120 seconds after the base change is not deduped" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"
R701; tl 1 "[$(BC 2026-11-13T16:10:59Z)]"
expect "F5: a run created 121 seconds after the base change is deduped" 0 "MERGE_READY" env $ST "$EV" 1 "$H"
# T6: a null element in the timeline array is unreadable
R701; tl 1 "[null,$(BC 2026-11-13T16:00:00Z)]"
expect "T6: a null element in the timeline array means no dedupe, red blocks" 1 "NOT_READY: checks-red=unit" env $ST "$EV" 1 "$H"

view "$GUARD" "$GATES" ''
expect "timeline: a PR without duplicates never reads the timeline" 0 "MERGE_READY" env GH_API_FAIL=timeline "$EV" 1 "$H"

# head pinning, base branch
view "$GUARD" "$GATES" ''
expect "head: pr-evidence without a head is a usage error" 2 "usage" "$EV" 1
expect "head: pr-evidence with a short head is a usage error" 2 "usage" "$EV" 1 "$H12"
expect "head: a PR whose head is not the given one is NOT_READY" 1 "head-moved" "$EV" 1 0000000000000000000000000000000000000000
expect "head: a head that moves during the check is NOT_READY (TOCTOU)" 1 "head-moved-during-check" env GH_HEAD2=1111111111111111111111111111111111111111 "$EV" 1 "$H"
view "$GUARD" "$GATES" '' OPEN 0 release
expect "base: a PR against another base is NOT_READY" 1 "base=release" "$EV" 1 "$H"
view "" "$GATES" '' OPEN 0 develop
expect "base: per_repo base is honoured" 0 "MERGE_READY" env CM_REPO=acme-docs "$EV" 1 "$H"

# review enforcement (#130, #69 merged on an APPROVE line): pr-evidence.sh runs review-verdict.sh for the
# same head itself, so ONE command carries both verdicts and fails closed on anything but a passing pair.
# mkstub <name> [fake review-verdict.sh body]: a private copy of pr-evidence.sh and lib.sh beside a fake
# review-verdict.sh; prints the copy's pr-evidence.sh path (the real script looks only in its own dir)
mkstub() {
  local d="$ROOT/stub-${1//[^A-Za-z0-9]/_}/scripts"
  mkdir -p "$d"
  cp "$HERE/../pr-evidence.sh" "$HERE/../lib.sh" "$d/"
  if [ -n "${2:-}" ]; then printf '#!/usr/bin/env bash\n%s\n' "$2" > "$d/review-verdict.sh"; chmod +x "$d/review-verdict.sh"; fi
  printf '%s\n' "$d/pr-evidence.sh"
}
# rvcase <name> <want rc> <want text> <fake body> [env k=v ...]
rvcase() {
  local name="$1" rc="$2" text="$3" body="$4" ev; shift 4
  ev="$(mkstub "$name" "$body")"
  expect "review: $name" "$rc" "$text" env "$@" "$ev" 1 "$H"
}
PASSL="CLEAN codex=APPROVED head=$H"
OTHER=1111111111111111111111111111111111111111

# (a) the #69 shape: the Opus line says APPROVE, Codex APPROVED, local gates PASS
APPR="$(c OWNER acme-fleet-bot "Review verdict @$H12: APPROVE")"
view "$GUARD" "$LOCAL_GATES,$APPR,$CODEX_OK" ''
expect "review (a): an APPROVE Opus line makes evidence NOT_READY with review=" 1 "review=APPROVE codex=APPROVED head=$H (rc=1)" "$EV" 1 "$H"
expect_not "review (a): and it never prints MERGE_READY" 1 "MERGE_READY" "$EV" 1 "$H"
expect "review (a): --json carries the review line and NOT_READY" 1 '"review":"APPROVE codex=APPROVED head='"$H"'"' "$EV" 1 "$H" --json
expect "review (a): the verdict script itself still exits 1 for it" 1 "APPROVE codex=APPROVED" "$RV" 1 "$H"
# (b) the canonical words keep the happy path
view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''
expect "review (b): CLEAN plus Codex APPROVED is MERGE_READY" 0 "MERGE_READY" "$EV" 1 "$H"
expect "review (b): --json carries the passing review line" 0 '"review":"CLEAN codex=APPROVED head='"$H"'"' "$EV" 1 "$H" --json
view "$GUARD" "$LOCAL_GATES,$(c OWNER acme-fleet-bot "Review verdict @$H12: MINOR
- nit"),$CODEX_OK" ''
expect "review (b): MINOR plus Codex APPROVED is MERGE_READY" 0 "MERGE_READY" "$EV" 1 "$H"
view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$(c OWNER acme-fleet-bot "Codex review unavailable @$H12: quota"),$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")" ''
expect "review (b): CLEAN plus the DEGRADED single-review path is MERGE_READY" 0 "MERGE_READY" "$EV" 1 "$H"
# (c) real review-verdict.sh, every other verdict fails closed
view "$GUARD" "$LOCAL_GATES,$(c OWNER acme-fleet-bot "Review verdict @$H12: MAJOR"),$CODEX_OK" ''
expect "review (c): Opus MAJOR is NOT_READY" 1 "review=MAJOR codex=APPROVED head=$H (rc=1)" "$EV" 1 "$H"
view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK,$(c OWNER acme-fleet-bot "in-session review: /codex:review CHANGES_REQUESTED at $H12")" ''
expect "review (c): Codex CHANGES_REQUESTED is NOT_READY" 1 "review=CLEAN codex=CHANGES_REQUESTED head=$H (rc=1)" "$EV" 1 "$H"
view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN" ''
expect "review (c): no Codex review is NOT_READY" 1 "review=CLEAN codex=NONE head=$H (rc=1)" "$EV" 1 "$H"
view "$GUARD" "$LOCAL_GATES,$CODEX_OK" ''
expect "review (c): no Opus verdict is NOT_READY" 1 "review=NONE codex=APPROVED head=$H (rc=1)" "$EV" 1 "$H"
view "$GUARD" "$LOCAL_GATES,$(c OWNER acme-fleet-bot "Review verdict @${H:0:7}: CLEAN"),$CODEX_OK" ''
expect "review (c): a 7-char CLEAN is NOT_READY" 1 "review=SHORT-SHA codex=APPROVED head=$H (rc=1)" "$EV" 1 "$H"
view "$GUARD" "$LOCAL_GATES,$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN"),$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")" ''
expect "review (c): /review without the unavailable note is NOT_READY" 1 "review=CLEAN codex=UNNOTED head=$H (rc=1)" "$EV" 1 "$H"
view "$GUARD" "$LOCAL_GATES,$(c NONE outsider "Review verdict @$H12: CLEAN"),$CODEX_OK" ''
expect "review (c): an outsider's CLEAN is NOT_READY" 1 "review=NONE codex=APPROVED head=$H (rc=1)" "$EV" 1 "$H"
expect "review (c): a repo out of scope stays NOT_READY" 1 "repo-out-of-scope" env CM_REPO=other "$EV" 1 "$H"
# (j) only journaled comments count (#247 M1): the author lanes post from the same login as the merging lane
JN="$HOME/.concertmaster/lanes"
jappend() { CM_HOME="$HOME/.concertmaster" "$HERE/../lane-journal.sh" append "$@" >/dev/null; }
MAJ="$(c OWNER acme-fleet-bot "Review verdict @$H12: MAJOR")"; CR="$(c OWNER acme-fleet-bot "in-session review: /codex:review CHANGES_REQUESTED at $H12")"
# comments 9000..9004: gates, the merging lane's MAJOR and CHANGES_REQUESTED (journaled), then an author's CLEAN and APPROVED
JIDS="findings=9001 line=9002" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
expect "journal (j): an author CLEAN plus APPROVED after the journaled MAJOR leaves evidence NOT_READY" 1 "review=MAJOR codex=CHANGES_REQUESTED head=$H (rc=1)" "$EV" 1 "$H"
expect "journal (j): the verdict reads only the journaled MAJOR" 1 "MAJOR codex=CHANGES_REQUESTED head=$H" "$RV" 1 "$H"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
expect "journal (j): an entry that names the passing pair passes" 0 "MERGE_READY" "$EV" 1 "$H"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''
expect "journal (j): a passing pair with no journal entry is NOT_READY" 1 "review=NONE codex=NONE head=$H (rc=1)" "$EV" 1 "$H"
expect "journal (j): no journal entry gives a hint" 1 "hint: no exact review entry for #1 at $H12" "$RV" 1 "$H"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 aaaaaaaaaaaa findings=9001 line=9002"
expect "journal (j): ids journaled for another head do not count" 1 "review=NONE codex=NONE" "$EV" 1 "$H"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #11 $H12 findings=9001 line=9002"
expect "journal (j): ids journaled for another PR do not count" 1 "review=NONE codex=NONE" "$EV" 1 "$H"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 $H12 note=9001 9002"
expect "journal (j): numbers outside findings=, line= and unavailable= do not count" 1 "review=NONE codex=NONE" "$EV" 1 "$H"
NOTEJ="$(c OWNER acme-fleet-bot "Codex review unavailable @$H12: quota")"; RVOK="$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")"
JIDS="findings=9001 line=9003 unavailable=9002" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$NOTEJ,$RVOK" ''
expect "journal (j): a journaled unavailable note degrades" 0 "MERGE_READY" "$EV" 1 "$H"
JIDS="findings=9001 line=9003" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$NOTEJ,$RVOK" ''
expect "journal (j): an unjournaled unavailable note does not degrade" 1 "review=CLEAN codex=UNNOTED" "$EV" 1 "$H"
# round 1 of the review of #258: the entry is anchored, read field by field, role-bound; an edited comment never counts
jcase() { # jcase <label> <entry text or "-"> <want rc> <want text> [comments]: a fresh journal holding only that entry
  JIDS="" view "$GUARD" "${5:-$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK}" ''; [ "$2" = - ] || jappend pr-sweeper "$2"
  expect "journal (j): $1" "$3" "$4" "$EV" 1 "$H"
}
jcase "a mention of an entry inside other text is not an entry" "relayed: author says review #1 $H12 findings=9001 line=9002 is theirs" 1 "review=NONE codex=NONE"
jcase "a mention that ends in valid fields is still not an entry (only the line start counts)" "relayed from the author: review #1 $H12 findings=9001 line=9002" 1 "review=NONE codex=NONE"
jcase "a field given twice is not an entry" "review #1 $H12 findings=9001 line=9002 line=9002" 1 "no exact review entry"
jcase "an id with trailing junk is not an entry" "review #1 $H12 findings=9001abc line=9002" 1 "no exact review entry"
jcase "an id with a leading zero is not an entry" "review #1 $H12 findings=09001 line=9002" 1 "no exact review entry"
jcase "free text after the fields is not an entry" "review #1 $H12 findings=9001 line=9002 thanks" 1 "no exact review entry"
jcase "an approval id under unavailable= is not a machine line" "review #1 $H12 findings=9001 line=1 unavailable=9002" 1 "review=CLEAN codex=NONE"
jcase "the newest entry for the head is the one read" "review #1 $H12 findings=9001 line=9002" 0 "MERGE_READY"
JIDS="" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 $H12 findings=9003 line=9004"; jappend pr-sweeper "review #1 $H12 findings=9001 line=9002"
expect "journal (j): a newer entry naming the MAJOR wins over an older one naming a pass" 1 "review=MAJOR codex=CHANGES_REQUESTED" "$EV" 1 "$H"
expect "journal (j): a PR number with a leading zero reads the same entry" 1 "MAJOR codex=CHANGES_REQUESTED" "$RV" 01 "$H"
EDITED="$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN" | jq -c '.includesCreatedEdit = true')"
jcase "an edited verdict comment never counts" "review #1 $H12 findings=9001 line=9002" 1 "review=NONE codex=APPROVED" "$LOCAL_GATES,$EDITED,$CODEX_OK"
EDITEDL="$(c OWNER acme-fleet-bot "in-session review: /codex:review APPROVED at $H" | jq -c '.includesCreatedEdit = true')"
jcase "an edited machine line never counts" "review #1 $H12 findings=9001 line=9002" 1 "review=CLEAN codex=NONE" "$LOCAL_GATES,$OPUS_CLEAN,$EDITEDL"
jcase "a journaled comment that is gone counts as missing" "review #1 $H12 findings=9001 line=9077" 1 "review=CLEAN codex=NONE"
REVURL="$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN" | jq -c '.url = "https://github.com/AcmeOrg/acme-app/pull/1#pullrequestreview-9001"')"
jcase "an id from a review url (not an issue comment) never counts" "review #1 $H12 findings=9001 line=9002" 1 "review=NONE" "$LOCAL_GATES,$REVURL,$CODEX_OK"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 $H12 findings=9001 line=9002"
for k in $(seq 1 30); do jappend pr-sweeper "review #$((100 + k)) aaaaaaaaaaaa findings=1 line=2"; done
expect "journal (j): an entry 30 lines back is still read (the window is 500)" 0 "MERGE_READY" "$EV" 1 "$H"
jcase "no entry: the evidence reason carries the hint" - 1 "no exact review entry for #1 at $H12"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; mkdir -p "$JN/pr-sweeper"; rm -f -- "$JN/pr-sweeper/journal.md"; ln -s /dev/null "$JN/pr-sweeper/journal.md"
expect "journal (j): an unreadable journal says so in the reason" 1 "could not be read" "$EV" 1 "$H"
rm -f -- "$JN/pr-sweeper/journal.md"
# round 2 of the review of #258: the edit flag fails closed, the entry needs both ids, the url is whole, the window is real
NOKEY="$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN" | jq -c 'del(.includesCreatedEdit)')"
jcase "a comment with no edit flag never counts" "review #1 $H12 findings=9001 line=9002" 1 "review=NONE codex=APPROVED" "$LOCAL_GATES,$NOKEY,$CODEX_OK"
STRTRUE="$(c OWNER acme-fleet-bot "in-session review: /codex:review APPROVED at $H" | jq -c '.includesCreatedEdit = "true"')"
jcase "an edit flag that is not false (the string true) never counts" "review #1 $H12 findings=9001 line=9002" 1 "review=CLEAN codex=NONE" "$LOCAL_GATES,$OPUS_CLEAN,$STRTRUE"
jcase "an entry with no fields is not an entry" "review #1 $H12" 1 "no exact review entry"
jcase "an entry without line= is not an entry" "review #1 $H12 findings=9001" 1 "no exact review entry"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 $H12 findings=9001 line=9002"; jappend pr-sweeper "review #1 $H12$(printf '\302\240')findings=9001 line=9002"
expect "journal (j): a newer row with a non-breaking space after the sha is not an entry: the older exact row decides" 0 "MERGE_READY" "$EV" 1 "$H"
JIDS="findings=9001 line=9002" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 ${H12}findings=9003 line=9004"
expect "journal (j): a newer row whose field is glued to the sha is not an entry: the older journaled MAJOR still decides" 1 "review=MAJOR codex=CHANGES_REQUESTED" "$EV" 1 "$H"
JIDS="findings=9001 line=9002" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:01Z review #1 %s\tfindings=9003 line=9004\n' "$H12" >> "$JN/pr-sweeper/journal.md"
expect "journal (j): a newer row with a raw tab after the sha is not an entry: the older journaled MAJOR still decides" 1 "review=MAJOR codex=CHANGES_REQUESTED" "$EV" 1 "$H"
# only an exact row is an entry: a newer row in any other form is ignored, and the older exact row still decides
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
expect "journal (j): the older passing row alone is MERGE_READY (the control for the cases below)" 0 "MERGE_READY" "$EV" 1 "$H"
rawrow() { # rawrow <label> <row text after the timestamp, printf format, %s is the sha12>: a newer row written straight into the journal
  JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
  # shellcheck disable=SC2059  # the format is the test's own row
  printf "2026-12-11T00:00:02Z $2\n" "$H12" >> "$JN/pr-sweeper/journal.md"
  expect "journal (j): $1 is not an entry: the older exact row still decides" 0 "MERGE_READY" "$EV" 1 "$H"
}
rawrow "a newer row with a field glued to the sha" 'review #1 %sfindings=9001 line=9002'
rawrow "a newer row with a CR right after the sha" 'review #1 %s\rfindings=9001 line=9002'
rawrow "a newer row with an upper-case sha" "review #1 $(tr '[:lower:]' '[:upper:]' <<<"$H12") findings=9001 line=9002"
rawrow "a newer row with a 7-hex sha" "review #1 ${H12:0:7} findings=9001 line=9002"
rawrow "a newer row with a tab between the number and the sha" 'review #1\t%s findings=9001 line=9002'
rawrow "a newer row with a tab between review and the number" 'review\t#1 %s findings=9001 line=9002'
rawrow "a newer row with two spaces after the timestamp" ' review #1 %s findings=9001 line=9002'
rawrow "a newer row with a tab between fields" 'review #1 %s findings=9001\tline=9002'
rawrow "a newer row with a double space between fields" 'review #1 %s findings=9001  line=9002'
rawrow "a newer row with a leading zero on the number" 'review #01 %s findings=9001 line=9002'
rawrow "a newer row spelled Review" 'Review #1 %s findings=9001 line=9002'
rawrow "a newer row with an NBSP between the number and the sha" 'review #1\302\240%s findings=9001 line=9002'
rawrow "a newer row with an NBSP between review and the number" 'review\302\240#1 %s findings=9001 line=9002'
rawrow "a newer row with a colon after the number" 'review #1: %s findings=9001 line=9002'
rawrow "a newer row with no space before the number" 'review#1 %s findings=9001 line=9002'
rawrow "a newer row with a space inside the number" 'review # 1 %s findings=9001 line=9002'
rawrow "a newer row with an @ before the sha" 'review #1 @%s findings=9001 line=9002'
rawrow "a newer row with a letter after the number" 'review #1x %s findings=9001 line=9002'
rawrow "a newer row with two spaces before the sha" 'review #1  %s findings=9001 line=9002'
rawrow "a newer row with a space then a tab after the sha" 'review #1 %s \tfindings=9001 line=9002'
rawrow "a newer row with a 9-hex sha" "review #1 ${H12:0:9} findings=9001 line=9002"
rawrow "a newer row with its fields out of order" 'review #1 %s line=9002 findings=9001'
rawrow "a newer row with no PR number" 'review %s findings=9001 line=9002'
rawrow "a newer row spelled reviewed" 'reviewed #1 %s findings=9001 line=9002'
rawrow "a newer row spelled reviewing" 'reviewing #1 %s findings=9001 line=9002'
rawrow "a newer row with the sha split by a blank" "review #1 ${H12:0:7} ${H12:7} findings=9001 line=9002"
rawrow "a newer row with an 8-hex sha" "review #1 ${H12:0:8} findings=9001 line=9002"
rawrow "a newer row with a 10-hex sha" "review #1 ${H12:0:10} findings=9001 line=9002"
rawrow "a newer row with an 11-hex sha" "review #1 ${H12:0:11} findings=9001 line=9002"
rawrow "a newer row with nineteen digits of leading zeros on the number" 'review #0000000000000000001 %s findings=9001 line=9002'
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 $H12 findings=9001 line=9002"
expect "journal (j): a newer EXACT row overrides the older one (the journaled MAJOR decides)" 1 "review=MAJOR codex=CHANGES_REQUESTED" "$EV" 1 "$H"
rawline() { # rawline <label> <whole row, printf format, %s is the sha12>: a newer row with its own timestamp form
  JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
  # shellcheck disable=SC2059  # the format is the test's own row
  printf "$2\n" "$H12" >> "$JN/pr-sweeper/journal.md"
  expect "journal (j): $1 is not an entry: the older exact row still decides" 0 "MERGE_READY" "$EV" 1 "$H"
}
rawline "a newer row with a fractional timestamp" '2026-12-11T00:00:02.5Z review #1 %s findings=9001 line=9002'
rawline "a newer row with a blank before the timestamp" ' 2026-12-11T00:00:02Z review #1 %s findings=9001 line=9002'
rawline "a newer row with a lower-case t and z" '2026-12-11t00:00:02z review #1 %s findings=9001 line=9002'
rawline "a newer row with an offset timestamp" '2026-12-11T00:00:02+00:00 review #1 %s findings=9001 line=9002'
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:02Z review #12 %s findings=9001 line=9002\n' "$H12" >> "$JN/pr-sweeper/journal.md"
printf '2026-12-11T00:00:03Z review #1 aaaaaaaaaaaa findings=9001 line=9002\n' >> "$JN/pr-sweeper/journal.md"
expect "journal (j): newer rows for another PR (#12) or another head leave the older passing row deciding" 0 "MERGE_READY" "$EV" 1 "$H"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:04Z cm:running reviewing #1 %s now\n' "$H12" >> "$JN/pr-sweeper/journal.md"
expect "journal (j): a newer status line that starts with cm:running leaves the older passing row deciding" 0 "MERGE_READY" "$EV" 1 "$H"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:04Z cm:running review of #1 at %s, CLEAN, merge next\n' "$H12" >> "$JN/pr-sweeper/journal.md"
printf '2026-12-11T00:00:05Z see #12 review #1 %s next\n' "$H12" >> "$JN/pr-sweeper/journal.md"
expect "journal (j): newer status lines that mention the review further on leave the older passing row deciding" 0 "MERGE_READY" "$EV" 1 "$H"
# a non-canonical row that mentions this PR and head never decides and never voids, but the verdict reports it in one WARNING line
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:04Z review of #1 at %s, CLEAN\n' "$H12" >> "$JN/pr-sweeper/journal.md"
expect "journal (j): a status row after a valid entry reads MERGE_READY" 0 "MERGE_READY" "$EV" 1 "$H"
expect "journal (j): ... and the verdict prints one WARNING line for it" 0 "WARNING: 1 journal row(s) mention #1 at ${H12:0:7}" "$RV" 1 "$H"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:04Z review #1 %s  findings=9001 line=9002\n' "$H12" >> "$JN/pr-sweeper/journal.md"
expect "journal (j): a damaged review row after a valid entry reads MERGE_READY (it is not an entry)" 0 "MERGE_READY" "$EV" 1 "$H"
expect "journal (j): ... and the verdict prints one WARNING line naming it" 0 "WARNING: 1 journal row(s) mention #1 at ${H12:0:7} but are not an exact review entry, so they are ignored (newest: 2026-12-11T00:00:04Z review #1 $H12  findings=9001" "$RV" 1 "$H"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
expect_not "journal (j): exact rows only, nothing else about #1: no WARNING" 0 "WARNING" "$RV" 1 "$H"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:04Z review #12 %s findings=9001 line=9002\n' "$H12" >> "$JN/pr-sweeper/journal.md"
expect_not "journal (j): a row for another PR (#12) at this head is no WARNING for #1" 0 "WARNING" "$RV" 1 "$H"
# the WARNING on stdout alone: exactly one line, printable, the newest row cut at 120 bytes, after the verdict on every path
rvout() { # rvout <name> <rc> <stdout lines> <WARNING lines> <cmd...>: stderr dropped; the stdout is left in RVO
  local name="$1" rc="$2" nl="$3" nw="$4" got; shift 4
  RVO="$("$@" 2>/dev/null)"; got=$?
  if [ "$got" -eq "$rc" ] && [ "$(grep -c '' <<<"$RVO")" -eq "$nl" ] && [ "$(grep -c '^WARNING: ' <<<"$RVO")" -eq "$nw" ]; then ok "$name"; else bad "$name (rc=$got out=$RVO)"; fi
}
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:04Z review #1 %s  findings=9001 line=9002\n' "$H12" >> "$JN/pr-sweeper/journal.md"
printf '2026-12-11T00:00:05Z review of #1 at %s, CLEAN\n' "$H12" >> "$JN/pr-sweeper/journal.md"
rvout "warning: two ignored rows give one WARNING line, second on stdout, exit 0" 0 2 1 "$RV" 1 "$H"
[ "$(sed -n 1p <<<"$RVO")" = "CLEAN codex=APPROVED head=$H" ] && [[ "$(sed -n 2p <<<"$RVO")" == "WARNING: 2 journal row(s) mention #1 at ${H12:0:7} "*"(newest: 2026-12-11T00:00:05Z review of #1 at $H12, CLEAN)" ]] \
  && ok "warning: the count is 2, the newest row is named and ends without a stray ?" || bad "warning: text ($RVO)"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:05Z review #1 %s \033[31m findings=9001 line=9002 %s\r\n' "$H12" "$(printf 'x%.0s' $(seq 1 150))" >> "$JN/pr-sweeper/journal.md"
rvout "warning: a row with ESC, CR and over 120 bytes still gives one WARNING line" 0 2 1 "$RV" 1 "$H"
W2="$(sed -n 2p <<<"$RVO")"; W2N="${W2#*(newest: }"; W2N="${W2N%)}"
! LC_ALL=C grep -q '[^[:print:]]' <<<"$W2" && [ "${#W2N}" -eq 120 ] \
  && ok "warning: ESC and CR become ?, and the newest row is cut at 120 bytes" || bad "warning: sanitised ($(od -c <<<"$W2" | head -3))"
X=abcdef0123456789abcdef0123456789abcdef01
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:05Z review of #1 at %s, CLEAN\n' "${X:0:12}" >> "$JN/pr-sweeper/journal.md"
rvout "warning: on the head-moved path it follows the head-moved line (exit 1)" 1 3 1 "$RV" 1 "$X"
[[ "$(sed -n 2p <<<"$RVO")" == "head-moved: expected $X" && "$(sed -n 3p <<<"$RVO")" == "WARNING: 1 journal row(s) mention #1 at ${X:0:7} "* ]] && ok "warning: head-moved order" || bad "warning: head-moved order ($RVO)"
JIDS="findings=9003 line=9004" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:05Z review of #1 at %s, CLEAN\n' "$H12" >> "$JN/pr-sweeper/journal.md"
rvout "warning: on the gh-failed path it follows the gh-failed verdict (exit 1)" 1 2 1 env GH_FIXTURE="$ROOT/no-such-view.json" "$RV" 1 "$H"
[ "$(sed -n 1p <<<"$RVO")" = "NONE codex=NONE gh-failed" ] && ok "warning: gh-failed verdict first" || bad "warning: gh-failed order ($RVO)"
# a NUL byte at the end of a newer row (bash would drop it and join an exact row): not an entry, warned
rawline "a newer row with a NUL byte at its end" '2026-12-11T00:00:02Z review #1 %s findings=9001 line=9002\0'
rvout "journal (j): ... and the NUL row gives one WARNING line" 0 2 1 "$RV" 1 "$H"
# evidence: a failing verdict carries the WARNING in its reason; a passing one is never failed by it
JIDS="findings=9001 line=9002" view "$GUARD" "$LOCAL_GATES,$MAJ,$CR,$OPUS_CLEAN,$CODEX_OK" ''
printf '2026-12-11T00:00:05Z review of #1 at %s, CLEAN\n' "$H12" >> "$JN/pr-sweeper/journal.md"
expect "evidence: a failing verdict's reason carries the WARNING" 1 "[WARNING: 1 journal row(s) mention #1 at ${H12:0:7}" "$EV" 1 "$H"
QURL="$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN" | jq -c '.url = "https://github.com/AcmeOrg/acme-app/pull/1?x=1#issuecomment-9001"')"
jcase "a url with a query string never counts" "review #1 $H12 findings=9001 line=9002" 1 "review=NONE" "$LOCAL_GATES,$QURL,$CODEX_OK"
TURL="$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN" | jq -c '.url = "https://github.com/AcmeOrg/acme-app/pull/1#issuecomment-9001\nx"')"
jcase "a url with text after the id never counts" "review #1 $H12 findings=9001 line=9002" 1 "review=NONE" "$LOCAL_GATES,$TURL,$CODEX_OK"
GHE="$(c OWNER acme-fleet-bot "Review verdict @$H12: CLEAN" | jq -c '.url = "https://ghe.example.com/AcmeOrg/acme-app/pull/1#issuecomment-9001"')"
jcase "an issue comment on another GitHub host counts" "review #1 $H12 findings=9001 line=9002" 0 "MERGE_READY" "$LOCAL_GATES,$GHE,$CODEX_OK"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; jappend pr-sweeper "review #1 $H12 findings=9001 line=9002"
J="$JN/pr-sweeper/journal.md"; for k in $(seq 1 501); do printf '2026-01-01T00:00:00Z filler %s\n' "$k" >> "$J"; done
expect "journal (j): an entry 501 lines back is outside the window and counts as missing" 1 "no exact review entry" "$EV" 1 "$H"
expect "journal (j): a PR number over ten digits is a usage error" 2 "usage" "$RV" 12345678901 "$H"
# the journaled line decides: a CHANGES_REQUESTED the merging lane did not journal does not override its degraded pass
JIDS="findings=9000 line=9003 unavailable=9002" view "$GUARD" "$OPUS_CLEAN,$(c OWNER acme-fleet-bot "in-session review: /codex:review CHANGES_REQUESTED at $H12"),$NOTE,$(c OWNER acme-fleet-bot "in-session review: /review APPROVED at $H")" ''
expect "journal (j): only the journaled machine line decides (an unjournaled CHANGES_REQUESTED does not)" 0 "CLEAN codex=DEGRADED" "$RV" 1 "$H"
cp "$CM_CONFIG" "$ROOT/cfg-lane.yaml"; printf 'review:\n  journal_lane: dev-sweeper\n' >> "$ROOT/cfg-lane.yaml"
JIDS="" view "$GUARD" "$LOCAL_GATES,$OPUS_CLEAN,$CODEX_OK" ''; jappend dev-sweeper "review #1 $H12 findings=9001 line=9002"
expect "journal (j): review.journal_lane names the journal that counts" 0 "CLEAN codex=APPROVED" env CM_CONFIG="$ROOT/cfg-lane.yaml" "$RV" 1 "$H"
expect "journal (j): the default lane ignores another lane's journal" 1 "NONE codex=NONE" "$RV" 1 "$H"
# (c) fake review-verdict.sh: every way it can fail, fail open nowhere
view "$GUARD" "$GATES" ''
MISSING_EV="$(mkstub missing)"
expect "review (c): review-verdict.sh missing is NOT_READY" 1 "review=script-missing" "$MISSING_EV" 1 "$H"
NOEXEC_EV="$(mkstub noexec "echo '$PASSL'")"; chmod -x "$(dirname "$NOEXEC_EV")/review-verdict.sh"
expect "review (c): review-verdict.sh not executable is NOT_READY" 1 "review=script-missing" "$NOEXEC_EV" 1 "$H"
rvcase "passing line and rc 0 is ready" 0 "MERGE_READY" "echo '$PASSL'"
rvcase "MINOR plus DEGRADED is ready" 0 "MERGE_READY" "echo 'MINOR codex=DEGRADED head=$H'"
rvcase "lines after the passing line are ignored" 0 "MERGE_READY" "echo '$PASSL'; echo 'hint: anything'"
rvcase "stderr noise beside the passing line is ignored" 0 "MERGE_READY" "echo noise >&2; echo '$PASSL'"
rvcase "empty output and rc 0" 1 "review=no-output (rc=0)" "exit 0"
rvcase "exit 2 (usage)" 1 "review=no-output (rc=2)" "echo usage >&2; exit 2"
rvcase "exit 2 with a passing line on the first line" 1 "review=$PASSL (rc=2)" "echo '$PASSL'; exit 2"
rvcase "leading text before a passing pair on the first line" 1 "review=bad-line: note: $PASSL" "echo 'note: $PASSL'"
rvcase "exit 1 with a passing-looking first line" 1 "review=$PASSL (rc=1)" "echo '$PASSL'; exit 1"
rvcase "exit 0 but the line is only on stderr" 1 "review=no-output (rc=0)" "echo '$PASSL' >&2"
rvcase "exit 0 with a different head" 1 "review=wrong-head: CLEAN codex=APPROVED head=$OTHER" "echo 'CLEAN codex=APPROVED head=$OTHER'"
rvcase "exit 0 with a 12-char head" 1 "review=bad-line: CLEAN codex=APPROVED head=$H12" "echo 'CLEAN codex=APPROVED head=$H12'"
rvcase "API error line" 1 "review=NONE codex=NONE gh-failed (rc=1)" "echo 'NONE codex=NONE gh-failed'; exit 1"
rvcase "config unreadable line" 1 "review=NONE codex=NONE config-unreadable (rc=1)" "echo 'NONE codex=NONE config-unreadable'; exit 1"
rvcase "head moved (second line)" 1 "(rc=1)" "echo 'CLEAN codex=APPROVED head=$OTHER'; echo 'head-moved: expected $H'; exit 1"
rvcase "killed by a signal" 1 "(rc=137)" 'kill -9 $$'
rvcase "pass line then SIGALRM" 1 "review=$PASSL (rc=142)" "echo '$PASSL'; kill -ALRM \$\$"
# timeout(1) exits 124; cm_timeout's perl alarm fallback (no timeout or gtimeout, e.g. macOS) dies of SIGALRM: 142
TO_EV="$(mkstub timeout "sleep 30")"
expect_re "review: timeout" 1 'review=no-output \(rc=(124|142)\)' env CM_REVIEW_VERDICT_TIMEOUT=1 "$TO_EV" 1 "$H"
rvcase "leading blank line before a passing line" 1 "review=no-output (rc=0)" "echo; echo '$PASSL'"
rvcase "trailing words" 1 "review=bad-line: $PASSL extra" "echo '$PASSL extra'"
rvcase "lower case words" 1 "review=bad-line: clean codex=approved head=$H" "echo 'clean codex=approved head=$H'"
rvcase "double space" 1 "review=bad-line: CLEAN  codex=APPROVED head=$H" "echo 'CLEAN  codex=APPROVED head=$H'"
rvcase "carriage return" 1 "review=bad-line: CLEAN codex=APPROVED head=$H?" "printf 'CLEAN codex=APPROVED head=%s\\r\\n' '$H'"
rvcase "APPROVE with rc 0" 1 "review=bad-line: APPROVE codex=APPROVED head=$H" "echo 'APPROVE codex=APPROVED head=$H'"
rvcase "MAJOR with rc 0" 1 "review=bad-line: MAJOR codex=APPROVED head=$H" "echo 'MAJOR codex=APPROVED head=$H'"
rvcase "CLEAN with codex UNNOTED and rc 0" 1 "review=bad-line: CLEAN codex=UNNOTED head=$H" "echo 'CLEAN codex=UNNOTED head=$H'"
rvcase "CLEAN with codex CHANGES_REQUESTED and rc 0" 1 "review=bad-line: CLEAN codex=CHANGES_REQUESTED head=$H" "echo 'CLEAN codex=CHANGES_REQUESTED head=$H'"
rvcase "CLEAN with codex NONE and rc 0" 1 "review=bad-line: CLEAN codex=NONE head=$H" "echo 'CLEAN codex=NONE head=$H'"
rvcase "SHORT-SHA with rc 0" 1 "review=bad-line: SHORT-SHA codex=APPROVED head=$H" "echo 'SHORT-SHA codex=APPROVED head=$H'"
rvcase "an unexpected rc 3" 1 "review=$PASSL (rc=3)" "echo '$PASSL'; exit 3"
# a 3 MB single-line output is bounded work: NOT_READY, quickly, never MERGE_READY. The run goes to a
# file, so a regression costs the 30 s timeout and not a wait on orphaned children.
BIG_EV="$(mkstub big "head -c 3000000 /dev/zero | tr '\\0' a")"
BIG_T0=$SECONDS
# cm_timeout, not timeout(1): default macOS has none (it falls back to gtimeout or a perl alarm)
# shellcheck source=SCRIPTDIR/../lib.sh
( . "$HERE/../lib.sh" 2>/dev/null; cm_timeout 30 "$BIG_EV" 1 "$H" ) > "$ROOT/big.out" 2>&1; BIG_RC=$?
if [ "$BIG_RC" -eq 1 ] && ! grep -qF MERGE_READY "$ROOT/big.out"; then ok "review: a 3 MB single-line output is NOT_READY, never MERGE_READY"; else bad "review: 3 MB output rc=$BIG_RC out=$(head -c 200 "$ROOT/big.out")"; fi
if grep -qF 'review=bad-line: aaaa' "$ROOT/big.out"; then ok "review: and the 3 MB output is reported as a bad line"; else bad "review: 3 MB output reason ($(head -c 200 "$ROOT/big.out"))"; fi
if [ $((SECONDS - BIG_T0)) -lt 5 ]; then ok "review: the 3 MB output is judged in under 5 seconds"; else bad "review: the 3 MB output took $((SECONDS - BIG_T0))s"; fi
# the verdict script gets this PR and this exact head, and the repo the evidence run uses
RVLOG="$ROOT/rv-args.log"; : > "$RVLOG"
ARGS_EV="$(mkstub args "echo \"\$*|\$CM_REPO\" >> '$RVLOG'; echo '$PASSL'")"
"$ARGS_EV" 1 "$H" >/dev/null 2>&1
view "" "$GATES" ''
env CM_REPO=acme-tools "$ARGS_EV" 1 "$H" >/dev/null 2>&1
if [ "$(cat "$RVLOG")" = "1 $H|acme-app
1 $H|acme-tools" ]; then ok "review: review-verdict.sh gets the same PR, head and repo"; else bad "review: review-verdict.sh args ($(tr '\n' ' ' < "$RVLOG"))"; fi
# nothing is remembered between runs: the same copy passes, then fails when its verdict script fails
view "$GUARD" "$GATES" ''
SWAP_EV="$(mkstub swap "echo '$PASSL'")"
expect "review (e): a first run with a passing verdict is MERGE_READY" 0 "MERGE_READY" "$SWAP_EV" 1 "$H"
printf '#!/usr/bin/env bash\necho "APPROVE codex=APPROVED head=%s"\nexit 1\n' "$H" > "$(dirname "$SWAP_EV")/review-verdict.sh"
expect "review (e): the next run does not reuse the earlier pass" 1 "review=APPROVE codex=APPROVED head=$H (rc=1)" "$SWAP_EV" 1 "$H"
# (d) the old gate was `pr-evidence.sh ... && review-verdict.sh ... | tail`: evidence alone must now refuse
old_gate() { "$EV" 1 "$H" && "$RV" 1 "$H" | tail -n 1; }
view "$GUARD" "$LOCAL_GATES,$APPR,$CODEX_OK" ''
expect_not "review (d): the old evidence && verdict | tail pattern cannot pass a bad verdict" 1 "MERGE_READY" old_gate
expect_not "review (d): pr-evidence alone returns non-zero for a bad verdict" 1 "MERGE_READY" "$EV" 1 "$H" --json
view "$GUARD" "$GATES" ''
expect "review (d): the same pattern passes a good verdict" 0 "CLEAN codex=APPROVED" old_gate
# (e) shared inputs: a pass for one head or PR never satisfies another
HB=fedcba9876543210fedcba9876543210fedcba98
HB12=${HB:0:12}
bview() { # bview <file> <comments>: a PR 2 view at head HB
  printf '{"number":2,"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","headRefOid":"%s","baseRefName":"main","statusCheckRollup":[%s],"comments":[%s],"changedFiles":0}' "$HB" "$GUARD" "$2" \
    | jq -c '.comments |= (to_entries | map(.value + {url: "https://github.com/AcmeOrg/acme-app/pull/2#issuecomment-\(9500 + .key)"}))' > "$1"
  # the merging lane journaled every comment of this view for PR 2 at HB
  CM_HOME="$HOME/.concertmaster" "$HERE/../lane-journal.sh" append pr-sweeper \
    "review #2 $HB12 $(jq -r '[.comments[] | select(.author.login == "acme-fleet-bot") | {u: (.url | capture("issuecomment-(?<n>[0-9]+)$")? | .n), b: .body} | select(.u != null)] as $c
    | [ ([$c[] | select(.b | startswith("Review verdict @"))] | last | if . then "findings=\(.u)" else "findings=1" end),
        ([$c[] | select(.b | startswith("in-session review:"))] | last | if . then "line=\(.u)" else "line=1" end),
        ([$c[] | select(.b | startswith("Codex review unavailable @"))] | last | if . then "unavailable=\(.u)" else empty end) ] | join(" ")' "$1")" >/dev/null
}
view "$GUARD" "$GATES" ''; cp "$ROOT/view.json" "$ROOT/view-a.json"
bview "$ROOT/view-b-stale.json" "$GATES"
expect "review (e): head A's whole pass (gates, Opus, Codex) does not satisfy head B" 1 "review=NONE codex=NONE head=$HB (rc=1)" env GH_FIXTURE="$ROOT/view-b-stale.json" GH_HEAD="$HB" "$EV" 2 "$HB"
GATES_B="$(c OWNER acme-fleet-bot "Local gates @$HB12: PASS"),$(c OWNER acme-fleet-bot "Review verdict @$HB12: CLEAN"),$(c OWNER acme-fleet-bot "in-session review: /codex:review APPROVED at $HB")"
bview "$ROOT/view-b-pass.json" "$GATES_B"
expect "review (e): head B with its own pass is MERGE_READY" 0 "MERGE_READY" env GH_FIXTURE="$ROOT/view-b-pass.json" GH_HEAD="$HB" "$EV" 2 "$HB"
# head B starts with letters, so case matters: a newer row with its sha in upper case is not an entry (ignored)
printf '2026-12-11T00:00:09Z review #2 %s findings=9501 line=9502\n' "$(tr '[:lower:]' '[:upper:]' <<<"$HB12")" >> "$JN/pr-sweeper/journal.md"
expect "review (e): a newer upper-case row for head B is not an entry: its older exact row still decides" 0 "MERGE_READY" env GH_FIXTURE="$ROOT/view-b-pass.json" GH_HEAD="$HB" "$EV" 2 "$HB"
bview "$ROOT/view-b-bad.json" "$(c OWNER acme-fleet-bot "Local gates @$HB12: PASS"),$(c OWNER acme-fleet-bot "Review verdict @$HB12: APPROVE"),$(c OWNER acme-fleet-bot "in-session review: /codex:review APPROVED at $HB")"
# two PRs at once (A passes, B has an APPROVE line), both ways round, three times: no result leaks
PAR_OK=1
for _ in 1 2 3; do
  for order in ab ba; do
    if [ "$order" = ab ]; then
      env GH_FIXTURE="$ROOT/view-a.json" "$EV" 1 "$H" > "$ROOT/par-a.out" 2>&1 & pa=$!
      env GH_FIXTURE="$ROOT/view-b-bad.json" GH_HEAD="$HB" "$EV" 2 "$HB" > "$ROOT/par-b.out" 2>&1 & pb=$!
    else
      env GH_FIXTURE="$ROOT/view-b-bad.json" GH_HEAD="$HB" "$EV" 2 "$HB" > "$ROOT/par-b.out" 2>&1 & pb=$!
      env GH_FIXTURE="$ROOT/view-a.json" "$EV" 1 "$H" > "$ROOT/par-a.out" 2>&1 & pa=$!
    fi
    wait "$pa"; ra=$?; wait "$pb"; rb=$?
    [ "$ra" -eq 0 ] && grep -qF MERGE_READY "$ROOT/par-a.out" || PAR_OK=0
    [ "$rb" -eq 1 ] && grep -qF "review=APPROVE" "$ROOT/par-b.out" && ! grep -qF MERGE_READY "$ROOT/par-b.out" || PAR_OK=0
  done
done
if [ "$PAR_OK" = 1 ]; then ok "review (e): two PRs at once, a pass and an APPROVE, never leak into each other"; else bad "review (e): parallel runs leaked (a=$(cat "$ROOT/par-a.out") b=$(cat "$ROOT/par-b.out"))"; fi

# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source=SCRIPTDIR/../lib.sh
slug() { ( . "$HERE/../lib.sh" 2>/dev/null; cm_org_slug "$1" ); }
expect "allowlist: listed repo in scope" 0 "acmeorg/acme-app" slug "https://github.com/AcmeOrg/acme-app.git"
expect "allowlist: sibling repo out of scope" 1 "" slug "https://github.com/AcmeOrg/other"
expect "allowlist: prefix lookalike out of scope" 1 "" slug "https://github.com/AcmeOrg/acme-app-fork"
# shellcheck disable=SC2031
export CM_ONLY_REPOS=""
expect "allowlist: empty env still uses config list" 1 "" slug "https://github.com/AcmeOrg/other"
unset CM_ONLY_REPOS
# shellcheck disable=SC2031
export CM_ORG=AcmeOrg
expect "allowlist: env org keeps config list" 1 "" slug "https://github.com/AcmeOrg/other"
unset CM_ORG
NOYQ="$ROOT/noyq"; mkdir -p "$NOYQ"; for t in jq git cat dirname tr uname find sed grep; do ln -s "$(command -v $t)" "$NOYQ/$t"; done
# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source=SCRIPTDIR/../lib.sh
unyq() { ( PATH="$NOYQ"; export CM_ORG=AcmeOrg; . "$HERE/../lib.sh" 2>/dev/null; cm_org_slug "$1" ); }
expect "allowlist: unreadable config fails closed" 1 "" unyq "https://github.com/AcmeOrg/acme-app"

# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source=SCRIPTDIR/../lib.sh
badyaml() { ( export CM_CONFIG="$HERE/fixtures/config.malformed.yaml" CM_ORG=AcmeOrg; . "$HERE/../lib.sh" 2>/dev/null; cm_org_slug "$1" ); }
expect "allowlist: malformed config with yq fails closed" 1 "" badyaml "https://github.com/AcmeOrg/acme-app"

# a project config.yaml (next to scripts/) with no github.only_repos fails closed
PC="$ROOT/projcopy"; mkdir -p "$PC/scripts"; cp "$HERE/../lib.sh" "$PC/scripts/lib.sh"
printf 'schema: concertmaster.config/v1\ngithub: { org: AcmeOrg, main_repo: acme-app }\n' > "$PC/config.yaml"
# shellcheck disable=SC2329,SC2030,SC2031
noallow() { ( unset CM_CONFIG; . "$PC/scripts/lib.sh" 2>/dev/null; cm_org_slug "$1" ); }
expect "allowlist: project config without only_repos fails closed" 1 "" noallow "https://github.com/AcmeOrg/acme-app"
printf 'schema: concertmaster.config/v1\ngithub: { org: AcmeOrg, main_repo: acme-app, only_repos: [acme-app] }\n' > "$PC/config.yaml"
expect "allowlist: the same project config with only_repos is in scope" 0 "acmeorg/acme-app" noallow "https://github.com/AcmeOrg/acme-app"
CC="$HERE/../config-check.sh"
yq 'del(.github.only_repos)' "$HERE/../../config.example.yaml" > "$ROOT/noallow.yaml"
expect "config-check: a config without github.only_repos fails" 1 "FAIL github.only_repos" "$CC" --config "$ROOT/noallow.yaml"
yq '.github.only_repos = []' "$ROOT/noallow.yaml" > "$ROOT/emptyallow.yaml"
expect "config-check: an empty github.only_repos fails" 1 "FAIL github.only_repos" "$CC" --config "$ROOT/emptyallow.yaml"

# any config without only_repos is broken unless CM_TEST=1 (test runs only)
printf 'schema: concertmaster.config/v1\ngithub: { org: AcmeOrg, main_repo: acme-app }\n' > "$ROOT/noallow-any.yaml"
# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source=SCRIPTDIR/../lib.sh
anyallow() { ( export CM_CONFIG="$ROOT/noallow-any.yaml"; . "$HERE/../lib.sh" 2>/dev/null; cm_scope_ok 2>/dev/null && echo "broken=0" || echo "broken=1"; cm_org_slug "$1" ); }
expect "allowlist: CM_CONFIG without only_repos is broken outside a test run" 1 "broken=1" env -u CM_TEST bash -c "$(declare -f anyallow); HERE='$HERE' ROOT='$ROOT'; anyallow https://github.com/AcmeOrg/acme-app"
expect "allowlist: the same config is usable under CM_TEST=1" 0 "broken=0" env CM_TEST=1 bash -c "$(declare -f anyallow); HERE='$HERE' ROOT='$ROOT'; anyallow https://github.com/AcmeOrg/acme-app"
# config-check: no globs in only_repos, {head} in the gates, the pin left to merge.sh, a ci gate set
yq '.github.only_repos = ["*"]' "$ROOT/noallow.yaml" > "$ROOT/glob.yaml"
expect "config-check: only_repos with a glob fails" 1 "FAIL github.only_repos holds names" "$CC" --config "$ROOT/glob.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.gates.ci_gate = " "' "$ROOT/noallow.yaml" > "$ROOT/noci.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.gates.ready_value = 7' "$ROOT/noallow.yaml" > "$ROOT/readynum.yaml"
# the merge line: config-check runs the allowlist merge.sh runs (scripts/lib.sh cm_merge_line_check), so each refusal
# below is also one in scripts/test/merge.sh, word for word
mlc() { # mlc <label> <merge.command> <env_prefix> <reason text>
  MLC_C="$2" MLC_E="$3" yq '.github.only_repos = ["acme-app"] | .merge.command = strenv(MLC_C) | .merge.env_prefix = strenv(MLC_E)' "$ROOT/noallow.yaml" > "$ROOT/ml.yaml"
  expect "config-check merge line: $1" 1 "$4" "$CC" --config "$ROOT/ml.yaml"
  expect "config-check merge line: $1 (a FAIL line)" 1 "FAIL merge line: merge." "$CC" --config "$ROOT/ml.yaml"
}
mlc "the pin in merge.command" "gh pr merge {pr} -R {org}/{repo} --merge --match-head-commit {head}" "" "merge.command carries --match-head-commit"
mlc "a ; in merge.command" "gh pr merge {pr} -R {org}/{repo} --merge; true" "" "outside its allowlist"
mlc "a quote in env_prefix" "gh pr merge {pr} -R {org}/{repo}" 'GH_HOST="x"' "merge.env_prefix holds only"
mlc "another repo" "gh pr merge {pr} -R Acme/other --merge" "" "names the repo only as -R {org}/{repo}"
mlc "a -- word" "gh pr merge {pr} -R {org}/{repo} --merge --" "" "outside its allowlist: --"
mlc "the pin in env_prefix" "gh pr merge {pr} -R {org}/{repo}" "X=--match-head-commit" "merge.env_prefix carries --match-head-commit"
mlc "GH_REPO in env_prefix" "gh pr merge {pr} -R {org}/{repo}" "GH_REPO=Acme/other" "merge.env_prefix holds only"
mlc "--repo Acme/other in env_prefix" "gh pr merge {pr} -R {org}/{repo}" "--repo Acme/other" "merge.env_prefix holds only"
mlc "FOO in env_prefix (not NAME=value)" "gh pr merge {pr} -R {org}/{repo}" "FOO" "merge.env_prefix holds only"
mlc "another PR first, {pr} later" "gh pr merge 99 -R {org}/{repo} --body {pr}" "" "must start: gh pr merge {pr}"
mlc "{pr} twice" "gh pr merge {pr} -R {org}/{repo} --subject {pr}" "" "outside its allowlist: --subject"
mlc "-R inside a flag cluster" "gh pr merge {pr} -R {org}/{repo} -mRAcme/x" "" "outside its allowlist"
mlc "-m-R" "gh pr merge {pr} -R {org}/{repo} -m-R" "" "outside its allowlist: -m-R"
mlc "a brace expansion" "gh pr merge {pr} -R {org}/{repo} {--auto,--merge}" "" "outside its allowlist"
mlc "a bare \$ variable" "gh pr merge {pr} -R {org}/{repo} \$MERGE_FLAGS" "" "outside its allowlist"
mlc "--body {pr} then another PR" "gh pr merge --body {pr} 99 -R {org}/{repo} --squash" "" "must start: gh pr merge {pr}"
mlc "-t {pr} then another PR" "gh pr merge -t {pr} 99 -R {org}/{repo}" "" "must start: gh pr merge {pr}"
mlc "a trailing -b" "gh pr merge {pr} -R {org}/{repo} --squash -b" "" "outside its allowlist: -b"
mlc "--admin" "gh pr merge {pr} -R {org}/{repo} --squash --admin" "" "never merges past branch protection"
mlc "GH_MERGE_BYPASS in env_prefix" "gh pr merge {pr} -R {org}/{repo}" "GH_MERGE_BYPASS=1" "merge.env_prefix holds only"
mlc "sudo before gh" "sudo gh pr merge {pr} -R {org}/{repo}" "" "must start: gh pr merge {pr}"
mlc "a glob" "gh pr merge {pr} -R {org}/{repo} --[a]dmin" "" "outside its allowlist"
mlc "a NAME= word before gh" "GH_HOST=other.example gh pr merge {pr} -R {org}/{repo}" "" "must start: gh pr merge {pr}"
mlc "a \$ in an env_prefix value" "gh pr merge {pr} -R {org}/{repo}" "GH_HOST=\$EVIL" "merge.env_prefix holds only"
mlc "PATH in env_prefix" "gh pr merge {pr} -R {org}/{repo}" "PATH=/tmp/evil:/usr/bin" "merge.env_prefix holds only"
yq '.github.only_repos = ["acme-app"] | .merge.command = "gh pr merge {pr} -R {org}/{repo} --squash --admin" | .merge.allow_admin = true' "$ROOT/noallow.yaml" > "$ROOT/ml.yaml"
expect "config-check merge line: --admin fails even with merge.allow_admin: true" 1 "FAIL merge line: merge.command holds --admin" "$CC" --config "$ROOT/ml.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.command = "gh pr merge {pr} -R {org}/{repo} --squash" | .merge.env_prefix = "GH_HOST=ghe-test.example.net GH_TOKEN=x1"' "$ROOT/noallow.yaml" > "$ROOT/ml.yaml"
expect "config-check merge line: allowlisted flags and env names pass" 1 "ok   merge line: merge.command and merge.env_prefix pass" "$CC" --config "$ROOT/ml.yaml"
expect_not "config-check merge line: ... and the merge line is not a FAIL" 1 "FAIL merge line" "$CC" --config "$ROOT/ml.yaml"
expect "config-check: a ready_value that is not a string fails" 1 "FAIL merge.gates.ready_value is a non-blank string" "$CC" --config "$ROOT/readynum.yaml"
expect "config-check: a blank merge.gates.ci_gate fails (a command, or none)" 1 "FAIL merge.gates.ci_gate is a command or none" "$CC" --config "$ROOT/noci.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.gates.review_verdict = "x {pr}"' "$ROOT/noallow.yaml" > "$ROOT/norvhead.yaml"
expect "config-check: review_verdict without {head} fails" 1 "FAIL merge.gates.review_verdict takes {head}" "$CC" --config "$ROOT/norvhead.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.gates.evidence = "x {pr} --json"' "$ROOT/noallow.yaml" > "$ROOT/noevhead.yaml"
expect "config-check: evidence without {head} fails" 1 "FAIL merge.gates.evidence takes {head}" "$CC" --config "$ROOT/noevhead.yaml"

# no config at all is no allowlist (outside a test run); allowlist entries match exact names only
rm -f -- "$PC/config.yaml"
# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source=SCRIPTDIR/../lib.sh
nocfg() { ( unset CM_CONFIG CM_TEST; export CM_HOME="$ROOT/emptyhome" CM_ORG=AcmeOrg CM_ONLY_REPOS=acme-app; . "$PC/scripts/lib.sh" 2>/dev/null; cm_org_slug "$1" ); }
expect "allowlist: no config file fails closed even with env CM_ORG and CM_ONLY_REPOS" 1 "" nocfg "https://github.com/AcmeOrg/acme-app"
# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source=SCRIPTDIR/../lib.sh
starenv() { ( export CM_ONLY_REPOS='*'; . "$HERE/../lib.sh" 2>/dev/null; cm_org_slug "$1" ); }
expect "allowlist: env CM_ONLY_REPOS='*' does not widen scope" 1 "" starenv "https://github.com/AcmeOrg/other"
expect "allowlist: env CM_ONLY_REPOS='*' does not even match acme-app" 1 "" starenv "https://github.com/AcmeOrg/acme-app"
yq '.github.only_repos = ["acme-app"] | .merge.per_repo.x.billing_fallback.never_start_workflows = [".github/workflows/unrailed.yml"]' "$ROOT/noallow.yaml" > "$ROOT/unrailed.yaml"
expect "config-check: a never_start workflow that is not a rail path fails" 1 "FAIL merge.per_repo never_start_workflows" "$CC" --config "$ROOT/unrailed.yaml"

# an env CM_ONLY_REPOS narrows the config list, never widens it
# shellcheck disable=SC2329,SC2030,SC2031
# shellcheck source=SCRIPTDIR/../lib.sh
envlist() { ( export CM_ONLY_REPOS="$1"; . "$HERE/../lib.sh" 2>/dev/null; cm_org_slug "$2" ); }
expect "allowlist: env list adds no repo the config lacks" 1 "" envlist "acme-app other" "https://github.com/AcmeOrg/other"
expect "allowlist: env list keeps a repo both lists name" 0 "acmeorg/acme-app" envlist "acme-app other" "https://github.com/AcmeOrg/acme-app"
expect "allowlist: env list narrows the config list" 1 "" envlist "acme-tools" "https://github.com/AcmeOrg/acme-app"
expect "allowlist: an env list sharing nothing matches nothing" 1 "" envlist "other" "https://github.com/AcmeOrg/acme-app"
# config-check: the fallback must carry a current expiry
yq '.github.only_repos = ["acme-app"] | .merge.per_repo.x.billing_fallback = {"expires_at": "2000-01-01"}' "$ROOT/noallow.yaml" > "$ROOT/expired.yaml"
expect "config-check: an expired billing_fallback fails" 1 "FAIL merge.per_repo billing_fallback.expires_at" "$CC" --config "$ROOT/expired.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.per_repo.x.billing_fallback = {"never_start_labels": ["a"]}' "$ROOT/noallow.yaml" > "$ROOT/noexpiry.yaml"
expect "config-check: a billing_fallback without expires_at fails" 1 "FAIL merge.per_repo billing_fallback.expires_at" "$CC" --config "$ROOT/noexpiry.yaml"

yq '.github.only_repos = ["acme-app"] | .merge.per_repo.x.billing_fallback = {"expires_at": "2026-99-99"}' "$ROOT/noallow.yaml" > "$ROOT/e3.yaml"
expect "config-check E3: a date that does not exist fails" 1 "FAIL merge.per_repo billing_fallback.expires_at" "$CC" --config "$ROOT/e3.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.per_repo.x.test_paths = {"docs_only_regex": "([unclosed"}' "$ROOT/noallow.yaml" > "$ROOT/badre.yaml"
expect "config-check W13b: a docs_only_regex that does not compile fails" 1 "FAIL merge.per_repo test_paths" "$CC" --config "$ROOT/badre.yaml"
yq '.github.only_repos = ["acme-app"] | .merge.per_repo.x.test_paths = "oops"' "$ROOT/noallow.yaml" > "$ROOT/tpstr.yaml"
expect "config-check W14: a test_paths that is not a map fails" 1 "FAIL merge.per_repo test_paths" "$CC" --config "$ROOT/tpstr.yaml"

# ---- issue #138 begin --------------------------------------------------------------------------
# Required checks fail closed: a skipped or neutral run is not a pass, and only a pull_request run of
# this PR counts. Expiry cases are pinned to a date.
PRS1='[{"number":1,"base":{"ref":"main"}}]'
# evrun <check id> <run id> <event> [pull_requests json]: the check run belongs to a pr.yml Actions run of that event
evrun() { drun "$1" "$2" 1; printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:00:00Z","event":"%s","pull_requests":%s,"referenced_workflows":[]}' "$3" "${4:-$PRS1}" > "$GH_DIR/run-$2.json"; }
# shellcheck disable=SC2329  # called through expect
RQ() { env CM_REPO=acme-req "$EV" 1 "$H"; }
REQ2="${REQ/\"_id\":800/\"_id\":801}"
OTHER='{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SKIPPED","_id":802}'

view "$REQ" "$GATES" ''
expect "138 baseline: a green pull_request run of the required check is MERGE_READY" 0 "MERGE_READY" RQ
# 1. skipped or neutral
view "${REQ/SUCCESS/SKIPPED}" "$GATES" ''
expect "138 skipped: a skipped required run does not satisfy the check" 1 "required-skipped=unit" RQ
view "${REQ/SUCCESS/NEUTRAL}" "$GATES" ''
expect "138 neutral: a neutral required run does not satisfy the check" 1 "required-skipped=unit" RQ
view "$G9,$U9,${R9/SUCCESS/SKIPPED}" "$GATES" 'src/a.ts'
expect "138 skipped (must_pass): a skipped required run is required-skipped" 1 "required-skipped=relay" PL
expect "138 skipped (must_pass): and stays required-not-green" 1 "required-not-green=relay" PL
view "$G9,$U9,${R9/SUCCESS/NEUTRAL}" "$GATES" 'src/a.ts'
expect "138 neutral (must_pass): a neutral required run is required-skipped" 1 "required-skipped=relay" PL
view "$REQ,$OTHER" "$GATES" ''
expect "138 skipped: a skipped run of a NON-required check does not block" 0 "MERGE_READY" RQ
# a green PR run beside a skipped duplicate: the green one counts, whatever the order
view "${REQ/SUCCESS/SKIPPED},$REQ2" "$GATES" ''
expect "138 duplicate: skipped first, green second is MERGE_READY" 0 "MERGE_READY" RQ
view "$REQ,${REQ2/SUCCESS/SKIPPED}" "$GATES" ''
expect "138 duplicate: green first, skipped second is MERGE_READY" 0 "MERGE_READY" RQ
view "$G9,${U9/SUCCESS/SKIPPED},${U9/\"_id\":901/\"_id\":903},$R9" "$GATES" 'src/a.ts'
expect "138 duplicate (must_pass): skipped plus green is MERGE_READY" 0 "MERGE_READY" PL
view "${REQ/SUCCESS/SKIPPED},${REQ2/SUCCESS/NEUTRAL}" "$GATES" ''
expect "138 duplicate: two skipped or neutral runs are still required-skipped" 1 "required-skipped=unit" RQ
# preserved: the existing exemptions still apply, the skip rule sits on top of them
yq '.merge.per_repo."acme-req".wait_for_checks = false' "$HERE/fixtures/config.allowlist.yaml" > "$ROOT/rq-nowait.yaml"
yq '.merge.gates.ignored_checks += ["unit"]' "$HERE/fixtures/config.allowlist.yaml" > "$ROOT/rq-ignored.yaml"
view "${REQ/SUCCESS/SKIPPED}" "$GATES" ''
expect "138 skipped: wait_for_checks false does not excuse a skipped required run" 1 "required-skipped=unit" env CM_CONFIG="$ROOT/rq-nowait.yaml" CM_REPO=acme-req "$EV" 1 "$H"
expect "138 skipped: ignored_checks does not excuse a skipped required run" 1 "required-skipped=unit" env CM_CONFIG="$ROOT/rq-ignored.yaml" CM_REPO=acme-req "$EV" 1 "$H"
view "${REQ/COMPLETED/IN_PROGRESS}" "$GATES" ''
expect "138 preserved: wait_for_checks false still does not wait for an unfinished required run" 0 "MERGE_READY" env CM_CONFIG="$ROOT/rq-nowait.yaml" CM_REPO=acme-req "$EV" 1 "$H"
expect "138 preserved: ignored_checks still excuses an unfinished required run" 0 "MERGE_READY" env CM_CONFIG="$ROOT/rq-ignored.yaml" CM_REPO=acme-req "$EV" 1 "$H"
expect "138 preserved: a required run in progress is still waited for by default" 1 "checks-not-finished=unit" RQ
view "${REQ/SUCCESS/FAILURE}" "$GATES" ''
expect "138 preserved: a red required run is still checks-red" 1 "checks-red=unit" RQ
# preserved: a billing-shaped required run is waived by id, as before

# 2. the run event
for ev in push workflow_dispatch schedule pull_request_target; do
  view "$REQ" "$GATES" ''; evrun 800 90 "$ev"
  expect "138 event: a $ev run does not satisfy a required check" 1 "missing-check=unit(not-pr-run)" RQ
done
view "$REQ" "$GATES" ''; evrun 800 90 push '[]'
expect "138 event: a push run with no pull_requests does not satisfy it either" 1 "missing-check=unit" RQ
view "$G9,$U9,$R9" "$GATES" 'src/a.ts'; evrun 901 91 push
expect "138 event (must_pass): a green push run does not satisfy the check" 1 "missing-check=unit(not-pr-run)" PL
view "$REQ" "$GATES" ''; evrun 800 90 pull_request
expect "138 event: a pull_request run of this PR is MERGE_READY" 0 "MERGE_READY" RQ
view "$REQ" "$GATES" ''; evrun 800 90 pull_request '[{"number":2}]'
expect "138 event: a pull_request run of another PR does not count" 1 "missing-check=unit(not-this-pr)" RQ
view "$REQ" "$GATES" ''; evrun 800 90 pull_request '[]'
expect "138 event: a pull_request run listing no PR does not count" 1 "missing-check=unit(not-this-pr)" RQ
view "$REQ" "$GATES" ''; evrun 800 90 pull_request '[{"number":1},{"number":2}]'
expect "138 event: a run shared by two PRs is unknown ownership and does not count" 1 "missing-check=unit(not-this-pr)" RQ
# a push run beside the PR run: the PR run decides
view "$REQ,$REQ2" "$GATES" ''; evrun 800 90 push
expect "138 duplicate: a green push run plus a green PR run is MERGE_READY" 0 "MERGE_READY" RQ
view "$REQ,${REQ2/SUCCESS/SKIPPED}" "$GATES" ''; evrun 800 90 push
expect "138 duplicate: a green push run plus a skipped PR run is required-skipped" 1 "required-skipped=unit" RQ
# the event cannot be determined: NOT_READY
view "$REQ" "$GATES" ''; evrun 800 90 pull_request
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:00:00Z","event":null,"pull_requests":%s,"referenced_workflows":[]}' "$PRS1" > "$GH_DIR/run-90.json"
expect "138 event: a null event is NOT_READY" 1 "api-error=required-event-800" RQ
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:00:00Z","event":"","pull_requests":%s,"referenced_workflows":[]}' "$PRS1" > "$GH_DIR/run-90.json"
expect "138 event: an empty event is NOT_READY" 1 "api-error=required-event-800" RQ
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:00:00Z","pull_requests":%s,"referenced_workflows":[],"_nodefault":["event"]}' "$PRS1" > "$GH_DIR/run-90.json"
expect "138 event: a missing event field is NOT_READY" 1 "api-error=required-event-800" RQ
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:00:00Z","event":"pull_request","referenced_workflows":[],"_nodefault":["pull_requests"]}' > "$GH_DIR/run-90.json"
expect "138 event: a missing pull_requests field is NOT_READY" 1 "api-error=required-event-800" RQ
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:00:00Z","event":"pull_request","pull_requests":["x"],"referenced_workflows":[]}' > "$GH_DIR/run-90.json"
expect "138 event: a pull_requests list of non-objects is NOT_READY" 1 "api-error=required-event-800" RQ
printf '{"path":".github/workflows/pr.yml","created_at":"2026-11-13T16:00:00Z","event":"pull_request","pull_requests":[null],"referenced_workflows":[]}' > "$GH_DIR/run-90.json"
expect "138 event: a pull_requests list holding null is NOT_READY" 1 "api-error=required-event-800" RQ
view "$REQ" "$GATES" ''; evrun 800 90 pull_request
expect "138 event: an Actions run API error is NOT_READY" 1 "api-error=required-check-800" env GH_API_FAIL=wfrun CM_REPO=acme-req "$EV" 1 "$H"
expect "138 event: an Actions job API error is NOT_READY" 1 "api-error=required-check-800" env GH_API_FAIL=jobs CM_REPO=acme-req "$EV" 1 "$H"

# ---- issue #138 end ----------------------------------------------------------------------------

[ "$FAILS" -eq 0 ] && { echo "ALL PASS"; exit 0; }
echo "$FAILS FAILED"; exit 1
