#!/usr/bin/env bash
# env-reviewer-check.sh: READ ONLY. Who can approve a run on the production environment, and could the agent's own token?
# The owner decision is that the owner is the required reviewer on the production environment and no agent approves.
# This script reports whether that holds. It never changes a setting: switching the reviewer is the owner's act
# (references/go-identity.md).
#
#   scripts/env-reviewer-check.sh [--env <name>] [--repo <name>]
#
# Reads with gh only: the environment's protection rules (`repos/<org>/<repo>/environments/<env>`), the login of the token
# in use (`user`), and, for a required team, whether that login is a member (`orgs/<org>/teams/<slug>/memberships/<login>`).
# Prints:
#     environment: <env> (<org>/<repo>)
#     required reviewers: yes (<n>): user:<login> team:<slug> ...    | none | unreadable
#     human required reviewer: yes | no
#     agent token login: <login> | unknown
#     agent token could approve: no (<why>) | yes (<why>) | unknown (<why>)
#     verdict: ok | NOT ok: <what to fix>
# Human reviewer: a User that is not a bot (a login ending [bot] or a Bot type is not human). The agent's token could approve
# when its login is a required user reviewer, or a member of a required team. An unreadable token login or team membership
# is `unknown`, which is treated as could-approve: the check fails closed. A team lookup that is not a clean 404 (a 403, a
# timeout) is unreadable, not "not a member". Reviewer data that is missing or malformed (no `protection_rules` list, a reviewer
# entry without a type and reviewer object) is `unreadable`. It writes no file anywhere.
# Defaults: --env from go_identity.environment (default production), --repo from github.main_repo, org from github.org.
# Exit: 0 ok (a human is a required reviewer and the agent's token could not approve); 1 not ok; 2 usage; 3 the environment,
# its reviewer data or a team membership could not be read (no access, no such environment, gh failed): nothing is assumed.
# Env CM_GH_TIMEOUT (default 60 s per call).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'env-reviewer-check: %s\n' "$1" >&2; exit "${2:-1}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 2
env="$(cm_cfg .go_identity.environment production)"; repo="$CM_REPO"
while [ $# -gt 0 ]; do
  case "$1" in
    --env) [ $# -ge 2 ] || die "usage: --env needs a name" 2; env="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || die "usage: --repo needs a name" 2; repo="$2"; shift 2 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) die "usage: env-reviewer-check.sh [--env <name>] [--repo <name>]" 2 ;;
  esac
done
env_re='^[A-Za-z0-9._ -]+$'; login_re='^[A-Za-z0-9][A-Za-z0-9._-]*(\[bot\])?$'
[[ $env =~ $env_re ]] || die "usage: bad environment name" 2
[[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || die "usage: bad repo name (set github.main_repo or pass --repo)" 2
[ -n "$CM_ORG" ] || die "github.org is not set" 2
command -v gh >/dev/null 2>&1 || die "gh not found" 3
T="${CM_GH_TIMEOUT:-60}"
envpath="$(printf '%s' "$env" | sed 's/ /%20/g')"
# stderr is merged into the captured text (no temp file); a merged warning on success fails the object check below, which is closed
raw="$(cm_timeout "$T" gh api "repos/$CM_ORG/$repo/environments/$envpath" 2>&1)" \
  || { printf 'environment: %s (%s/%s)\ncannot read it: %s\nverdict: NOT ok: the environment could not be read, so nothing is assumed\n' "$env" "$CM_ORG" "$repo" "$(printf '%s' "$raw" | head -c 200 | tr '\n' ' ')"; exit 3; }
printf '%s' "$raw" | jq -e 'type == "object"' >/dev/null 2>&1 || { printf 'environment: %s (%s/%s)\nverdict: NOT ok: the reply was not an environment\n' "$env" "$CM_ORG" "$repo"; exit 3; }

# is the reviewer data readable? protection_rules must be a list of objects, and every reviewer an object with a User or Team
# type and a reviewer object that names it; anything else is unreadable, never "none"
shape="$(printf '%s' "$raw" | jq -r 'if (.protection_rules | type) != "array" then "no protection_rules list"
  elif any(.protection_rules[]; type != "object") then "a protection rule that is not an object"
  elif any(.protection_rules[] | select(.type == "required_reviewers"); (.reviewers | type) != "array") then "a required_reviewers rule with no reviewers list"
  elif any(.protection_rules[] | select(.type == "required_reviewers") | .reviewers[];
      (type != "object") or ((.reviewer | type) != "object") or ((.type != "User" and .type != "Team"))
      or (.type == "User" and ((.reviewer.login | type) != "string"))
      or (.type == "Team" and (((.reviewer.slug // .reviewer.name) | type) != "string"))) then "a reviewer entry without a valid type and reviewer"
  else "ok" end' 2>/dev/null)"
if [ "$shape" != ok ]; then
  printf 'environment: %s (%s/%s)\nrequired reviewers: unreadable\nverdict: NOT ok: the required reviewers could not be read (%s), so nothing is assumed\n' "$env" "$CM_ORG" "$repo" "${shape:-unparseable}"
  exit 3
fi

# the required reviewers: one JSON line each {kind: user|team, login|slug, human}
revs="$(printf '%s' "$raw" | jq -c '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]?
    | if (.type == "Team") then {kind: "team", name: (.reviewer.slug // .reviewer.name // "?"), human: false}
      else {kind: "user", name: (.reviewer.login // "?"), human: (((.reviewer.type // "User") != "Bot") and ((.reviewer.login // "") | test("\\[bot\\]$") | not))} end]')"
n="$(printf '%s' "$revs" | jq 'length')"
printf 'environment: %s (%s/%s)\n' "$env" "$CM_ORG" "$repo"
if [ "$n" = 0 ]; then echo "required reviewers: none"
else printf 'required reviewers: yes (%s): %s\n' "$n" "$(printf '%s' "$revs" | jq -r 'map("\(.kind):\(.name)") | join(" ")')"; fi
human="$(printf '%s' "$revs" | jq -r 'if any(.[]; .kind == "user" and .human) then "yes" else "no" end')"
echo "human required reviewer: $human"

# who is the agent
login="$(cm_timeout "$T" gh api user --jq .login 2>/dev/null | head -n 1)"
[[ $login =~ $login_re ]] || login=""
if [ -z "$login" ]; then echo "agent token login: unknown"; else echo "agent token login: $login"; fi
could=no; why="not a required reviewer, not in a required team"; unread=""
if [ "$n" = 0 ]; then
  could=no; why="there is no required reviewer, so nothing here gates a run (see the verdict)"
elif [ -z "$login" ]; then
  could=unknown; why="the token's login could not be read"
else
  if printf '%s' "$revs" | jq -e --arg l "$login" 'any(.[]; .kind == "user" and (.name | ascii_downcase) == ($l | ascii_downcase))' >/dev/null 2>&1; then
    could=yes; why="the token's login is a required reviewer"
  else
    for slug in $(printf '%s' "$revs" | jq -r '.[] | select(.kind == "team") | .name'); do
      [[ $slug =~ ^[A-Za-z0-9._-]+$ ]] || { could=unknown; unread="a required team has an unreadable name"; why="$unread"; continue; }
      if tout="$(cm_timeout "$T" gh api "orgs/$CM_ORG/teams/$slug/memberships/$login" 2>&1)"; then could=yes; why="the token's login is a member of the required team $slug"; break; fi
      # only a clean 404 means not a member; a 403, a timeout or a network error says nothing, so it stays unknown
      printf '%s' "$tout" | grep -Eqi '404|Not Found' || { could=unknown; unread="the membership of team $slug could not be read"; why="$unread"; }
    done
  fi
fi
echo "agent token could approve: $could ($why)"

problems=""
[ "$n" != 0 ] || problems="no required reviewer is set on $env"
if [ "$n" != 0 ] && [ "$human" = no ]; then problems="${problems:+$problems; }no human is a required reviewer"; fi
[ -z "$unread" ] || [ "$could" = yes ] || problems="${problems:+$problems; }$unread"
case "$could" in yes) problems="${problems:+$problems; }the agent's token could approve a run" ;; unknown) problems="${problems:+$problems; }could not rule out that the agent's token can approve" ;; esac
if [ -z "$problems" ]; then echo "verdict: ok"; exit 0; fi
echo "verdict: NOT ok: $problems"
# a membership that could not be read is exit 3, unless the token is known to be able to approve (then it is plainly not ok)
if [ -n "$unread" ] && [ "$could" != yes ]; then exit 3; fi
exit 1
