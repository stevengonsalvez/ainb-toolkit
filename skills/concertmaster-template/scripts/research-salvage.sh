#!/usr/bin/env bash
# shellcheck shell=bash
# research-salvage.sh: copy a lane worktree's research and specs into the private repo plugly-research
# before the worktree is removed. Holds `research_salvage`; sourced by teardown.sh and salv3.sh, or run
# directly:  scripts/research-salvage.sh [--apply] [--repo <url>] [--clone <dir>] <worktree-path>
#
# Streamable to a remote host like salv3.sh (this file needs secret-shape.sh in the same shell):
#   { cat scripts/secret-shape.sh scripts/research-salvage.sh; echo 'research_salvage "$@"'; } \
#     | ssh <host> 'bash -s -- --apply <worktree-path>'
#
# Collects `.agents/research/*.md` (to research/) and `.agents/plans/*-spec.md` (to specs/) of the worktree:
# regular files only, a symlink is skipped. Without --apply it only lists and scans. With --apply:
#   1. every file is scanned (secret-shape.sh); ONE hit blocks the whole copy (exit 3, file names only,
#      never the matched text);
#   2. the clone ($CM_RESEARCH_CLONE, default $CM_HOME/plugly-research) is made or fast-forwarded to origin/main;
#   3. each file lands as <dir>/YYYY-MM-DD_<slug>.md, the date being the file's last commit, else its mtime,
#      else today. A file whose content equals one already filed under that slug is skipped; a clash with
#      different content gets -2, -3, ...;
#   4. one INDEX.md row per new file (newest first): date, title (first `# ` heading), source (lane branch,
#      plus the front matter `source:` or `issue:` link), tags (front matter `tags:`);
#   5. a SIGNED commit, then a push to main. A signing or push failure is a failure: never an unsigned
#      fallback. Anything ahead of origin/main is pushed, so a re-run after a failed push finishes the job.
# Prints one line, never the content of a file:
#   RESEARCH <wt> none                      no research or spec file (nothing cloned, nothing pushed)
#   RESEARCH <wt> ok new=<n> skipped=<n> commit=<sha|none>
#   RESEARCH <wt> would-copy=<n> ...        (no --apply)
#   RESEARCH <wt> BLOCKED secret-shaped: <relative files>
#   RESEARCH <wt> FAILED <what>
# Exit: 0 ok or none, 1 failed, 2 bad usage, 3 blocked by the secret scan.
# Env: CM_HOME (default ~/.concertmaster), CM_RESEARCH_REPO (default the https URL of stevengonsalvez/plugly-research),
#      CM_RESEARCH_CLONE.

_rs_front() { # <file> <key>: a front matter value (first --- block), quotes stripped
  awk -v k="$2" 'NR==1 { if ($0 != "---") exit; next } /^---[[:space:]]*$/ { exit }
    index($0, k ":") == 1 { v = substr($0, length(k) + 2); sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v);
      gsub(/^["\047]|["\047]$/, "", v); print v; exit }' "$1"
}

_rs_cell() { printf '%s' "$1" | tr '\n\r|' '   ' | tr -d '[:cntrl:]' | cut -c 1-200; }   # a safe INDEX table cell

_rs_date() { # <worktree> <rel-file>: last commit date, else mtime date, else today (UTC)
  local d
  d="$(git -C "$1" log -1 --format=%cs -- "$2" 2>/dev/null || true)"
  [ -n "$d" ] || d="$(date -u -r "$1/$2" +%Y-%m-%d 2>/dev/null || true)"
  printf '%s' "${d:-$(date -u +%Y-%m-%d)}"
}

# _rs_secret <file>: 0 when the file looks like it holds a credential. Dashes are read as spaces for the
# long-run rule (a ruler or a kebab-case slug is not a token), as secret-shape.sh documents.
_rs_secret() {
  local t
  t="$(cat -- "$1")"
  secret_shaped_prefix "$t" && return 0
  secret_shaped "$(printf '%s' "$t" | tr '-' ' ')"
}

# _rs_sync <clone>: main onto origin/main, fast-forward, else a signed rebase of our unpushed commits (aborted on conflict)
_rs_sync() {
  git -C "$1" merge -q --ff-only origin/main >/dev/null 2>&1 && return 0
  git -C "$1" rebase -q -S origin/main >/dev/null 2>&1 && return 0
  git -C "$1" rebase --abort >/dev/null 2>&1
  return 1
}

_rs_fail() { printf 'RESEARCH %s FAILED %s\n' "$_RS_WT" "$1"; return 1; }

research_salvage() {
  local apply=0 repo="${CM_RESEARCH_REPO:-https://github.com/stevengonsalvez/plugly-research.git}" clone="" wt
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) apply=1 ;;
      --repo) [ $# -ge 2 ] || { echo "research-salvage: --repo needs a url" >&2; return 2; }; repo="$2"; shift ;;
      --clone) [ $# -ge 2 ] || { echo "research-salvage: --clone needs a dir" >&2; return 2; }; clone="$2"; shift ;;
      -*) echo "research-salvage: unknown flag $1" >&2; return 2 ;;
      *) break ;;
    esac
    shift
  done
  [ $# -eq 1 ] && [ -d "$1" ] || { echo "research-salvage: needs one worktree directory" >&2; return 2; }
  wt="$(cd -- "$1" && pwd)"; _RS_WT="$wt"
  declare -F secret_shaped >/dev/null && declare -F secret_shaped_prefix >/dev/null \
    || { _rs_fail "secret-shape.sh is not loaded: no copy without the secret scan"; return 1; }
  local cmh="${CM_HOME:-$HOME/.concertmaster}"
  [ -n "$clone" ] || clone="${CM_RESEARCH_CLONE:-$cmh/plugly-research}"

  # ---- collect (regular files only: a symlink could point at anything on this host) ----
  local f rel files=() blocked=""
  for f in "$wt"/.agents/research/*.md "$wt"/.agents/plans/*-spec.md; do
    [ -f "$f" ] && [ ! -L "$f" ] && files+=("$f")
  done
  if [ ${#files[@]} -eq 0 ]; then printf 'RESEARCH %s none\n' "$wt"; return 0; fi
  for f in "${files[@]}"; do
    rel="${f#"$wt"/}"
    ! _rs_secret "$f" || blocked="$blocked $rel"
  done
  if [ -n "$blocked" ]; then
    printf 'RESEARCH %s BLOCKED secret-shaped:%s\n' "$wt" "$blocked"
    return 3
  fi
  if [ "$apply" -eq 0 ]; then printf 'RESEARCH %s would-copy=%s (scan clean)\n' "$wt" "${#files[@]}"; return 0; fi

  # ---- clone, fast-forwarded; a lock keeps two teardowns off one clone ----
  local lock="$clone.lock" n=0 rc=0 out
  mkdir -p -- "$(dirname -- "$clone")" || { _rs_fail "cannot create $(dirname -- "$clone")"; return 1; }
  until mkdir -- "$lock" 2>/dev/null; do
    n=$((n + 1)); [ "$n" -lt 60 ] || { _rs_fail "clone locked for 60s ($lock): remove it if no teardown is running"; return 1; }
    sleep 1
  done
  out="$(_rs_locked "$wt" "$repo" "$clone" "${files[@]}")" || rc=$?
  rmdir -- "$lock" 2>/dev/null
  printf '%s\n' "$out"
  return "$rc"
}

# _rs_locked <wt> <repo> <clone> <files...>: the clone work; caller holds the lock. Prints the RESEARCH line.
_rs_locked() {
  local wt="$1" repo="$2" clone="$3" f rel dir slug date dest base cand k same n_new=0 n_skip=0 title src tags branch issue sha
  shift 3
  _RS_WT="$wt"
  if [ ! -d "$clone/.git" ]; then
    git clone -q -- "$repo" "$clone" >/dev/null 2>&1 || { _rs_fail "cannot clone $repo"; return 1; }
  fi
  git -C "$clone" remote get-url origin >/dev/null 2>&1 || { _rs_fail "$clone has no origin"; return 1; }
  [ -z "$(git -C "$clone" status --porcelain 2>/dev/null)" ] || { _rs_fail "clone $clone has uncommitted changes: clean it by hand"; return 1; }
  git -C "$clone" fetch -q origin main >/dev/null 2>&1 || { _rs_fail "cannot fetch origin main"; return 1; }
  git -C "$clone" checkout -q main >/dev/null 2>&1 || git -C "$clone" checkout -q -b main origin/main >/dev/null 2>&1 \
    || { _rs_fail "cannot check out main in $clone"; return 1; }
  _rs_sync "$clone" || { _rs_fail "clone main cannot be brought onto origin/main (conflict): fix $clone by hand"; return 1; }
  [ -f "$clone/INDEX.md" ] || { _rs_fail "no INDEX.md in $clone"; return 1; }
  branch="$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"; [ -n "$branch" ] && [ "$branch" != HEAD ] || branch="detached-$(basename -- "$wt")"
  local rows=""
  for f in "$@"; do
    rel="${f#"$wt"/}"
    case "$rel" in .agents/research/*) dir=research ;; *) dir=specs ;; esac
    base="$(basename -- "$f" .md)"
    slug="$(printf '%s' "$base" | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}[_-]+//' | tr -c 'A-Za-z0-9._\n-' '-' | sed -E 's/^[-.]+//; s/-+$//')"
    [ -n "$slug" ] || slug=untitled
    mkdir -p -- "$clone/$dir"
    same=""
    for cand in "$clone/$dir"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_"$slug".md "$clone/$dir"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_"$slug"-[0-9].md; do
      [ -f "$cand" ] && cmp -s -- "$f" "$cand" && { same="$cand"; break; }
    done
    if [ -n "$same" ]; then n_skip=$((n_skip + 1)); continue; fi
    date="$(_rs_date "$wt" "$rel")"
    dest="$clone/$dir/${date}_$slug.md"; k=2
    while [ -e "$dest" ]; do dest="$clone/$dir/${date}_$slug-$k.md"; k=$((k + 1)); done
    cp -- "$f" "$dest" || { _rs_fail "cannot copy $rel"; return 1; }
    title="$(grep -m1 '^# ' "$f" | sed 's/^# *//')"; [ -n "$title" ] || title="$(_rs_front "$f" title)"; [ -n "$title" ] || title="$slug"
    issue="$(_rs_front "$f" source)"; [ -n "$issue" ] || issue="$(_rs_front "$f" issue)"
    src="branch $branch${issue:+ ($issue)}"
    tags="$(_rs_front "$f" tags | tr -d '[]')"
    rows="$(printf '| %s | [%s](%s/%s) | %s | %s |\n%s' "$date" "$(_rs_cell "$title")" "$dir" "$(basename -- "$dest")" "$(_rs_cell "$src")" "$(_rs_cell "$tags")" "$rows")"
    n_new=$((n_new + 1))
  done
  if [ "$n_new" -gt 0 ]; then
    # new rows go right under the header separator (newest first); the rows are kept in file order
    RS_ROWS="$rows" awk 'BEGIN { done = 0 } { print } !done && /^\|[-| ]+\|[[:space:]]*$/ { print ENVIRON["RS_ROWS"]; done = 1 }
      END { if (!done) exit 3 }' "$clone/INDEX.md" > "$clone/INDEX.md.new" && mv -- "$clone/INDEX.md.new" "$clone/INDEX.md" \
      || { rm -f -- "$clone/INDEX.md.new"; git -C "$clone" reset -q --hard HEAD; git -C "$clone" clean -fdq; _rs_fail "INDEX.md has no table to add rows to"; return 1; }
    git -C "$clone" add -A -- research specs INDEX.md || { _rs_fail "git add failed"; return 1; }
    if ! git -C "$clone" commit -q -S -m "docs(research): salvage $n_new file(s) from lane $branch" >/dev/null 2>&1; then
      git -C "$clone" reset -q --hard HEAD; git -C "$clone" clean -fdq
      _rs_fail "signed commit failed (no unsigned fallback; is the signing key available on this host?)"; return 1
    fi
  fi
  # push whatever is ahead of origin/main: a re-run after a failed push finishes it even with nothing new
  if [ "$(git -C "$clone" rev-list --count origin/main..HEAD 2>/dev/null || echo 1)" != 0 ]; then
    if ! git -C "$clone" push -q origin HEAD:main >/dev/null 2>&1; then
      git -C "$clone" fetch -q origin main >/dev/null 2>&1 && _rs_sync "$clone" && git -C "$clone" push -q origin HEAD:main >/dev/null 2>&1 \
        || { _rs_fail "push to origin main failed (commit kept in $clone, a re-run pushes it)"; return 1; }
    fi
  fi
  sha="$(git -C "$clone" rev-parse --short HEAD 2>/dev/null || echo none)"
  [ "$n_new" -gt 0 ] || sha=none
  printf 'RESEARCH %s ok new=%s skipped=%s commit=%s\n' "$wt" "$n_new" "$n_skip" "$sha"
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  set -uo pipefail
  HERE="$(cd "$(dirname "$0")" && pwd)"
  # shellcheck source=secret-shape.sh
  . "$HERE/secret-shape.sh" || exit 2
  research_salvage "$@"
fi
