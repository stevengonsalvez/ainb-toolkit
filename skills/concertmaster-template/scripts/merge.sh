#!/usr/bin/env bash
# merge.sh <pr> <40-hex head sha> [--dry-run]: the evidence command, the ci gate, the merge and its verify, then one journal line,
# in ONE call pinned to one head (#247 P-T12). It is NOT the whole merge gate: the list at the end names what the caller still does.
# The same steps were typed by hand every merge (3 merge variants in one session, a gate living in a temp folder that a reboot
# lost). Before step 1 it checks its input and the merge line and takes a lock (a lock folder $CM_HOME/merge-<pr>.lock, so two runs
# for one PR never overlap). Then, in order, stopping at the first that fails:
#   1. evidence   cfg.merge.gates.evidence with {pr} {org} {repo} {head} filled (default: scripts/pr-evidence.sh {pr} {head}
#                 --json, which also runs scripts/review-verdict.sh): exit 0 AND its output IS cfg.merge.gates.ready_value
#                 (default MERGE_READY, never empty): JSON with .result equal to it, else the whole first line equal to
#                 it or it and a space. Never a substring (NOT_MERGE_READY is not ready).
#   2. ci gate    cfg.merge.gates.ci_gate, filled: exit 0. EMPTY (the default): it prints "ci gate: skipped (merge.gates.ci_gate
#                 is empty)" and goes on to the merge, so a project that needs a local ci gate must set one.
#   3. merge      cfg.merge.env_prefix + cfg.merge.command, filled. The command must carry ` --match-head-commit {head}` and
#                 neither part may hold # ; | & $( a backtick or a newline (refused before step 1), so a push after step 1
#                 fails the merge at gh.
#   4. verify     cfg.merge.gates.verify_merged, filled (default: scripts/verify-merged.sh {pr}): exit 0. It runs after a failed
#                 merge command too (gh can fail after the server merged): verified means merged.
#   5. journal    one line `merged #<pr> at <sha>` in the pr-sweeper lane journal (scripts/lane-journal.sh append pr-sweeper
#                 ...). It is the pr-sweeper's own record for its next session; no script reads it.
# The placeholders are filled only with checked values (a whole number without leading zeros, 40 hex, the configured org and repo
# with no .. in them); each command is run by `bash -c` from config the owner wrote, never from PR text. --dry-run runs steps 1
# and 2 and prints `merge: would run: <env_prefix> <the filled merge.command>` (the marker, never the prefix).
# What stays the CALLER's before it calls merge.sh (references/lanes.md, pr-sweeper merge gate; SKILL.md, Merge gate):
#   - the review of record at this head and its journal entry (the default evidence command runs scripts/review-verdict.sh; a
#     custom evidence command must do the same or the caller runs it first)
#   - screenshots for a visible UI change (2a) and the migration check (3a)
#   - the rails and approved-only classes (cfg.merge.approved_only_classes)
#   - the freeze: scripts/fleet-state.sh check
# Output: one line per step `<step>: ok|FAIL|skipped <detail>` (a command's own output is cleaned: printable characters only, a
# token masked, 200 characters at most), then `merged #<pr> at <head12>` and `journal: ok|FAIL` as the LAST line, or `REFUSED #<pr>: <why>`.
# Exit: 0 merged (or --dry-run passed steps 1 and 2); 1 refused (input, config, lock, evidence or ci gate; nothing merged); 3 the
# merge command failed and the PR is not merged (or a moved head); 4 merged but not verified on the default branch: look now;
# 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:-}"; HEAD="${2:-}"; DRY=0
[ "${3:-}" = --dry-run ] && DRY=1
[[ "$PR" =~ ^[1-9][0-9]{0,9}$ && "$HEAD" =~ ^[0-9a-f]{40}$ ]] && { [ $# -eq 2 ] || { [ $# -eq 3 ] && [ "$DRY" = 1 ]; }; } \
  || { cm_warn "usage: merge.sh <pr> <40-hex head sha> [--dry-run]"; exit 2; }
[ "${CM_CFG_BROKEN:-0}" -eq 0 ] || { echo "REFUSED #$PR: config unreadable"; exit 1; }
[[ "$CM_ORG" =~ ^[A-Za-z0-9._-]+$ && "$CM_REPO" =~ ^[A-Za-z0-9._-]+$ && "$CM_ORG" != *..* && "$CM_REPO" != *..* ]] || { echo "REFUSED #$PR: org or repo is not a plain name"; exit 1; }
fill() { local c="$1"; c="${c//\{pr\}/$PR}"; c="${c//\{head\}/$HEAD}"; c="${c//\{org\}/$CM_ORG}"; c="${c//\{repo\}/$CM_REPO}"; printf '%s' "$c"; }
run() { # run <command>: runs it by bash -c, returns its exit code; stdout and stderr together are kept in $OUT, never printed raw
  OUT="$(bash -c "$1" 2>&1)"
}
# Whatever a command printed reaches a lead's context only through clean: newlines, escape sequences and every other
# non-printable byte become a space or "?", and a GitHub token is masked. show cuts the result to 200 characters AFTER the mask,
# so a token cut in half is never shown.
clean() { printf '%s' "$1" | tr '\n\r' '  ' | LC_ALL=C tr -c '[:print:]' '?' | sed -E 's/(gh[pousr]|github_pat)_[A-Za-z0-9_]{10,}/gh?_***/g'; }
show() { clean "$1" | cut -c1-200; }

# The merge line is checked before any gate runs. Both parts are run by `bash -c`, so a character that starts a comment, a second
# command, a pipe, a background job or a substitution could drop the pin (`gh pr merge {pr} # --match-head-commit {head}`):
# refused. What is left is one plain command whose arguments include the pin as two words, `--match-head-commit <the head>`.
MCMD="$(cm_cfg .merge.command "")"; PREFIX="$(cm_cfg .merge.env_prefix "")"
for part in "command:$MCMD" "env_prefix:$PREFIX"; do
  case "${part#*:}" in *'#'*|*';'*|*'|'*|*'&'*|*'$('*|*'`'*|*$'\n'*)
    echo "merge: FAIL merge.${part%%:*} holds one of # ; | & \$( a backtick or a newline"; echo "REFUSED #$PR: merge"; exit 1 ;; esac
done
case "$MCMD" in *' --match-head-commit {head}'|*' --match-head-commit {head} '*) ;;
  *) echo "merge: FAIL merge.command has no --match-head-commit {head}"; echo "REFUSED #$PR: merge"; exit 1 ;; esac
# One merge.sh per PR at a time: a lock folder $CM_HOME/merge-<pr>.lock (mkdir is atomic), removed on every exit. A run that
# does not get it touches nothing and leaves the other run's lock alone. A kill -9 leaves the folder: remove it by hand.
LOCK="$CM_HOME/merge-$PR.lock"
mkdir -p "$CM_HOME" 2>/dev/null
if mkdir "$LOCK" 2>/dev/null; then trap 'rmdir "$LOCK" 2>/dev/null' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM HUP
else echo "REFUSED #$PR: another merge.sh for this PR holds $LOCK (if none is running, remove that folder by hand)"; exit 1; fi
EVID="$(cm_cfg .merge.gates.evidence "")"; [ -n "$EVID" ] || EVID="'$HERE/pr-evidence.sh' {pr} {head} --json"
# cm_cfg answers its default for an empty string too, so read the value as JSON: absent is MERGE_READY, "" or blanks is refused
READY="$(cm_cfg_json .merge.gates.ready_value '"MERGE_READY"' | jq -r 'if type == "string" then . else tojson end')"
[ -n "${READY//[[:space:]]/}" ] || { echo "evidence: FAIL merge.gates.ready_value is empty"; echo "REFUSED #$PR: evidence"; exit 1; }
# ready_exact: the output is JSON with .result equal to the value, or (not JSON) its whole first line is the value or the value
# and a space. Never a substring: NOT_MERGE_READY, a reason or a PR title that holds the value is not ready.
ready_exact() {
  if jq empty <<<"$OUT" >/dev/null 2>&1; then
    jq -e -s --arg r "$READY" 'length == 1 and (.[0] | type == "object" and .result == $r)' <<<"$OUT" >/dev/null 2>&1
  else
    local first="${OUT%%$'\n'*}"
    [ "$first" = "$READY" ] || [[ "$first" == "$READY "* ]]
  fi
}
if run "$(fill "$EVID")" && ready_exact; then echo "evidence: ok $READY"
else echo "evidence: FAIL $(show "$OUT")"; echo "REFUSED #$PR: evidence"; exit 1; fi

CI="$(cm_cfg .merge.gates.ci_gate "")"
if [ -z "$CI" ]; then echo "ci gate: skipped (merge.gates.ci_gate is empty)"
elif run "$(fill "$CI")"; then echo "ci gate: ok"
else echo "ci gate: FAIL $(show "$OUT")"; echo "REFUSED #$PR: ci gate"; exit 1; fi

M="${PREFIX:+$PREFIX }$(fill "$MCMD")"
if [ "$DRY" = 1 ]; then echo "merge: would run: <env_prefix> $(clean "$(fill "$MCMD")")"; exit 0; fi
MERGE_FAILED=0
if run "$M"; then echo "merge: ok"
else echo "merge: FAIL $(show "$OUT")"; MERGE_FAILED=1; fi

# Verify runs after a failed merge command too: gh can fail after the server merged, and then a retry would only be refused.
VER="$(cm_cfg .merge.gates.verify_merged "")"; [ -n "$VER" ] || VER="'$HERE/verify-merged.sh' {pr}"
if run "$(fill "$VER")"; then echo "verify: ok $(show "$(printf '%s' "$OUT" | tail -n 1)" | cut -c1-120)"
elif [ "$MERGE_FAILED" = 1 ]; then echo "verify: FAIL $(show "$OUT")"; echo "REFUSED #$PR: merge (a push after the gate fails here)"; exit 3
else echo "verify: FAIL $(show "$OUT")"; echo "merged #$PR at ${HEAD:0:12} but NOT VERIFIED on the default branch: look now"; exit 4; fi
[ "$MERGE_FAILED" = 0 ] || echo "merge: the command failed but the PR is merged"

# The journal result is the LAST line, so a failure is the last thing the lead reads.
echo "merged #$PR at ${HEAD:0:12}"
"$HERE/lane-journal.sh" append pr-sweeper "merged #$PR at $HEAD (scripts/merge.sh)" >/dev/null 2>&1 \
  && echo "journal: ok" || echo "journal: FAIL (the merge stands; add the line by hand)"
exit 0
