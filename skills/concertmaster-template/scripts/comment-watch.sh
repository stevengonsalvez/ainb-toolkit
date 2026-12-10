#!/usr/bin/env bash
# comment-watch.sh: the new comments on a pull request or issue that a lane wrote, one line each. The concertmaster's own
# posts are skipped: a comment whose body starts with post.own_prefix (the prefix scripts/cm-post.sh puts on every post)
# is never emitted, so the watcher cannot wake the concertmaster on its own words.
#
#   scripts/comment-watch.sh <repo> <number>      # fetch with gh, print the comments newer than the last run, remember the newest id
#   scripts/comment-watch.sh --stdin              # filter a comment list (the JSON of `gh api .../comments`) from stdin; no state
#
# Output, one line per lane comment, oldest first: `<id> <login> <first line of the body, at most 200 characters>`.
# The newest id seen (own posts included) is kept in $CM_HOME/comment-watch/<repo>-<number>.last, so the next run
# prints only what came after. A first run prints every lane comment. --stdin keeps no state and prints all of them.
#
# An own post needs BOTH: the body starts with post.own_prefix AND the author login is post.own_login (env CM_OWN_LOGIN
# wins; compared ignoring case). A third party who starts a comment with the prefix is therefore still emitted. With no
# own_login configured nothing can be proven to be an own post, so every comment is emitted and one warning says so.
#
# Config: post.own_prefix (default "[cm] "), post.own_login. Env CM_GH_TIMEOUT (a positive whole number of seconds,
# default 60, per gh call).
# Exit: 0 ran (nothing to print is not an error); 1 gh failed or the input was not a comment list; 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

die() { printf 'comment-watch: %s\n' "$1" >&2; exit "${2:-1}"; }
command -v jq >/dev/null 2>&1 || die "missing dependency: jq" 1
prefix="$(cm_cfg .post.own_prefix '[cm] ')"
own="${CM_OWN_LOGIN-$(cm_cfg .post.own_login)}"
own="$(printf '%s' "$own" | tr '[:upper:]' '[:lower:]')"
if [ -z "$own" ]; then cm_warn "comment-watch: post.own_login is not set: no comment can be proven to be an own post, so all are emitted"
elif ! [[ $own =~ ^[a-z0-9][a-z0-9-]*(\[bot\])?$ ]]; then die "post.own_login '$own' is not a GitHub login" 2; fi
TMO="${CM_GH_TIMEOUT:-60}"; [[ $TMO =~ ^[1-9][0-9]*$ ]] || die "CM_GH_TIMEOUT must be a positive whole number of seconds, got '$TMO'" 2

# filter <after-id>: a JSON comment list on stdin; prints the lane comments newer than the id, then "NEWEST <id>"
filter() {
  jq -r --arg p "$prefix" --arg own "$own" --argjson after "$1" '
    (if type == "array" then . else error("not a list") end) as $all
    | ($all | map(select(type == "object" and (.id | type) == "number")) | sort_by(.id)) as $c
    | ($c[] | select(.id > $after)
        | select(((.body // "" | sub("^\\s+"; "")) | startswith($p)) and ($own != "") and (((.user.login // "") | ascii_downcase) == $own) | not)
        | "\(.id) \(.user.login // "unknown") \((.body // "" | (split("\n")[0] // "") | gsub("[[:cntrl:]]"; " ") | .[0:200]))"),
      "NEWEST \(($c | map(.id) | max) // $after)"'
}

case "${1:-}" in
  -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
  --stdin)
    [ $# -eq 1 ] || die "usage: comment-watch.sh --stdin" 2
    out="$(filter 0)" || die "the input is not a comment list" 1
    printf '%s\n' "$out" | grep -v '^NEWEST ' || true
    ;;
  *)
    [ $# -eq 2 ] || die "usage: comment-watch.sh <repo> <number> | --stdin" 2
    repo="$1"; num="$2"
    [[ $repo =~ ^[A-Za-z0-9._-]+$ ]] || die "usage: bad repo name" 2
    [[ $num =~ ^[1-9][0-9]*$ ]] || die "usage: the number is a whole number" 2
    [ -n "$CM_ORG" ] || die "github.org is not set" 2
    if cm_repo_excluded "$repo"; then die "refused: $repo is not one of this project's repos" 2; fi
    command -v gh >/dev/null 2>&1 || die "gh not found" 1
    dir="$CM_HOME/comment-watch"; last="$dir/$repo-$num.last"
    after=0; [ -r "$last" ] && after="$(head -n 1 "$last" 2>/dev/null)"
    [[ $after =~ ^[0-9]+$ ]] || after=0
    err="$(mktemp "${TMPDIR:-/tmp}/cm-comment-watch.XXXXXX")" || die "cannot create a temp file" 1
    trap 'rm -f -- "${err:?}"' EXIT
    raw="$(cm_timeout "$TMO" gh api --paginate "repos/$CM_ORG/$repo/issues/$num/comments?per_page=100" 2>"$err")" \
      || die "gh read of $CM_ORG/$repo#$num failed: $(head -c 200 "$err" | tr '\n' ' ')" 1
    out="$(printf '%s' "$raw" | jq -s 'add // []' | filter "$after")" || die "the reply was not a comment list" 1
    printf '%s\n' "$out" | grep -v '^NEWEST ' || true
    newest="$(printf '%s\n' "$out" | sed -n 's/^NEWEST //p')"
    mkdir -p "$dir" 2>/dev/null && printf '%s\n' "$newest" > "$last" 2>/dev/null || cm_warn "comment-watch: could not keep $last"
    ;;
esac
exit 0
