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
# The clone must be DEDICATED to this script: it checks out main and pushes everything ahead of origin/main.
# Files are copied to a private staging dir first and the scan, the dedupe and the filing all read that copy, so a
# file an agent rewrites after the scan is never filed unscanned.
# Env: CM_HOME (default ~/.concertmaster), CM_RESEARCH_REPO (default the https URL of stevengonsalvez/plugly-research),
#      CM_RESEARCH_CLONE.

_rs_front() { # <file> <key>: a front matter value (first --- block), quotes stripped
  awk -v k="$2" 'NR==1 { if ($0 != "---") exit; next } /^---[[:space:]]*$/ { exit }
    index($0, k ":") == 1 { v = substr($0, length(k) + 2); sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v);
      gsub(/^["\047]|["\047]$/, "", v); print v; exit }' "$1"
}

# a safe INDEX table cell (cut by characters). A control character becomes a space and is never deleted: deleting one could join
# two harmless words into a credential phrase that the scan of the note never saw.
_rs_cell() { local t; t="$(printf '%s' "$1" | tr '[:cntrl:]' ' ' | tr '|' ' ')"; printf '%s' "${t:0:200}"; }

# the raw INDEX cells of a note, shared by the scan and the filing so both read the same text
_rs_title_raw() { local t; t="$(_rs_title "$1")"; [ -n "$t" ] || t="$(_rs_front "$1" title)"; printf '%s' "$t"; }
_rs_src_raw() { local i; i="$(_rs_front "$1" source)"; [ -n "$i" ] || i="$(_rs_front "$1" issue)"; printf 'branch %s%s' "$2" "${i:+ ($i)}"; }
_rs_tags_raw() { _rs_front "$1" tags | tr -d '[]'; }
_rs_render() { _rs_md "$(_rs_cell "$1")"; }

# _rs_md <text>: a table cell safe to place in markdown: backslashes first, then link, image, html and code characters
_rs_md() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/[][<>`]/\\&/g'; }

_rs_date() { # <worktree> <rel-file>: last commit date, else mtime date (GNU or BSD stat), else today (UTC)
  local d t
  d="$(git -C "$1" log -1 --date=short --format=%cd -- "$2" 2>/dev/null || true)"
  if [ -z "$d" ]; then
    t="$(stat -c %Y "$1/$2" 2>/dev/null || stat -f %m "$1/$2" 2>/dev/null || true)"
    [ -z "$t" ] || d="$(date -u -d "@$t" +%Y-%m-%d 2>/dev/null || date -u -r "$t" +%Y-%m-%d 2>/dev/null || true)"
  fi
  printf '%s' "${d:-$(date -u +%Y-%m-%d)}"
}

# _rs_blank_kebab <text>: each all-lowercase dashed run (a kebab-case slug, a ruler) is blanked, so the long-run rule does not
# fire on it. A mixed-case token with a dash inside is NOT blanked (cutting it at the dash would hide it): repeat for adjacent runs.
_rs_blank_kebab() {
  local t prev
  t="$1"
  while :; do
    prev="$t"
    t="$(printf '%s' "$t" | sed -E 's/(^|[^A-Za-z0-9_-])([a-z0-9_]*-+)+[a-z0-9_]*([^A-Za-z0-9_-]|$)/\1 \3/g')" || return 1   # failed sed: caller reads it as a hit
    [ "$t" != "$prev" ] || break
  done
  printf '%s' "$t"
}

# _rs_secret <file>: 0 when the file looks like it holds a credential: the prefix and phrase shapes on the raw text, the
# long-run rule on the text with lowercase kebab runs blanked.
# shortcut: an all-lowercase dashed token of 40+ characters passes as a slug; upgrade to a word-list check if one ever shows up.
# A file that cannot be read counts as a hit (never as clean).
_rs_secret() {
  local t k rc
  # bash drops NUL bytes when it loads a file into a variable, so text split by a NUL would scan as clean while the original
  # bytes are filed: a note holding a NUL (or one that cannot be read) is a hit
  tr -d '\000' < "$1" 2>/dev/null | cmp -s -- - "$1"
  rc=("${PIPESTATUS[@]}")
  { [ "${rc[0]:-1}" -eq 0 ] && [ "${rc[1]:-1}" -eq 0 ]; } || return 0
  t="$(cat -- "$1")" || return 0
  secret_shaped_prefix "$t" && return 0
  k="$(_rs_blank_kebab "$t")" || return 0
  secret_shaped "$k"
}

# _rs_secret_text <text>: the same predicate on a short string (a file name, a branch)
_rs_secret_text() {
  local k
  secret_shaped_prefix "$1" && return 0
  k="$(_rs_blank_kebab "$1")" || return 0
  secret_shaped "$k"
}

# _rs_unlock <lock>: remove the lock only while it is still ours (owner = this run's pid and host), so a successor's lock
# is never deleted by a late cleanup
_rs_unlock() {
  local o h; o="$(cat -- "$1/owner" 2>/dev/null | awk '{ print $1 " " $2 }')"; h="$(hostname 2>/dev/null || echo host)"
  { [ "$o" = "$$ $h" ] || [ "$o" = "${BASHPID:-$$} $h" ]; } && rm -rf -- "${1:?}"
  return 0
}

# _rs_sync <clone>: main onto origin/main: a fast-forward keeps our unpushed commits, else the clone is reset to origin/main.
# Never a rebase: two hosts that each add an INDEX row in the same hunk conflict for ever. Run only after _rs_ours_ahead, so
# what is dropped is this script's own unpushed commit; the worktree behind it was kept (its run FAILED), so a later run files it again.
_rs_sync() {
  git -C "$1" merge -q --ff-only origin/main >/dev/null 2>&1 && return 0
  git -C "$1" reset -q --hard origin/main >/dev/null 2>&1
}

_rs_fail() { printf 'RESEARCH %s FAILED %s\n' "$_RS_WT" "$1"; return 1; }

# _rs_title <file>: the first `# ` heading outside the front matter and outside a code fence
_rs_title() {
  awk 'NR == 1 && $0 == "---" { fm = 1; next } fm { if ($0 ~ /^---[[:space:]]*$/) fm = 0; next }
    /^(```|~~~)/ { fence = !fence; next } !fence && /^# / { sub(/^# */, ""); print; exit }' "$1"
}

# _rs_ours_ahead <clone>: 0 when every commit ahead of origin/main is this script's own: a gpgsig HEADER (not a body line) and
# our subject. Checked BEFORE any rebase, so a foreign commit is never re-signed into looking like ours.
_rs_ours_ahead() {
  local c list
  list="$(git -C "$1" rev-list origin/main..HEAD 2>/dev/null)" || return 1   # a failed listing is not "no commits ahead"
  for c in $list; do
    git -C "$1" cat-file commit "$c" | sed '/^$/q' | grep -q '^gpgsig' || return 1
    git -C "$1" log -1 --format=%s "$c" | grep -q '^docs(research): salvage ' || return 1
  done
  return 0
}

# _rs_blob_same <clone> <rev:path | :path> <file>: 0 only when the blob exists, reads cleanly and equals the file byte for byte.
# Both pipe stages are read from PIPESTATUS (the streamed teardown form has no pipefail), so a missing blob never matches an empty file.
_rs_blob_same() {
  local rc
  git -C "$1" cat-file -e "$2" 2>/dev/null || return 1
  git -C "$1" show "$2" 2>/dev/null | cmp -s -- - "$3"
  rc=("${PIPESTATUS[@]}")
  [ "${rc[0]}" -eq 0 ] && [ "${rc[1]}" -eq 0 ]
}

# _rs_out_scan <clone>: 0 only when everything about to be pushed is clean: the file names, the added lines (the INDEX rows as
# written, the notes) and the commit messages of every commit ahead of origin/main. The scans before this one read the notes
# and the cells BEFORE they were turned into file names and rows; this one reads what actually leaves the host, and it also
# covers an unpushed commit left behind by an earlier run. Any failed read is a hit.
_rs_out_scan() {
  local names raw added idx idx_rows idx_other msgs rr
  # file names: only the leading date prefix this script adds (2026-12-04_) is cut, so a 31 character mixed-case name keeps the
  # length the dry run scanned; no other part of a name is touched
  names="$(git -C "$1" log -m --name-only --format= --no-ext-diff origin/main..HEAD 2>/dev/null)" || return 2
  names="$(printf '%s' "$names" | sed -E 's#(^|/)[0-9]{4}-[0-9]{2}-[0-9]{2}_#\1#')" || return 2
  # the content of every commit's own patch, not the net diff (a row one commit adds and a later one removes is still pushed),
  # read as text even where git calls the file binary, with the diff's own `+` marker taken off: the scanner must see the lines as
  # the file holds them (`+Rotation` after `Password:` is not a value), and the `diff`/`---`/`+++` header lines are not content
  raw="$(git -C "$1" log -m -p -U0 --text --no-color --no-ext-diff --no-textconv --format= origin/main..HEAD -- . ':(exclude)INDEX.md' 2>/dev/null)" || return 2
  added="$(printf '%s' "$raw" | _rs_added)" || return 2
  idx="$(git -C "$1" log -m -p -U0 --text --no-color --no-ext-diff --no-textconv --format= origin/main..HEAD -- INDEX.md 2>/dev/null)" || return 2
  idx="$(printf '%s' "$idx" | _rs_added)" || return 2
  idx_rows="$(printf '%s' "$idx" | sed -n '/^| /p')" || return 2
  idx_other="$(printf '%s' "$idx" | sed '/^| /d')" || return 2
  msgs="$(git -C "$1" log --format=%B origin/main..HEAD 2>/dev/null)" || return 2
  _rs_secret_text "$names" && return 1
  _rs_secret_text "$added" && return 1
  _rs_secret_text "$idx_other" && return 1
  _rs_secret_text "$msgs" && return 1
  _rs_rows_hit "$idx_rows"; rr=$?
  [ "$rr" -ne 0 ] || return 1   # a credential shape in a row
  [ "$rr" -eq 1 ] || return 2   # a scanner failure is not a hit: the pending commits are kept
  return 0
}

# _rs_added: stdin is `git log -p -U0` output; prints the ADDED content only, by position (the header lines between `diff --git` and
# the first `@@` are skipped, so an added line that itself starts with `++ ` is kept), without the diff's `+` marker. Every file and
# every hunk is separated by a `@@` line (a character the kebab blanking leaves alone), so the last words of one note can never combine with the first words of the next into a
# phrase such as `Password:` then a value.
_rs_added() {
  awk '/^diff --git /{h=1; print "@@"; next} h && /^@@/{h=0; print "@@"; next} h{next} /^@@/{print "@@"; next} /^\+/{print substr($0,2)}'
}

# _rs_rows_hit <added INDEX rows>: 0 when a row holds a credential shape in one of its cells, 1 when clean, 2 when the scan itself
# failed. Each cell is read on its own, with the link target (research/<name>.md, scanned as a file name already) cut off and the
# markdown glue ( [ ] ( ) | \ ) read as spaces: the glue sticks to the words the phrase rules look at, and a link target must not
# become the "value" that follows a heading such as `Password:`. Split with parameter expansion only (no here-string, no temp file).
_rs_rows_hit() {
  local rest="$1" line cells cell u
  while [ -n "$rest" ]; do
    case "$rest" in *$'\n'*) line="${rest%%$'\n'*}"; rest="${rest#*$'\n'}" ;; *) line="$rest"; rest="" ;; esac
    case "$line" in '| '*) ;; *) continue ;; esac
    cells="${line#| }"
    while [ -n "$cells" ]; do
      case "$cells" in *' | '*) cell="${cells%%' | '*}"; cells="${cells#*' | '}" ;; *) cell="$cells"; cells="" ;; esac
      u="$(printf '%s' "$cell" | sed -E 's#\]\((research|specs)/[^)]*\)#]#g; s/[][()|\\]/ /g')" || return 2
      if _rs_secret_text "$u"; then return 0; fi
    done
  done
  return 1
}

# _rs_url_bad <url>: 0 when a url carries a credential: userinfo (http(s) with any, or user:password@ in any scheme; ssh://git@host
# carries no secret) or a query string or fragment
_rs_url_bad() { case "$1" in http://*@*|https://*@*|*://*:*@*|*\?*|*\#*) return 0 ;; esac; return 1; }

# _rs_fetch <clone>: refresh origin/main whatever the clone's own fetch mapping says
_rs_fetch() { git -C "$1" fetch -q origin "+refs/heads/main:refs/remotes/origin/main" >/dev/null 2>&1; }

# _rs_count_notes <worktree>: how many eligible notes (regular, non-symlink) the worktree holds right now
_rs_count_notes() {
  local f c=0
  for f in "$1"/.agents/research/*.md "$1"/.agents/plans/*-spec.md; do { [ -f "$f" ] && [ ! -L "$f" ]; } && c=$((c + 1)); done
  printf '%s' "$c"
}

_rs_reset() { git -C "$1" reset -q --hard HEAD >/dev/null 2>&1; git -C "$1" clean -fdq >/dev/null 2>&1; }   # only ever the dedicated clone

research_salvage() {
  local stage rc
  stage="$(mktemp -d "${TMPDIR:-/tmp}/cm-research.XXXXXX")" || { echo "research-salvage: cannot create a staging dir" >&2; return 1; }
  _rs_main "$stage" "$@"; rc=$?
  rm -rf -- "${stage:?}"
  return "$rc"
}

_rs_main() {
  local stage="$1" apply=0 repo="${CM_RESEARCH_REPO:-https://github.com/stevengonsalvez/plugly-research.git}" clone="" wt eff
  shift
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
  # the path rides on every result line: a secret-shaped directory name is never printed
  if declare -F secret_shaped >/dev/null && _rs_secret_text "$wt"; then _RS_WT="(redacted-path)"; fi
  declare -F secret_shaped >/dev/null && declare -F secret_shaped_prefix >/dev/null \
    || { _rs_fail "secret-shape.sh is not loaded: no copy without the secret scan"; return 1; }
  # a credential in the url would sit in process arguments (ssh command line, git clone): refuse it, never print it
  # (http(s) with any userinfo, or user:password@ in any scheme; ssh://git@host carries no secret and is fine)
  if _rs_url_bad "$repo"; then _rs_fail "the archive repo url carries a credential (userinfo or a query string): use ssh or a git credential helper instead"; return 1; fi
  local cmh="${CM_HOME:-$HOME/.concertmaster}"
  [ -n "$clone" ] || clone="${CM_RESEARCH_CLONE:-$cmh/plugly-research}"

  # ---- collect into the staging dir: regular files only, and never through a symlinked .agents, research or plans dir ----
  local f rel files=() blocked="" d
  # a symlinked source dir is never followed, and never silently dropped either: it fails the salvage (the worktree stays)
  for d in .agents .agents/research .agents/plans; do
    [ ! -L "$wt/$d" ] || { _rs_fail "$d is a symlink: not followed. Replace it with a real directory, or skip the filing on purpose"; return 1; }
    # a directory that cannot be listed would read as "no files" (the glob stays literal): fail instead
    [ ! -d "$wt/$d" ] || { [ -r "$wt/$d" ] && [ -x "$wt/$d" ]; } || { _rs_fail "$d cannot be read: fix its permissions, or skip the filing on purpose"; return 1; }
  done
  local nstage=0
  for f in "$wt"/.agents/research/*.md "$wt"/.agents/plans/*-spec.md; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    rel="${f#"$wt"/}"; nstage=$((nstage + 1))
    mkdir -p -- "$stage/$(dirname -- "$rel")" 2>/dev/null && cp -- "$f" "$stage/$rel" 2>/dev/null || { _rs_fail "cannot stage note number $nstage (a file name is not printed before it is scanned)"; return 1; }
    files+=("$stage/$rel")
  done
  if [ ${#files[@]} -eq 0 ]; then
    # "none" is only true if a second listing agrees: a note written since the first glob must not slip past an empty list
    [ "$(_rs_count_notes "$wt")" -eq 0 ] || { _rs_fail "a note appeared while the first listing was read: re-run so every note is filed"; return 1; }
    printf 'RESEARCH %s none\n' "$_RS_WT"; return 0
  fi
  # the scan reads the staged copy, and so does the filing below: a file rewritten after this point is not filed
  local i=0 br
  for f in "${files[@]}"; do
    i=$((i + 1))
    if _rs_secret_text "$(basename -- "$f")"; then blocked="$blocked (file name of file $i)"   # never print a secret-shaped name
    elif _rs_secret "$f"; then blocked="$blocked ${f#"$stage"/}"; fi
  done
  br="$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"; [ -n "$br" ] && [ "$br" != HEAD ] || br="detached-$(basename -- "$wt")"
  ! _rs_secret_text "$br" || blocked="$blocked (branch name)"
  # the INDEX cells as they will be written (control characters, truncation and escaping applied): a credential phrase can appear
  # only after rendering. The file's own name is not printed, a number is.
  i=0
  for f in "${files[@]}"; do
    i=$((i + 1))
    for d in "$(_rs_title_raw "$f")" "$(_rs_src_raw "$f" "$br")" "$(_rs_tags_raw "$f")"; do
      [ -z "$d" ] || ! _rs_secret_text "$(_rs_render "$d")" || { blocked="$blocked (index cell of file $i)"; break; }
    done
  done
  if [ -n "$blocked" ]; then
    printf 'RESEARCH %s BLOCKED secret-shaped:%s\n' "$_RS_WT" "$blocked"
    return 3
  fi
  # a token-shaped url (a vendor prefix in the path, say) would ride in git's argument list: refuse it as well, never print it
  if _rs_secret_text "$repo"; then _rs_fail "the archive repo url carries a credential: use ssh or a git credential helper instead"; return 1; fi
  # the url as git will really use it, after the host's url.<base>.insteadOf rules (no network): checked BEFORE a clone or fetch
  eff="$(git ls-remote --get-url "$repo" 2>/dev/null)"
  if [ -z "$eff" ] || _rs_url_bad "$eff" || _rs_secret_text "$eff"; then _rs_fail "the archive repo url, after the host's url rewrite rules, carries a credential or cannot be resolved: use ssh or a git credential helper instead"; return 1; fi
  if [ "$apply" -eq 0 ]; then printf 'RESEARCH %s would-copy=%s (scan clean)\n' "$_RS_WT" "${#files[@]}"; return 0; fi

  # ---- clone, fast-forwarded; a lock keeps two teardowns off one clone ----
  local lock="$clone.lock" n=0 rc=0 out own host
  host="$(hostname 2>/dev/null || echo host)"
  mkdir -p -- "$(dirname -- "$clone")" || { _rs_fail "cannot create $(dirname -- "$clone")"; return 1; }
  until mkdir -- "$lock" 2>/dev/null; do
    # a lock whose owner (pid and host written below) is a dead process on this host is stale: take it over
    own="$(cat -- "$lock/owner" 2>/dev/null || true)"
    # only an owner marked "exact" can be judged dead: the bash 3.2 owner is the outer shell, which can die while its worker lives
    if [ -n "$own" ] && [ "${own##* }" = exact ] && [ "$(printf '%s' "$own" | awk '{ print $2 }')" = "$host" ] && ! kill -0 "${own%% *}" 2>/dev/null; then
      # one taker at a time, and the owner is read AGAIN under the taker lock: a lock another run made fresh meanwhile is left alone
      if mkdir -- "$lock.takeover" 2>/dev/null; then
        [ "$(cat -- "$lock/owner" 2>/dev/null)" != "$own" ] || rm -rf -- "${lock:?}"
        rmdir -- "$lock.takeover" 2>/dev/null
        continue
      fi
    fi
    n=$((n + 1)); [ "$n" -lt 60 ] || { _rs_fail "clone locked for 60s ($lock, owner ${own:-unknown}): if no salvage is running, remove $lock and $lock.takeover"; return 1; }
    sleep 1
  done
  # a lock whose owner file cannot be written could never be recognised as ours or as stale: free it and fail
  printf '%s %s\n' "$$" "$host" > "$lock/owner" || { rm -rf -- "${lock:?}"; _rs_fail "cannot write the lock owner file in $lock"; return 1; }
  out="$(_rs_locked "$wt" "$repo" "$clone" "$stage" "$br" "${files[@]}")" || rc=$?
  _rs_unlock "$lock"
  if [ "$rc" -eq 0 ]; then   # a note saved again while we filed: what reached origin is the older bytes, so say so (the worktree stays)
    for f in "${files[@]}"; do
      cmp -s -- "$f" "$wt/${f#"$stage"/}" 2>/dev/null || { _rs_fail "a note changed while it was being filed: re-run so the latest bytes are filed"; return 1; }
    done
    # and no eligible note appeared meanwhile (an empty first listing included)
    [ "$(_rs_count_notes "$wt")" -eq "${#files[@]}" ] || { _rs_fail "a note appeared or vanished while filing: re-run so every note is filed"; return 1; }
  fi
  printf '%s\n' "$out"
  return "$rc"
}

# _rs_attempt: one filing pass; shares _rs_locked's variables (bash dynamic scope). 0 done, 1 failed (reported), 10 origin moved
_rs_attempt() {
  n_new=0; n_skip=0; want=(); wsrc=(); newp=(); pushed=0; rows=""; i=0
  _rs_ours_ahead "$clone" || { _rs_fail "clone has a commit ahead of origin/main that this script did not make: use a dedicated clone"; return 1; }
  _rs_sync "$clone" || { _rs_fail "clone main cannot be brought onto origin/main: fix $clone by hand"; return 1; }
  [ -f "$clone/INDEX.md" ] || { _rs_fail "no INDEX.md in $clone"; return 1; }
  for f in "$@"; do
    rel="${f#"$stage"/}"
    case "$rel" in .agents/research/*) dir=research ;; *) dir=specs ;; esac
    base="$(basename -- "$f" .md)"
    slug="$(printf '%s' "$base" | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}[_-]+//' | tr -c 'A-Za-z0-9._-' '-' | sed -E 's/^[-.]+//; s/-+$//')"
    slug="$(printf '%s' "${slug:0:100}" | sed -E 's/[-.]+$//')"   # a name must fit an INDEX cell whole
    [ -n "$slug" ] || slug=untitled
    # the generated name (a '+' or a space in the original became '-') is scanned before it reaches a path, a git argument or a row
    if _rs_secret_text "$slug"; then _rs_reset "$clone"; _rs_fail "a generated file name looks like a credential (the original name did not): rename the note"; return 1; fi
    mkdir -p -- "$clone/$dir"
    same=""
    for cand in "$clone/$dir"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_"$slug".md "$clone/$dir"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_"$slug"-[0-9]*.md; do
      [ -f "$cand" ] || continue
      # compared with what HEAD holds, not with a file on disk: an ignored or unstaged copy proves nothing was filed
      _rs_blob_same "$clone" "HEAD:${cand#"$clone"/}" "$f" && { same="$cand"; break; }
    done
    if [ -n "$same" ]; then n_skip=$((n_skip + 1)); want+=("${same#"$clone"/}"); wsrc+=("$f"); continue; fi
    date="$(_rs_date "$wt" "$rel")"
    dest="$clone/$dir/${date}_$slug.md"; k=2
    while [ -e "$dest" ]; do dest="$clone/$dir/${date}_$slug-$k.md"; k=$((k + 1)); done
    cp -- "$f" "$dest" || { _rs_reset "$clone"; _rs_fail "cannot copy $rel"; return 1; }
    want+=("${dest#"$clone"/}"); wsrc+=("$f"); newp+=("${dest#"$clone"/}")
    title="$(_rs_title_raw "$f")"; [ -n "$title" ] || title="$slug"
    src="$(_rs_src_raw "$f" "$branch")"
    tags="$(_rs_tags_raw "$f")"
    # truncate first, then escape: a cut can never leave a dangling backslash; source and tags are escaped like the title
    rows="$(printf '| %s | [%s](%s/%s) | %s | %s |\n%s' "$date" "$(_rs_md "$(_rs_cell "$title")")" "$dir" "$(_rs_cell "$(basename -- "$dest")")" "$(_rs_md "$(_rs_cell "$src")")" "$(_rs_md "$(_rs_cell "$tags")")" "$rows")"
    n_new=$((n_new + 1))
  done
  if [ "$n_new" -gt 0 ]; then
    # new rows go right under the header separator, above the older rows (the rows of one run come out in reverse file order)
    RS_ROWS="$rows" awk 'BEGIN { done = 0 } { print } !done && /^\|[-| ]+\|[[:space:]]*$/ { print ENVIRON["RS_ROWS"]; done = 1 }
      END { if (!done) exit 3 }' "$clone/INDEX.md" > "$clone/INDEX.md.new" && mv -- "$clone/INDEX.md.new" "$clone/INDEX.md" \
      || { rm -f -- "$clone/INDEX.md.new"; _rs_reset "$clone"; _rs_fail "INDEX.md has no table to add rows to"; return 1; }
    # stage exactly the scanned notes and the INDEX, nothing else that happens to sit in the clone
    git -C "$clone" add -- INDEX.md "${newp[@]}" || { _rs_reset "$clone"; _rs_fail "git add failed"; return 1; }
    # every new note must be in the index: an ignore rule can leave the INDEX update staged alone
    # and the staged blob must be the staged bytes: an attributes rule that rewrites them fails BEFORE anything is committed
    i=0
    for c in "${want[@]}"; do
      _rs_blob_same "$clone" ":$c" "${wsrc[$i]}" || { _rs_reset "$clone"; _rs_fail "$c did not stage as the staged note (ignored by the clone's rules, or its bytes differ)"; return 1; }
      i=$((i + 1))
    done
    i=0
    if ! git -C "$clone" commit -q -S -m "docs(research): salvage $n_new file(s) from lane $branch" >/dev/null 2>&1; then
      _rs_reset "$clone"
      _rs_fail "signed commit failed (no unsigned fallback; is the signing key available on this host?)"; return 1
    fi
  fi
  # push whatever is ahead of origin/main: a re-run after a failed push finishes it even with nothing new
  if [ "$(git -C "$clone" rev-list --count origin/main..HEAD 2>/dev/null || echo 1)" != 0 ]; then
    # what leaves the host is scanned as written; a failing commit is this script's own (checked above) and is dropped, so it
    # cannot block every later run. The worktree keeps its notes.
    _rs_out_scan "$clone"; osr=$?
    if [ "$osr" -eq 1 ]; then
      git -C "$clone" reset -q --hard origin/main >/dev/null 2>&1
      _rs_fail "what would be pushed (a file name, an INDEX row, a note or a commit message) looks like a credential: nothing was pushed and the unpushed commit was dropped; fix the notes and re-run"; return 1
    elif [ "$osr" -ne 0 ]; then
      _rs_fail "cannot read what would be pushed from $clone: nothing was pushed (the commit is kept, a re-run tries again)"; return 1
    fi
    if ! git -C "$clone" push -q origin HEAD:main >/dev/null 2>&1; then
      before="$(git -C "$clone" rev-parse origin/main 2>/dev/null)"
      _rs_fetch "$clone" || { _rs_fail "push to origin main failed (commit kept in $clone, a re-run pushes it)"; return 1; }
      # origin moved while we worked (another host filed): file again on top of it; otherwise the push itself was refused
      [ "$(git -C "$clone" rev-parse origin/main 2>/dev/null)" != "$before" ] && return 10
      _rs_fail "push to origin main failed (commit kept in $clone, a re-run pushes it)"; return 1
    fi
    pushed=1
  fi
  return 0
}

# _rs_locked <wt> <repo> <clone> <stage> <branch> <staged-files...>: the clone work, run in a subshell by the caller, which holds the
# lock; the trap here frees the lock when that subshell is killed. Prints the RESEARCH line.
_rs_locked() {
  local c wt="$1" repo="$2" clone="$3" stage="$4" branch="$5" f rel dir slug date dest base cand k same n_new=0 n_skip=0 title src tags sha pushed=0 want=() wsrc=() newp=() i=0 st rows="" before pu osr
  shift 5
  _RS_LOCK="$clone.lock"
  trap '_rs_unlock "$_RS_LOCK"' EXIT
  _RS_CLONE="$clone"
  # until the clone is proven ours and clean, a signal only frees the lock: a reset here would wipe a stranger's or the user's changes
  trap '_rs_unlock "$_RS_LOCK"; exit 143' HUP INT TERM
  export GIT_NO_REPLACE_OBJECTS=1   # verification reads real objects, never a replacement ref
  export GIT_TERMINAL_PROMPT=0   # a credential prompt must fail, not hang a teardown
  # the owner is this subshell's own pid (bash 4+): killing only the outer shell leaves a live owner, not a stealable lock
  # a third word "exact" says the pid is this working subshell's own (bash 4+); without it a takeover is never automatic
  printf '%s %s%s\n' "${BASHPID:-$$}" "$(hostname 2>/dev/null || echo host)" "${BASHPID:+ exact}" > "$clone.lock/owner" \
    || { rm -rf -- "${clone:?}.lock"; _rs_fail "cannot write the lock owner file"; return 1; }
  if [ ! -d "$clone/.git" ]; then
    git clone -q -- "$repo" "$clone" >/dev/null 2>&1 || { _rs_fail "cannot clone the archive repo (url not shown: it may carry a credential)"; return 1; }
  fi
  # the raw config, not `remote get-url`: a host-wide url.<base>.insteadOf rule rewrites the latter and would never match
  [ "$(git -C "$clone" config --get-all remote.origin.url 2>/dev/null)" = "$repo" ] && [ -z "$(git -C "$clone" config --get-all remote.origin.pushurl 2>/dev/null)" ] \
    || { _rs_fail "$clone is not a clone of the configured archive repo (its fetch or push url differs): use a dedicated clone"; return 1; }
  # a host-wide url.<base>.pushInsteadOf rule would send the push to another repo: the push url must be the fetch url
  pu="$(git -C "$clone" remote get-url --push origin 2>/dev/null)"
  [ -n "$pu" ] && [ "$pu" = "$(git -C "$clone" remote get-url origin 2>/dev/null)" ] \
    || { _rs_fail "a pushInsteadOf rule (or an unreadable remote) would send the push elsewhere than the archive repo: remove the rule, or skip the filing on purpose"; return 1; }
  if _rs_url_bad "$pu" || _rs_secret_text "$pu"; then _rs_fail "the effective push url (after url rewrite rules) carries a credential: use ssh or a git credential helper instead"; return 1; fi
  git -C "$clone" config core.autocrlf false   # filed bytes are the staged bytes, whatever the host's git config says
  st="$(git -C "$clone" status --porcelain --untracked-files=all 2>/dev/null)" || { _rs_fail "cannot read the status of $clone"; return 1; }
  [ -z "$st" ] || { _rs_fail "clone $clone has uncommitted changes: clean it by hand"; return 1; }
  # from here every uncommitted change in the clone is this run's own: on a signal (a timeout while a signing prompt hangs) drop
  # them, keep any finished commit, free the lock
  trap '_rs_reset "$_RS_CLONE"; _rs_unlock "$_RS_LOCK"; exit 143' HUP INT TERM
  _rs_fetch "$clone" || { _rs_fail "cannot fetch origin main"; return 1; }
  git -C "$clone" checkout -q main >/dev/null 2>&1 || git -C "$clone" checkout -q -b main origin/main >/dev/null 2>&1 \
    || { _rs_fail "cannot check out main in $clone"; return 1; }
  local attempt rc=0
  for attempt in 1 2 3; do
    : "attempt $attempt"
    _rs_attempt "$@"; rc=$?
    [ "$rc" -eq 10 ] || break
    _rs_fetch "$clone" || { _rs_fail "cannot fetch origin main"; return 1; }
  done
  [ "$rc" -ne 10 ] || { _rs_fail "origin main moved on 3 attempts in a row: re-run"; return 1; }
  [ "$rc" -eq 0 ] || return 1
  # the proof the worktree may go: every note (new or already filed) is on origin/main now, not just on this clone's disk
  _rs_fetch "$clone" || { _rs_fail "cannot re-read origin main to verify the push"; return 1; }
  # origin/main must hold the very bytes that were staged (an attributes rule could have rewritten line endings)
  for c in ${want[@]+"${want[@]}"}; do
    _rs_blob_same "$clone" "origin/main:$c" "${wsrc[$i]}" || { _rs_fail "$c on origin/main is missing or differs from the staged note"; return 1; }
    i=$((i + 1))
  done
  sha=none
  [ "$pushed" -eq 0 ] || sha="$(git -C "$clone" rev-parse --short HEAD 2>/dev/null || echo none)"
  printf 'RESEARCH %s ok new=%s skipped=%s commit=%s\n' "$_RS_WT" "$n_new" "$n_skip" "$sha"
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  set -uo pipefail
  HERE="$(cd "$(dirname "$0")" && pwd)"
  # shellcheck source=secret-shape.sh
  . "$HERE/secret-shape.sh" || exit 2
  research_salvage "$@"
fi
