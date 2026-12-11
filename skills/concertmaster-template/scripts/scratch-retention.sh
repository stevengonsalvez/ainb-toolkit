#!/usr/bin/env bash
# scratch-retention.sh: free disk on a fleet host under ONE rule the owner approved once (#247 P-T6). Agents never
# delete (hard rule 18); this script is the one exception, and only for what the rule names. It removes two kinds of
# dirs, each a DIRECT child of a configured scratch root, and nothing else:
#   clone  a git clone (`.git` is a directory) whose PR is MERGED or CLOSED and that is older than 24h
#   run    any other dir (per-run HOME and temp dirs) older than 48h
# Dry-run by default: it only prints. Nothing is removed without an exact --apply, and --apply is refused until the
# config carries the owner's approval of the rule (retention.approved_by and retention.approved_at). The first --apply on
# a host needs that fleet owner's go after reading a dry-run list from that host. No script installs a cron for it:
# --apply runs from a cron entry the owner installs, or by the owner's own hand.
#   scripts/scratch-retention.sh [--apply] [--only <path>]
# Config (config.yaml `retention`, see config.example.yaml); each env var below wins over its key:
#   CM_SCRATCH_ROOTS  retention.roots (a list). Colon-separated dirs whose children are scratch. Unset, empty or an
#                     empty element is refused.
#   CM_SCRATCH_ALLOW  retention.allow (a list). Absolute prefixes (three or more path components each) under which a
#                     root is also accepted. Without one a root must be /tmp/claude-<uid>/<project>/<session>/scratchpad
#                     or a dir below one (an agent session scratchpad). Anything else is refused: this is an
#                     allow-list, not a deny-list.
#   CM_SCRATCH_CLONE_HOURS, CM_SCRATCH_RUN_HOURS  retention.clone_hours (at least 24), retention.run_hours (at least 48)
#   CM_SCRATCH_LOG    retention.log: the journal of every --apply line (default $CM_HOME/scratch-retention.log)
#   CM_SCRATCH_APPROVED_BY, CM_SCRATCH_APPROVED_AT  retention.approved_by, retention.approved_at: both set, or --apply
#                     is refused
#   CM_SCRATCH_NOW    test hook: the epoch the age floors count from (default: now)
#   CM_SCRATCH_MOUNTINFO  test hook: an extra mountinfo file whose targets are ADDED to /proc/self/mountinfo
# --only <path> limits the run to one candidate; a path that is not a direct child of a root is refused.
#
# Age: a tree is "changed" when anything in it has an mtime OR a ctime inside the floor (ctime cannot be backdated by
# cp -p or tar). A find error counts as changed (keep).
# PR state of a clone is read through gh from the clone's OWN origin and HEAD: every PR that contains HEAD
# (commits/<sha>/pulls, all pages) plus the PR number in the dir name, if any. One OPEN PR keeps the clone. It is
# listed only when at least one PR is MERGED or CLOSED and none is open. No origin, not GitHub, no PR found, or any
# gh failure (including the name-number lookup): kept.
#
# Never removed (each is a logged REFUSE or KEEP, not an error):
#   a path outside the roots, a symlink, a mount point, anything whose name contains gate- or evidence or starts with
#   claude-, a worktrees.never_touch name, a worktree (`.git` is a file), anything holding a worktree, gate- or evidence
#   dir at ANY depth on the same filesystem, anything holding a repo that backs a linked worktree (a
#   `worktrees/<name>/gitdir` file at any depth, normal or bare repo), anything that is or holds a mount point (st_dev
#   differs, or a mountinfo target equals or sits under it, which also catches bind mounts), a bare repo, a run dir or
#   clone that holds another git repo (a .git entry or any HEAD file below), a clone whose PR is open, unknown or
#   unreadable, anything with a file changed inside its age floor. NOTE: a clone whose PR is merged or closed is removed
#   after 24h even with a dirty tree or unpushed local branches: name only roots whose clones are disposable.
# Refused roots (exit 2, nothing touched): unset, empty, relative, `/` or `//`, missing, a symlink, $HOME or anything under
#   it (or HOME unset), a mount point, a git repo, worktree or bare repo itself or any dir inside one (see is_repo; an
#   unreadable .git counts as a repo), a path under plugly/workspaces or one matching worktrees.path_match, gate- or
#   evidence, and any path that is neither a session scratchpad nor under an allowed prefix.
# The rm runs as `cd -P <root> && rm -rf --one-file-system -- ./<name>`: the root is pinned and re-checked right
# before the delete, so a path swapped for a symlink after the checks cannot redirect it.
# KNOWN LIMITS (each needs a privileged mount, a hostile local user or an operator passing a wrong root): a root BELOW a
#   bind mount is accepted (only an exact mount target is refused); a bare repo whose HEAD is a dangling symlink is missed
#   by is_repo; HOME=/ turns the under-HOME refusal off; a hostile mode-000 /tmp/.git refuses every root (fail closed);
#   separate GIT_DIR or core.worktree layouts are not detected; children named ..* are never visited; lnk/. style symlink
#   roots; a child whose name ends in a newline is judged under the trimmed name and fails closed.
# Exit: 0 done (dry-run or apply); 2 refused or usage. Needs git, gh, find, stat, realpath, du.
set -uo pipefail

apply=0; only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --only) shift; only="${1:-}"; [ -n "$only" ] || { echo "scratch-retention: --only needs a path" >&2; exit 2; } ;;
    *) echo "usage: scratch-retention.sh [--apply] [--only <path>]" >&2; exit 2 ;;
  esac
  shift
done

die() { echo "scratch-retention: REFUSE: $*" >&2; exit 2; }
[ -n "${HOME:-}" ] || die "HOME is unset"   # before lib.sh, which reads HOME
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
# cfg_list <key>: a config list joined with ':' (an absent key is empty)
cfg_list() { cm_cfg_json "$1 | arrays | map(tostring) | join(\":\")" '""' | jq -r '.'; }
[ -n "${CM_SCRATCH_ROOTS+x}" ] || CM_SCRATCH_ROOTS="$(cfg_list .retention.roots)"
[ -n "${CM_SCRATCH_ALLOW+x}" ] || CM_SCRATCH_ALLOW="$(cfg_list .retention.allow)"
: "${CM_SCRATCH_CLONE_HOURS:=$(cm_cfg .retention.clone_hours 24)}" "${CM_SCRATCH_RUN_HOURS:=$(cm_cfg .retention.run_hours 48)}"
: "${CM_SCRATCH_LOG:=$(cm_cfg .retention.log "$CM_HOME/scratch-retention.log")}"
[ -n "${CM_SCRATCH_APPROVED_BY+x}" ] || CM_SCRATCH_APPROVED_BY="$(cm_cfg .retention.approved_by "")"
[ -n "${CM_SCRATCH_APPROVED_AT+x}" ] || CM_SCRATCH_APPROVED_AT="$(cm_cfg .retention.approved_at "")"
if [ "$apply" = 1 ] && { [ -z "$CM_SCRATCH_APPROVED_BY" ] || [ -z "$CM_SCRATCH_APPROVED_AT" ]; }; then
  die "--apply needs the owner's approval of the rule in the config (retention.approved_by and retention.approved_at)"
fi
NEVER="$(cm_cfg .worktrees.never_touch "" | tr '[:upper:]' '[:lower:]')"
PATHMATCH="$(cm_cfg .worktrees.path_match "")"
clone_hours="${CM_SCRATCH_CLONE_HOURS:-24}"; run_hours="${CM_SCRATCH_RUN_HOURS:-48}"
[[ "$clone_hours" =~ ^[0-9]+$ && "$run_hours" =~ ^[0-9]+$ ]] || die "age hours must be integers"
[ "$clone_hours" -ge 24 ] && [ "$run_hours" -ge 48 ] || die "age floor is 24h for clones and 48h for run dirs"
now="${CM_SCRATCH_NOW:-$(date +%s)}"; [[ "$now" =~ ^[0-9]+$ ]] || die "CM_SCRATCH_NOW must be an epoch"
[ -n "${HOME:-}" ] || die "HOME is unset"
home_real="$(realpath -e -- "$HOME" 2>/dev/null)" || die "HOME does not resolve: $HOME"

lowname() { printf '%s' "${1##*/}" | tr '[:upper:]' '[:lower:]'; }
protected_name() { case "$(lowname "$1")" in *gate-*|*evidence*|claude-*) return 0 ;; esac; return 1; }
# never_touch_name <path>: the dir's name is a worktrees.never_touch name (exact, case ignored)
never_touch_name() { local n w; n="$(lowname "$1")"; for w in $NEVER; do [ "$n" = "$w" ] && return 0; done; return 1; }
ncomp() { printf '%s' "$1" | tr -cd / | wc -c; }

# mount table, read once, before any root is judged: every /proc/self/mountinfo target, the kernel's \NNN octal escapes
# decoded (\040 is a space). CM_SCRATCH_MOUNTINFO is a test hook that only ADDS targets: /proc is always read, and an
# unreadable file is a refusal, so the hook cannot switch bind-mount detection off.
mounts=()
for mi in /proc/self/mountinfo ${CM_SCRATCH_MOUNTINFO:+"$CM_SCRATCH_MOUNTINFO"}; do
  [ -r "$mi" ] || die "cannot read $mi"
  while IFS= read -r t; do t="${t//\\/\\0}"; mounts+=("$(printf '%b' "$t")"); done < <(awk '{print $5}' "$mi")
done
# is_mount_target <dir>: the dir itself is a mount target; has_mount <dir>: it is one or holds one (bind mounts keep st_dev)
is_mount_target() { local m; for m in ${mounts[@]+"${mounts[@]}"}; do [ "$m" = "$1" ] && return 0; done; return 1; }
has_mount() { local m; for m in ${mounts[@]+"${mounts[@]}"}; do [[ "$m" == "$1" || "$m" == "$1"/* ]] && return 0; done; return 1; }
# is_repo <dir>: a git repo or worktree sits AT the dir: a .git file, a .git dir with HEAD, an unreadable .git (assume
# yes), or a bare repo (HEAD, objects/, refs/). A stray empty .git dir such as /tmp/.git is not one.
is_repo() {
  local d="$1"
  [ -f "$d/.git" ] && return 0
  if [ -e "$d/.git" ] || [ -L "$d/.git" ]; then
    [ -f "$d/.git/HEAD" ] && return 0
    { [ -r "$d/.git" ] && [ -x "$d/.git" ]; } || return 0
  fi
  [ -f "$d/HEAD" ] && [ -d "$d/objects" ] && [ -d "$d/refs" ] && return 0
  return 1
}

# allowed_prefixes: canonical CM_SCRATCH_ALLOW entries; a bad entry is a refusal.
allow=()
if [ -n "${CM_SCRATCH_ALLOW-}" ]; then
  case "$CM_SCRATCH_ALLOW" in :*|*:|*::*) die "CM_SCRATCH_ALLOW has an empty element" ;; esac
  IFS=: read -r -a rawallow <<<"$CM_SCRATCH_ALLOW"
  for a in "${rawallow[@]}"; do
    case "$a" in /*) ;; *) die "CM_SCRATCH_ALLOW entry is not absolute: $a" ;; esac
    ra="$(realpath -e -- "$a" 2>/dev/null)" || die "CM_SCRATCH_ALLOW entry does not resolve: $a"
    [ "$(ncomp "$ra")" -ge 3 ] || die "CM_SCRATCH_ALLOW entry has fewer than three path components: $ra"
    [ "$ra" != "$home_real" ] || die "CM_SCRATCH_ALLOW entry is the home dir"
    allow+=("$ra")
  done
fi

# check_root <value>: prints the canonical path or dies. Never trusts a value it has not checked.
check_root() {
  local v="${1-}" real a ok=0 vv anc
  [ -n "$v" ] || die "empty root in CM_SCRATCH_ROOTS"
  case "$v" in /*) ;; *) die "root is not an absolute path: $v" ;; esac
  [[ "$v" =~ ^/+$ ]] && die "root is /: $v"
  vv="$v"; while [[ "$vv" == */ && "$vv" != / ]]; do vv="${vv%/}"; done
  [ -L "$vv" ] && die "root is a symlink: $v"
  real="$(realpath -e -- "$v" 2>/dev/null)" || die "root does not resolve: $v"
  [[ "$real" =~ ^/+$ ]] && die "root resolves to /"
  [ -d "$real" ] || die "root is not a directory: $v"
  [ "$real" != "$home_real" ] || die "root is the home dir: $real"
  [ -e "$real/.git" ] && die "root is a git repo or worktree: $real"
  # the root and every ancestor up to and including /: none may be a repo (an empty stray .git dir is not one)
  anc="$real"; while :; do
    is_repo "$anc" && die "root is, or is inside, a git repo or worktree ($anc): $real"
    [ "$anc" = / ] && break
    anc="$(dirname "$anc")"
  done
  is_mount_target "$real" && die "root is itself a mount point: $real"
  [[ "$real/" == "$home_real"/* ]] && die "root is under the home dir: $real"
  case "$real/" in */plugly/workspaces/*) die "root is under plugly/workspaces: $real" ;; esac
  if [ -n "$PATHMATCH" ] && [[ "$real/" =~ $PATHMATCH ]]; then die "root matches worktrees.path_match ($PATHMATCH): $real"; fi
  case "$(printf '%s' "$real" | tr '[:upper:]' '[:lower:]')" in *gate-*|*evidence*) die "root is inside a gate or evidence path: $real" ;; esac
  [[ "$real" =~ ^/tmp/claude-[0-9]+/[^/]+/[^/]+/scratchpad(/.*)?$ ]] && ok=1
  for a in ${allow[@]+"${allow[@]}"}; do [[ "$real/" == "$a/"* ]] && ok=1; done
  [ "$ok" = 1 ] || die "root is neither a session scratchpad nor under CM_SCRATCH_ALLOW: $real"
  printf '%s' "$real"
}
[ -n "${CM_SCRATCH_ROOTS-}" ] || die "CM_SCRATCH_ROOTS is unset or empty"
case "$CM_SCRATCH_ROOTS" in :*|*:|*::*) die "CM_SCRATCH_ROOTS has an empty element: $CM_SCRATCH_ROOTS" ;; esac
roots=(); IFS=: read -r -a raw <<<"$CM_SCRATCH_ROOTS"
for r in "${raw[@]}"; do real="$(check_root "$r")" || exit 2; roots+=("$real"); done

log="${CM_SCRATCH_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/scratch-retention.log}"
if [ "$apply" = 1 ]; then
  [[ "$log" = /* ]] || die "log path is not absolute: $log"
  mkdir -p "$(dirname "$log")" 2>/dev/null && : >> "$log" 2>/dev/null || die "cannot write log $log"
fi
n_would=0; n_removed=0; n_keep=0; n_refuse=0; n_failed=0
say() { # action kind(- if none) path detail; the path is shell-quoted so a newline in a name cannot forge a line
  case "$1" in WOULD-REMOVE) n_would=$((n_would+1)) ;; REMOVED) n_removed=$((n_removed+1)) ;; KEEP) n_keep=$((n_keep+1)) ;; REFUSE) n_refuse=$((n_refuse+1)) ;; FAILED) n_failed=$((n_failed+1)) ;; esac
  printf '%s %s %q %s\n' "$1" "$2" "$3" "$4"
  if [ "$apply" = 1 ]; then printf '%s %s %s %q %s\n' "$(date -u +%FT%TZ)" "$1" "$2" "$3" "$4" >> "$log"; fi
}

# newer_than <path> <hours>: succeeds when anything in the tree changed (mtime or ctime) inside the window, or when
# find could not read the tree (keep).
newer_than() {
  local cut=$(( now - $2 * 3600 )) o rc
  o="$(find "$1" \( -newermt "@$cut" -o -newerct "@$cut" \) -print -quit 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] || return 0
  [ -n "$o" ]
}

# holds_protected <dir>: 0 when a worktree (.git file), the repo backing a linked worktree (worktrees/<n>/gitdir, normal
# or bare), a gate- or evidence dir sits at ANY depth below on the same filesystem, or the tree cannot be read.
holds_protected() {
  local o rc
  o="$(find "$1" -mindepth 1 -xdev \( -iname '*gate-*' -o -iname '*evidence*' -o \( -name .git -type f \) -o -path '*/worktrees/*/gitdir' \) -print -quit 2>/dev/null)"; rc=$?
  [ "$rc" -ne 0 ] || [ -n "$o" ]
}

# holds_repo <dir>: 0 when another git repo sits anywhere below (a .git entry, or any file named HEAD, which every
# normal and bare repo has), not counting the dir's own .git; also 0 when find fails (fail closed).
holds_repo() {
  local o rc
  # cd first and prune the relative ./.git: a dir path used as a find -path PATTERN would let a * in a name match any depth
  o="$(cd -P -- "$1" && find . -mindepth 1 -xdev -path ./.git -prune -o \( -name .git -o -name HEAD \) -print -quit 2>/dev/null)"; rc=$?
  [ "$rc" -ne 0 ] || [ -n "$o" ]
}

# pr_state <clone>: OPEN, MERGED, CLOSED, or a reason word (anything else means keep).
pr_state() {
  local d="$1" url slug sha n s states="" got=""
  url="$(git -C "$d" remote get-url origin 2>/dev/null)" || { echo "no-origin"; return; }
  [[ "$url" =~ ^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/?$ ]] \
    && slug="${BASH_REMATCH[2]%.git}" || { echo "origin-not-github"; return; }
  sha="$(git -C "$d" rev-parse --verify -q HEAD 2>/dev/null)" && [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "no-head"; return; }
  if got="$(gh api "repos/$slug/commits/$sha/pulls" --paginate --jq '.[].state' 2>/dev/null)"; then
    [ -n "$got" ] && states="$(printf '%s\n' "$got" | tr '[:lower:]' '[:upper:]')"
  else
    echo "lookup-failed"; return
  fi
  n="$(lowname "$d" | sed -nE 's/.*pr-?([0-9]+).*/\1/p')"
  if [ -n "$n" ]; then
    s="$(gh pr view "$n" -R "$slug" --json state -q .state 2>/dev/null)" || { echo "lookup-failed"; return; }
    states="$states"$'\n'"$s"
  fi
  case "$states" in *OPEN*) echo OPEN; return ;; esac
  case "$states" in *MERGED*) echo MERGED; return ;; *CLOSED*) echo CLOSED; return ;; esac
  echo "no-pr-for-head"
}

size_of() { du -sk -- "$1" 2>/dev/null | awk 'NR==1{print $1 "K"}'; }

# handle <root> <path>: classify one direct child of a root, then keep, report or remove it.
handle() {
  local root="$1" p="$2" kind real hours st name
  [ -L "$p" ] && { say REFUSE - "$p" "symlink"; return; }
  [ -d "$p" ] || return 0
  real="$(cd -P -- "$p" 2>/dev/null && pwd -P)" || { say REFUSE - "$p" "unresolvable"; return; }
  [ "$(dirname "$real")" = "$root" ] || { say REFUSE - "$p" "outside root $root"; return; }
  protected_name "$real" && { say REFUSE - "$real" "gate, evidence or claude-* dir"; return; }
  never_touch_name "$real" && { say REFUSE - "$real" "a worktrees.never_touch name"; return; }
  [ "$(stat -c %d -- "$real" 2>/dev/null)" = "$(stat -c %d -- "$root" 2>/dev/null)" ] && [ -n "$(stat -c %d -- "$real" 2>/dev/null)" ] \
    || { say REFUSE - "$real" "mount point or unreadable"; return; }
  if has_mount "$real"; then say REFUSE - "$real" "is or holds a mount point"; return; fi
  [ -f "$real/.git" ] && { say REFUSE - "$real" "worktree"; return; }
  if holds_protected "$real"; then say REFUSE - "$real" "holds a worktree, gate or evidence dir, or is unreadable"; return; fi
  if is_repo "$real" && [ ! -d "$real/.git" ]; then say REFUSE - "$real" "bare repo"; return; fi
  if [ -d "$real/.git" ]; then
    if holds_repo "$real"; then say REFUSE - "$real" "clone holds another repo"; return; fi
    kind=clone; hours="$clone_hours"; st="$(pr_state "$real")"
    case "$st" in MERGED|CLOSED) ;; *) say KEEP clone "$real" "pr state: $st"; return ;; esac
  else
    if holds_repo "$real"; then say REFUSE - "$real" "run dir holds a git repo"; return; fi
    kind=run; hours="$run_hours"; st="not a clone"
  fi
  newer_than "$real" "$hours" && { say KEEP "$kind" "$real" "changed within ${hours}h"; return; }
  if [ "$apply" != 1 ]; then say WOULD-REMOVE "$kind" "$real" "$st, $(size_of "$real"), older than ${hours}h"; return; fi
  name="${real##*/}"
  ( cd -P -- "${root:?}" 2>/dev/null && [ "$(pwd -P)" = "$root" ] && rm -rf --one-file-system -- "./${name:?}" ) 2>/dev/null
  if [ -e "$real" ]; then say FAILED "$kind" "$real" "$st, still present"; else say REMOVED "$kind" "$real" "$st, older than ${hours}h"; fi
}

if [ -n "$only" ]; then
  case "$only" in /*) ;; *) die "--only path is not absolute: $only" ;; esac
  [ -e "$only" ] || [ -L "$only" ] || die "--only path does not exist: $only"
  par="$(cd -P -- "$(dirname "$only")" 2>/dev/null && pwd -P)" || die "--only parent cannot be resolved"
  for root in "${roots[@]}"; do
    [ "$par" = "$root" ] && { handle "$root" "$par/$(basename "$only")"; exit 0; }
  done
  die "--only path is outside the scratch roots: $only"
fi

for root in "${roots[@]}"; do
  for p in "$root"/* "$root"/.[!.]*; do
    [ -e "$p" ] || [ -L "$p" ] || continue
    handle "$root" "$p"
  done
done
echo "SUMMARY would-remove=$n_would removed=$n_removed keep=$n_keep refuse=$n_refuse failed=$n_failed"
exit 0
