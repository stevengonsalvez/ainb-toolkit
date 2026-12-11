#!/usr/bin/env bash
# lane-handover.sh: the lane's working state on its GitHub issue, so a lead can be swapped to another agent vendor, host or
# account without rewriting its brief by hand (#247 P-T11). lane-record.sh keeps one state line; this keeps the rest a new
# lead needs: its open PRs and heads, its queue, its children and its lane rules.
#
#   scripts/lane-handover.sh build <lane>   # print the block from the ledger (read only, no gh call)
#   scripts/lane-handover.sh post  <lane>   # post it on the lane issue as one comment, only when it changed
#   scripts/lane-handover.sh read  <lane>   # print the newest posted block (trusted authors only)
#
# The block, first line `cm:handover <lane>`, then one `- ` line each: state and lead (agent, model, host, worktree); open
# PRs the lead drives (ledger prs with driver = the lead, state OPEN) with their head; the lane queue; the lead's children
# (workers whose parent is the lead) with their state; the lane rules (the `## lane: <lane>` section of
# references/project-local.md, at most 20 lines); and how to resume it on ANY vendor: start the agent in the lead's worktree
# with the lane's brief from references/lanes.md, then `scripts/lane-handover.sh read <lane>` as its first input.
# Nothing in it is a credential: the text is refused when it looks like one, and `@` is replaced so nobody is notified.
# The issue is config lanes[].issue in github.org/github.record_repo (default github.main_repo), as for lane-record.sh.
# post keeps the sha256 of the last posted block in $CM_HOME/handover/<lane>.sha and makes no gh call when it is the same,
# so a tick may call it for every lane.
# Exit: 0 printed, posted or unchanged; 1 gh, the ledger or the state file failed; 2 usage, a lane with no issue (post and
# read), or a block that looks like a credential; 3 the ledger belongs to another project.
# shellcheck disable=SC2016  # the single-quoted filters are jq programs, not shell
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
die() { printf 'lane-handover: %s\n' "$1" >&2; exit "${2:-1}"; }
GH_TIMEOUT="${CM_GH_TIMEOUT:-60}"
cmd="${1:-}"; lane="${2:-}"
case "$cmd" in
  build|post|read) [ $# -eq 2 ] && [ -n "$lane" ] || die "usage: lane-handover.sh build|post|read <lane>" 2 ;;
  -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
  *) die "usage: lane-handover.sh build|post|read <lane>" 2 ;;
esac
[[ "$lane" =~ ^[A-Za-z0-9:._-]+$ ]] || die "usage: a lane is a plain name" 2

build() {
  local L rules
  L="$(cm_ledger_path)"
  cm_ledger_guard "$L" || exit 3
  [ -s "$L" ] || die "no ledger at $L" 1
  rules="$(awk -v h="## lane: $lane" '$0 == h {on=1; next} /^## / {on=0} on && NF {print; n++} n >= 20 {exit}' \
    "${CM_PROJECT_LOCAL:-$HERE/../references/project-local.md}" 2>/dev/null)"
  jq -r --arg l "$lane" --arg rules "$rules" '
    def s: tostring | gsub("[\r\n]+"; " ") | gsub("@"; "(at)");
    (.lanes[$l] // {}) as $ln
    | (($ln.lead // "") | tostring) as $lead
    | ((.workers // {})[$lead] // {}) as $w
    | "cm:handover \($l)",
      "- state: \(($ln.state // "unknown") | s); lead: \(if $lead == "" then "none" else ($lead | s) end) agent=\(($w.agent // "unset") | s) model=\(($w.model // "default") | s) host=\(($w.host // "unknown") | s) worktree=\(($w.path // "unknown") | s)",
      "- open PRs: \([ (.prs // {}) | to_entries[] | .value | select(type == "object" and .driver == $lead and $lead != "" and ((.state // "") | ascii_upcase) == "OPEN")
                        | "#\(.number // "?") head=\((.headSha // "unknown") | tostring | .[0:12]) \((.title // "") | s | .[0:60])" ] | if length == 0 then "none" else join("; ") end)",
      "- queue: \([ ($ln.queue // [])[]? | select(type == "object") | "\((.ref // "?") | s) \((.title // "") | s | .[0:60])" ] | if length == 0 then "empty" else join("; ") end)",
      "- children: \([ (.workers // {}) | to_entries[] | select((.value | type) == "object" and .value.parent == $lead and $lead != "")
                        | "\(.key | s) (\((.value.state // "unknown") | s))" ] | if length == 0 then "none" else join(", ") end)",
      "- lane rules: \(if $rules == "" then "none in references/project-local.md" else ($rules | s) end)",
      "- resume on any vendor: start the agent in the lead worktree with the lane brief from references/lanes.md, then give it `scripts/lane-handover.sh read \($l)` as its first input"' "$L" \
    || die "ledger $L unreadable" 1
}

if [ "$cmd" = build ]; then build; exit 0; fi

command -v gh >/dev/null 2>&1 || die "gh not found" 1
issue="$(cm_cfg_json '.lanes' '[]' | jq -r --arg l "$lane" '[.[]? | select(.name == $l) | .issue] | first // empty | select(type == "number" and . >= 1 and . == floor)' 2>/dev/null)"
[ -n "$issue" ] || die "lane '$lane' has no lanes[].issue in the config" 2
rrepo="$(cm_cfg .github.record_repo "$CM_REPO")"
[ -n "$CM_ORG" ] && [ -n "$rrepo" ] || die "github.org and github.record_repo (or main_repo) must be set" 2
api="repos/$CM_ORG/$rrepo/issues/$issue/comments"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cm-lane-handover.XXXXXX")" || die "cannot create a temp dir" 1
trap 'rm -rf -- "${tmp:?}"' EXIT

if [ "$cmd" = read ]; then
  raw="$(cm_timeout "$GH_TIMEOUT" gh api --paginate "$api?per_page=100" 2>"$tmp/err")" \
    || die "gh read of $CM_ORG/$rrepo#$issue failed: $(head -c 200 "$tmp/err" | tr '\n' ' ')" 1
  printf '%s' "$raw" | jq -sr --arg p "cm:handover $lane" '
    [ (add // [])[] | select((.author_association // "") | IN("OWNER", "MEMBER", "COLLABORATOR"))
      | select((.body // "") | split("\n")[0] | sub("\\s+$"; "") == $p) | {at: (.created_at // ""), id: (.id // 0), body} ]
    | sort_by(.at, .id) | last // empty | .body' 2>/dev/null || die "the comments of $CM_ORG/$rrepo#$issue were not a comment list" 1
  exit 0
fi

build > "$tmp/body" || exit $?
if cm_text_looks_secret < "$tmp/body"; then die "refused: the block looks like it holds a credential; nothing posted" 2; fi
sum="$(sha256sum "$tmp/body" 2>/dev/null || shasum -a 256 "$tmp/body")"; sum="${sum%% *}"
mkdir -p "$CM_HOME/handover" || die "cannot create $CM_HOME/handover" 1
[ "$(cat "$CM_HOME/handover/$lane.sha" 2>/dev/null)" != "$sum" ] || { echo "lane-handover: $lane unchanged"; exit 0; }
cm_timeout "$GH_TIMEOUT" gh api -X POST "$api" -F "body=@$tmp/body" >/dev/null 2>"$tmp/err" \
  || die "gh post to $CM_ORG/$rrepo#$issue failed (the next tick tries again): $(head -c 200 "$tmp/err" | tr '\n' ' ')" 1
printf '%s\n' "$sum" > "$CM_HOME/handover/$lane.sha.new" && mv -f "$CM_HOME/handover/$lane.sha.new" "$CM_HOME/handover/$lane.sha" \
  || die "posted, but $CM_HOME/handover/$lane.sha could not be written: the next tick posts again" 1
echo "lane-handover: $lane posted on $CM_ORG/$rrepo#$issue"
