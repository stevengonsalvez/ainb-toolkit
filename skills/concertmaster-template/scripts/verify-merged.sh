#!/usr/bin/env bash
# verify-merged.sh <pr>: prove the PR landed on origin's default branch.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
PR="${1:?usage: verify-merged.sh <pr>}"
SLUG="$CM_ORG/$CM_REPO"
SHA="$(gh pr view "$PR" -R "$SLUG" --json state,mergeCommit --jq 'select(.state == "MERGED") | .mergeCommit.oid')"
[ -n "$SHA" ] || { echo "NOT_MERGED #$PR"; exit 1; }
BR="$(gh repo view "$SLUG" --json defaultBranchRef --jq .defaultBranchRef.name)"
if gh api "repos/$SLUG/compare/$SHA...$BR" --jq '.status' | grep -qE '^(identical|ahead)$'; then
  echo "MERGED #$PR ${SHA:0:12} on $BR"
else
  echo "NOT_ON_$BR #$PR ${SHA:0:12}"; exit 1
fi
