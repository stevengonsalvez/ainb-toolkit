#!/usr/bin/env bash
# merge.sh <pr> <40-hex head sha> [--dry-run]: the evidence command, the ci gate, the merge and its verify, then one journal line,
# in ONE call pinned to one head (#247 P-T12). It is NOT the whole merge gate: the list at the end names what the caller still does.
# The same steps were typed by hand every merge (3 merge variants in one session, a gate living in a temp folder that a reboot
# lost). Before step 1 it checks its input and the merge line and takes a lock ($CM_HOME/merge-<org>-<repo>-<pr>.lock, a symlink
# to the holder's pid, so two runs for one PR never overlap). Then, in order, stopping at the first that fails:
#   1. evidence   cfg.merge.gates.evidence with {pr} {org} {repo} {head} filled (default: scripts/pr-evidence.sh {pr} {head}
#                 --json, which also runs scripts/review-verdict.sh): exit 0 AND its STDOUT is cfg.merge.gates.ready_value
#                 (default MERGE_READY, never empty): JSON with exactly one "result" key, equal to it, and no reasons; else
#                 exactly one non-empty line that is the value alone or pr-evidence.sh's billing line, a trailing CR
#                 dropped. Never a substring (NOT_MERGE_READY is not ready); stderr is shown on a FAIL, never matched.
#   1b. review    scripts/review-verdict.sh {pr} {head}, always (also behind a custom evidence command): exit 0, the review of
#                 record at this head counted only on the ids the merging lane journaled.
#   2. ci gate    cfg.merge.gates.ci_gate, filled: exit 0. It must be set: the literal "none" skips it and says so; empty or
#                 absent is refused.
#   3. merge      cfg.merge.env_prefix + cfg.merge.command, filled, then ` --match-head-commit <head>` appended by this script
#                 as the last two words. The command must NOT carry --match-head-commit itself, and neither part may hold
#                 # ; | & $( ) < > a quote, a backslash, a backtick or a newline (refused before step 1), so nothing in the
#                 line can drop, quote or hide the pin, and a push after step 1 fails the merge at gh. The command must name
#                 the PR as the word {pr}, once (the first positional after `merge` when that word is there), and the repo as
#                 `-R {org}/{repo}` (or `--repo {org}/{repo}`): no other -R or --repo, no -R inside a flag cluster, no `--`
#                 word, no $ and no brace but the placeholders, so it merges the PR the read below checks. env_prefix holds
#                 only NAME=value words, never GH_REPO. Every step runs under CM_MERGE_STEP_TIMEOUT seconds (default 600).
#   4. verify     after EVERY merge command it reads the PR (gh pr view, with env_prefix): only MERGED with this head goes
#                 on (a 0 exit can mean gh skipped a PR merged by someone else at another head, or an --auto or queue merge
#                 only enqueued, so an open PR is read again, 3 times a few seconds apart; a failed command can have merged
#                 on the server); another state or head, or a read that fails, is exit 3 and nothing is journaled. Then
#                 cfg.merge.gates.verify_merged, filled (default: scripts/verify-merged.sh {pr}): exit 0.
#   5. journal    one line `merged #<pr> at <sha> as <merge commit>` in the pr-sweeper lane journal (scripts/lane-journal.sh
#                 append pr-sweeper ...), the head the read proved. It is the pr-sweeper's own record; no script reads it.
# The placeholders are filled only with checked values (a whole number without leading zeros, 40 hex, the configured org and repo
# with no .. in them); each command is run by `bash -c` from config the owner wrote, never from PR text. --dry-run runs steps 1
# and 2 and prints `merge: would run: <env_prefix> <the filled merge.command>` (the marker, never the prefix).
# What stays the CALLER's before it calls merge.sh (references/lanes.md, pr-sweeper merge gate; SKILL.md, Merge gate):
#   - an automated review bot's verdict (cfg.merge.gates.review_verdict), in the merge-gate hook (SKILL.md, Merge gate)
#   - screenshots for a visible UI change (2a) and the migration check (3a)
#   - the rails and approved-only classes (cfg.merge.approved_only_classes)
#   - the freeze: scripts/fleet-state.sh check
# Output: one line per step `<step>: ok|FAIL|skipped <detail>` (a command's own output is cleaned: printable characters only, a
# token or credential masked, 200 characters at most), then `merged #<pr> at <head12>` and `journal: ok|FAIL` as the LAST line, or `REFUSED #<pr>: <why>`.
# Exit: 0 merged (or --dry-run passed steps 1 and 2); 1 refused (input, config, lock, evidence, review or ci gate; nothing merged); 3 the
# PR is not merged at this head after the merge command (or the outcome is unknown: look now); 4 merged but not verified on the default branch: look now;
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
[[ "$CM_ORG" =~ ^[A-Za-z0-9._-]+$ && "$CM_REPO" =~ ^[A-Za-z0-9._-]+$ && "$CM_ORG" != *..* && "$CM_REPO" != *..* && "$CM_ORG" != . && "$CM_REPO" != . ]] || { echo "REFUSED #$PR: org or repo is not a plain name"; exit 1; }
fill() { local c="$1"; c="${c//\{pr\}/$PR}"; c="${c//\{head\}/$HEAD}"; c="${c//\{org\}/$CM_ORG}"; c="${c//\{repo\}/$CM_REPO}"; printf '%s' "$c"; }
# every step is bounded: CM_MERGE_STEP_TIMEOUT seconds (default 600), so a hung gh never holds the per-PR lock for ever
STEP_T="${CM_MERGE_STEP_TIMEOUT:-600}"; [[ "$STEP_T" =~ ^[1-9][0-9]{0,4}$ ]] || STEP_T=600
run() { # run <command>: runs it by bash -c, returns its exit code; stdout and stderr together are kept in $OUT, never printed raw
  OUT="$(cm_timeout "$STEP_T" bash -c "$1" 2>&1)"
}
run_out() { # run_out <command>: as run, but $OUT is stdout only and $ERR stderr (shown on a FAIL, never matched)
  local e; e="$(mktemp "${TMPDIR:-/tmp}/cm-merge-err.XXXXXX")" || { OUT=""; ERR="cannot create a temp file"; return 1; }
  OUT="$(cm_timeout "$STEP_T" bash -c "$1" 2>"$e")"; local rc=$?; ERR="$(cat "$e")"; rm -f -- "$e"; return "$rc"
}
# Whatever a command printed reaches a lead's context only through clean: newlines and tabs become a space, escape
# sequences and every other non-printable byte are dropped (so one inside a token cannot split it), and a credential is
# masked: a GitHub token, an Authorization header value (quoted or not, with : or =), the password in a
# https://user:pass@ url (to its last @), an x-access-token, a *token value given with = or : (JSON included), an AWS
# key id (AKIA, ASIA).
# Escape sequences are dropped BEFORE the mask (the ESC byte is passed in, not written as \x1b, so BSD sed reads it too), so
# one inside a token cannot split it past the mask. show cuts the result to 200 characters AFTER the mask, so a token cut in
# half is never shown.
ESC=$'\033'; BEL=$'\007'; CR=$'\r'
clean() {
  printf '%s' "$1" | LC_ALL=C sed -E "s/${ESC}\\[[0-9;?]*[ -\\/]*[@-~]//g; s/${ESC}[]P^_][^${BEL}${ESC}]*(${BEL}|${ESC}\\\\)?//g; s/${ESC}.//g" \
    | tr '\n\r\t' '   ' | LC_ALL=C tr -cd '[:print:]' \
    | sed -E 's/(gh[pousr]|github_pat)_[A-Za-z0-9_]{10,}/gh?_***/g;
             s/([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]"? *[:=]? *"?(([Bb][Ee][Aa][Rr][Ee][Rr]|[Tt][Oo][Kk][Ee][Nn]|[Bb][Aa][Ss][Ii][Cc]) +)?"?)[^ ",}]+/\1***/g;
             s#(://[^/:@ ]*):[^ ]*@#\1:***@#g; s/x-access-token:[^@ ]+/x-access-token:***/g;
             s/([A-Za-z_]*[Tt][Oo][Kk][Ee][Nn]"? *[:=] *"?)[^ ",}]+/\1***/g; s/(AKIA|ASIA)[0-9A-Z]{16}/\1***/g'
}
show() { clean "$1" | cut -c1-200; }

# The merge line is checked before any gate runs. Both parts are run by `bash -c` and this script appends the pin as the last two
# words, so a character that starts a comment, a second command, a pipe, a background job, a substitution, a redirection or a
# heredoc, a quote that wraps the pin into another argument, or a backslash that glues it to one could drop it: refused. A pin
# in the config is refused too (two pins, or one where the config chose to put it).
MCMD="$(cm_cfg .merge.command "")"; PREFIX="$(cm_cfg .merge.env_prefix "")"
[ -n "${MCMD//[[:space:]]/}" ] || { echo "merge: FAIL merge.command is empty"; echo "REFUSED #$PR: merge"; exit 1; }
for part in "command:$MCMD" "env_prefix:$PREFIX"; do
  case "${part#*:}" in *'#'*|*';'*|*'|'*|*'&'*|*'$('*|*'('*|*')'*|*'<'*|*'>'*|*"'"*|*'"'*|*'\'*|*'`'*|*$'\n'*)
    echo "merge: FAIL merge.${part%%:*} holds one of # ; | & ( ) < > a quote, a backslash, a backtick or a newline"; echo "REFUSED #$PR: merge"; exit 1 ;; esac
  case "${part#*:}" in *--match-head-commit*)
    echo "merge: FAIL merge.${part%%:*} carries --match-head-commit: remove it, merge.sh appends the pin itself"; echo "REFUSED #$PR: merge"; exit 1 ;; esac
done
# the command merges the PR the read below checks: {pr} exactly once (the first positional after the word merge), the
# repo only as -R {org}/{repo} or --repo {org}/{repo}, no -R inside a flag cluster (-mR), no `--` (it would turn the
# appended pin into a positional), no $ (a variable could name anything) and no brace but the placeholders (brace
# expansion could add words)
read -ra W <<<"$MCMD"; npr=0; hasrepo=0; bad=""
nobr="${MCMD//\{pr\}/}"; nobr="${nobr//\{org\}/}"; nobr="${nobr//\{repo\}/}"; nobr="${nobr//\{head\}/}"
case "$MCMD" in *'$'*) bad='$' ;; esac
case "$nobr" in *'{'*|*'}'*) bad="a brace" ;; esac
for ((i = 0; i < ${#W[@]}; i++)); do
  w="${W[i]}"
  case "$w" in
    "{pr}") npr=$((npr + 1)) ;;
    merge) # the first positional after merge is {pr}: flags and the value of -R or --repo are skipped
      for ((k = i + 1; k < ${#W[@]}; k++)); do
        case "${W[k]}" in -R|--repo) k=$((k + 1)) ;; -*) ;; *) [ "${W[k]}" = "{pr}" ] || bad="merge ... ${W[k]}"; break ;; esac
      done ;;
    -R|--repo) if [ "${W[i+1]:-}" = "{org}/{repo}" ]; then hasrepo=1; i=$((i + 1)); else bad="$w ${W[i+1]:-}"; fi ;;
    -R*|--repo=*|--|-[!-]*R*) bad="$w" ;;
  esac
done
if [ "$npr" != 1 ] || [ "$hasrepo" = 0 ] || [ -n "$bad" ]; then
  echo "merge: FAIL merge.command must hold {pr} once (the first positional after merge) and -R {org}/{repo}, and no other repo, --, \$ or brace${bad:+ (found: $(show "$bad"))}"; echo "REFUSED #$PR: merge"; exit 1
fi
# env_prefix is environment only: NAME=value words, and never GH_REPO (gh would merge another repo than the read checks)
read -ra PW <<<"$PREFIX"
for w in "${PW[@]}"; do
  if ! [[ "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*$ ]] || [ "${w%%=*}" = GH_REPO ]; then
    echo "merge: FAIL merge.env_prefix holds only NAME=value words and never GH_REPO (found: $(show "$w"))"; echo "REFUSED #$PR: merge"; exit 1
  fi
done
# One merge.sh per PR at a time: $CM_HOME/merge-<org>-<repo>-<pr>.lock, a symlink to the holder's pid (creating a symlink is
# atomic and fails when the name exists), removed on every exit. A run that does not get it touches nothing and leaves the
# other run's lock alone, and names the pid and whether it still runs. A kill -9 leaves the link: remove it by hand.
LOCK="$CM_HOME/merge-$CM_ORG-$CM_REPO-$PR.lock"
mkdir -p "$CM_HOME" 2>/dev/null
if ln -s -- "$$" "$LOCK" 2>/dev/null; then trap '[ "$(readlink -- "$LOCK" 2>/dev/null)" != "$$" ] || rm -f -- "$LOCK"' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM HUP
else
  holder="$(readlink -- "$LOCK" 2>/dev/null)"
  if [[ "$holder" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$holder" 2>/dev/null && ! kill -0 "$holder" 2>&1 | grep -qi 'not permitted'; then
    echo "REFUSED #$PR: $LOCK is held by pid $holder, which is gone: if no merge.sh runs, remove it by hand"
  else echo "REFUSED #$PR: another merge.sh for this PR holds $LOCK (pid ${holder:-unknown})"; fi
  exit 1
fi
EVID="$(cm_cfg .merge.gates.evidence "")"; [ -n "$EVID" ] || EVID="'$HERE/pr-evidence.sh' {pr} {head} --json"
# cm_cfg answers its default for an empty string too, so read the value as JSON: absent is MERGE_READY, "" or blanks is refused
READY="$(cm_cfg_json .merge.gates.ready_value '"MERGE_READY"' | jq -r 'if type == "string" then . else tojson end')"
[ -n "${READY//[[:space:]]/}" ] || { echo "evidence: FAIL merge.gates.ready_value is empty"; echo "REFUSED #$PR: evidence"; exit 1; }
# ready_exact: stdout is ONE JSON object with exactly one top-level "result" key, equal to the value (a duplicate key is
# refused: jq keeps the last one), and no reasons (absent or [], given once); or (not JSON) exactly one non-empty line, a trailing CR
# dropped, that is the value alone or pr-evidence.sh's billing line "<value> (billing mode, waived <n>, never-start <n>)".
# Never a substring: NOT_MERGE_READY, a reason, a second line or a PR title holding the value is not ready.
ready_exact() {
  if jq empty <<<"$OUT" >/dev/null 2>&1; then
    # a raw \u escape could spell a key twice ("re\u0061sons"): refused, as are reasons given as anything but [] or absent
    ! grep -qF '\u' <<<"$OUT" \
      && jq -e -s --arg r "$READY" 'length == 1 and (.[0] | type == "object" and .result == $r and ((has("reasons") | not) or .reasons == []))' <<<"$OUT" >/dev/null 2>&1 \
      && [ "$(jq -c --stream 'select(length == 2 and (.[0] | length) == 1 and .[0][0] == "result")' <<<"$OUT" 2>/dev/null | wc -l)" -eq 1 ] \
      && [ "$(grep -o '"reasons"[[:space:]]*:' <<<"$OUT" | wc -l)" -le 1 ]   # a second reasons key could hide a list (a stray match only refuses)
  else
    local lines; lines="$(printf '%s\n' "$OUT" | sed "s/${CR}\$//" | grep -v '^[[:space:]]*$')"
    [ -n "$lines" ] && [ "$(printf '%s\n' "$lines" | wc -l)" -eq 1 ] || return 1
    [ "$lines" = "$READY" ] || { [ "${lines#"$READY "}" != "$lines" ] && [[ "${lines#"$READY "}" =~ ^\(billing\ mode,\ waived\ [0-9]+,\ never-start\ [0-9]+\)$ ]]; }
  fi
}
if run_out "$(fill "$EVID")" && ready_exact; then echo "evidence: ok $(show "$READY")"
else echo "evidence: FAIL $(show "$OUT${ERR:+ stderr: $ERR}")"; echo "REFUSED #$PR: evidence"; exit 1; fi
# 1b: the review of record, always, so a custom evidence command cannot skip it
if run "'$HERE/review-verdict.sh' $PR $HEAD"; then echo "review: ok $(show "$(printf '%s' "$OUT" | head -n 1)" | cut -c1-120)"
else echo "review: FAIL $(show "$OUT")"; echo "REFUSED #$PR: review"; exit 1; fi

# cm_cfg answers its default for an empty string too, so read it as JSON: "none" skips, empty or absent is refused
CI="$(cm_cfg_json .merge.gates.ci_gate '""' | jq -r 'if type == "string" then . else "" end')"
if [ -z "${CI//[[:space:]]/}" ]; then echo "ci gate: FAIL merge.gates.ci_gate is not set (a command, or none)"; echo "REFUSED #$PR: ci gate"; exit 1
elif [ "$CI" = none ]; then echo "ci gate: skipped (merge.gates.ci_gate is none)"
elif run "$(fill "$CI")"; then echo "ci gate: ok"
else echo "ci gate: FAIL $(show "$OUT")"; echo "REFUSED #$PR: ci gate"; exit 1; fi

M="${PREFIX:+$PREFIX }$(fill "$MCMD") --match-head-commit $HEAD"
if [ "$DRY" = 1 ]; then echo "merge: would run: <env_prefix> $(clean "$(fill "$MCMD") --match-head-commit $HEAD")"; exit 0; fi
MERGE_FAILED=0
if run "$M"; then echo "merge: ok"
else echo "merge: FAIL $(show "$OUT")"; MERGE_FAILED=1; fi

# After EVERY merge command the PR is read (with env_prefix, so the same host and token): a 0 exit does not prove our head
# merged (gh skips a PR someone else already merged at another head; --auto or a merge queue only enqueues), and a failed one
# may have merged on the server. Only MERGED with this head goes on to verify and the journal; anything else, or a read
# that fails, is exit 3 with no journal line.
# read_pr: stdout only (a gh notice on stderr never breaks it), exactly one JSON object
read_pr() { run_out "${PREFIX:+$PREFIX }gh pr view $PR -R $CM_ORG/$CM_REPO --json state,headRefOid,mergeCommit" && jq -e -s 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1 <<<"$OUT"; }
for try in 1 2 3; do
  read_pr || { echo "verify: FAIL the PR could not be read after the merge command: $(show "$OUT${ERR:+ stderr: $ERR}")"; echo "REFUSED #$PR: merge (outcome unknown: look now)"; exit 3; }
  V="$OUT"
  # an open PR after a 0 exit may be an --auto or queue merge still landing: read again, a bounded number of times
  [ "$MERGE_FAILED" = 0 ] && [ "$try" -lt 3 ] && jq -e '.state == "OPEN"' >/dev/null 2>&1 <<<"$V" || break
  sleep "${CM_MERGE_REREAD_S:-3}"
done
if ! jq -e --arg h "$HEAD" '.state == "MERGED" and .headRefOid == $h' >/dev/null 2>&1 <<<"$V"; then
  st="$(show "$(jq -r '"\(.state) at \(.headRefOid)"' <<<"$V" 2>/dev/null)")"
  case "$st" in
    "MERGED at "*) echo "verify: FAIL merged by someone else: the PR is $st, not ${HEAD:0:12}"; echo "REFUSED #$PR: merge (merged by someone else at another head)" ;;
    *) echo "verify: FAIL the PR is $st, not MERGED at ${HEAD:0:12} (read $try time(s): a queued or --auto merge is not recorded here)"; echo "REFUSED #$PR: merge (not merged at this head)" ;;
  esac
  exit 3
fi
VER="$(cm_cfg .merge.gates.verify_merged "")"; [ -n "$VER" ] || VER="'$HERE/verify-merged.sh' {pr}"
if run "$(fill "$VER")"; then echo "verify: ok $(show "$(printf '%s' "$OUT" | tail -n 1)" | cut -c1-120)"
else echo "verify: FAIL $(show "$OUT")"; echo "merged #$PR at ${HEAD:0:12} but NOT VERIFIED on the default branch: look now"; exit 4; fi
[ "$MERGE_FAILED" = 0 ] || echo "merge: the command failed but the PR is merged"

# The journal result is the LAST line, so a failure is the last thing the lead reads.
echo "merged #$PR at ${HEAD:0:12}"
MC="$(jq -r '.mergeCommit.oid // "" | select(test("^[0-9a-f]{40}$"))' <<<"$V" 2>/dev/null)"
"$HERE/lane-journal.sh" append pr-sweeper "merged #$PR at $HEAD as ${MC:-unknown} (scripts/merge.sh)" >/dev/null 2>&1 \
  && echo "journal: ok" || echo "journal: FAIL (the merge stands; add the line by hand)"
exit 0
