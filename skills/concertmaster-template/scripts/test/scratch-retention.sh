#!/usr/bin/env bash
# scratch-retention.sh (test, #247 P-T6): hermetic, with stubbed gh, stat and find. Run: bash scripts/test/scratch-retention.sh
# Fixtures live in a mktemp -d dir under $TMPDIR (the agent scratchpad) and are left there (agents never run rm). Refusal cases run WITHOUT
# --apply, so a script that wrongly accepts a root only lists; --apply runs only on the fixture roots.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
S="$here/scratch-retention.sh"
base="$(mktemp -d "${TMPDIR:-/tmp}/scratch-ret-test.XXXXXX")" || exit 1
# one level down so the allowed fixture prefix has three or more path components even when TMPDIR is /tmp
mkdir "$base/fx" && base="$(cd "$base/fx" && pwd -P)" || exit 1
echo "fixtures: $base"
# a test config: never_touch names and a path_match; no retention block (the env below names the roots), no approval
export CM_HOME="$base/cmhome" CM_CONFIG="$base/config.yaml"; mkdir -p "$CM_HOME"
printf 'schema: concertmaster.config/v1\ngithub: { org: Acme, main_repo: app }\nworktrees: { path_match: "/acme-wt/", plugly_repo: app, never_touch: [Keep-Me] }\n' > "$CM_CONFIG"
# --apply needs the owner's approval of the rule; the apply cases below run with it, one case runs without it
export CM_SCRATCH_APPROVED_BY=owner CM_SCRATCH_APPROVED_AT=2026-12-11
# the script fails closed on a root under gate-, evidence, plugly/workspaces or a git repo; a fixture base there would
# turn every case into a refusal, so say so and stop instead of reporting dozens of false failures (the git case is
# decided by the script itself, by probing the fixture base after HOME is set below)
case "$base/" in *gate-*|*[Ee]vidence*|*/plugly/workspaces/*) echo "SKIP: fixture base $base contains gate-, evidence or plugly/workspaces; set TMPDIR elsewhere"; exit 0 ;; esac
export HOME="$base/home"; mkdir -p "$HOME" "$base/bin" "$base/gh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
out="$(CM_SCRATCH_ROOTS="$base" CM_SCRATCH_ALLOW="$base" bash "$S" 2>&1)"; rc=$?
[ "$rc" != 2 ] || { echo "SKIP: the script refuses the fixture base $base ($out); set TMPDIR elsewhere"; exit 0; }
export CM_SCRATCH_ALLOW="$base"          # the fixture roots are not session scratchpads when TMPDIR is elsewhere
# Ages count from NOW = real time + 60h, so every fixture's ctime (real time, set by touch) is already older than
# both floors and only the mtime we set decides, except in the ctime case below.
real_now="$(date +%s)"; NOW=$((real_now + 216000)); export CM_SCRATCH_NOW="$NOW"
# gh stub: `gh api repos/<slug>/commits/<sha>/pulls ...` prints $GH_DIR/sha-<sha> (missing = failure, empty = no PR);
# `gh pr view <n> -R <slug> --json state -q .state` prints $GH_DIR/pr-<n> (missing = failure).
cat > "$base/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
if [ "$1" = api ]; then
  sha="${2#repos/*/commits/}"; sha="${sha%/pulls}"
  [ -f "$GH_DIR/sha-$sha" ] && cat "$GH_DIR/sha-$sha" || exit 1; exit 0
fi
if [ "$1 $2" = "pr view" ]; then [ -f "$GH_DIR/pr-$3" ] && cat "$GH_DIR/pr-$3" || exit 1; exit 0; fi
exit 1
STUB
# stat stub: a path containing "mnt-x" reports another device, so it looks like a mount point
cat > "$base/bin/stat" <<'STUB'
#!/usr/bin/env bash
case "$*" in *mnt-x*) echo 4242; exit 0 ;; esac
exec /usr/bin/stat "$@"
STUB
# find wrapper: after the age check (-newermt) it swaps $SWAP_ROOT for a symlink to $SWAP_TO, as a racing writer would
cat > "$base/bin/find" <<'STUB'
#!/usr/bin/env bash
/usr/bin/find "$@"; rc=$?
if [ -n "${SWAP_ROOT:-}" ] && [[ "$*" == *-newermt* ]] && [ -d "$SWAP_ROOT" ] && [ ! -L "$SWAP_ROOT" ]; then
  mv "$SWAP_ROOT" "$SWAP_ROOT.moved" && ln -s "$SWAP_TO" "$SWAP_ROOT"
fi
exit $rc
STUB
chmod +x "$base/bin/gh" "$base/bin/stat" "$base/bin/find"
export PATH="$base/bin:$PATH" GH_LOG="$base/gh.log" GH_DIR="$base/gh"
fails=0
ok()   { echo "ok   $1"; }
bad()  { echo "FAIL $1"; fails=$((fails+1)); }
# old <path> <date-string>: set every mtime to NOW minus the age that date-string names ("3 days ago" = 72h)
old()  { local ago=$(( real_now - $(date -d "$2" +%s) )); find "$1" -exec touch -h -d "@$(( ${AGE_NOW:-$NOW} - ago ))" {} +; }
# clone <root> <name> <states> [age] [origin]: a git clone whose HEAD is a unique commit; <states> is what the
# stub returns for PRs containing it, one per line (open, closed), empty = no PR, "-" = lookup failure
clone() {
  local d="$1/$2" c; mkdir -p "$d"; git -C "$d" init -q
  [ "${5-x}" = none ] || git -C "$d" remote add origin "${5:-https://github.com/o/r.git}"
  c="$(git -C "$d" commit-tree "$(git -C "$d" hash-object -w -t tree /dev/null)" -m "$2")"; git -C "$d" update-ref HEAD "$c"
  [ "$3" = - ] || printf '%b' "$3" > "$GH_DIR/sha-$c"
  echo x > "$d/f"; old "$d" "${4:-3 days ago}"
}
new_roots() { # fresh roots A and B; CM_SCRATCH_ROOTS lists both
  n=$((${n:-0}+1)); A="$base/t$n/a"; B="$base/t$n/b"; mkdir -p "$A" "$B"
  export CM_SCRATCH_ROOTS="$A:$B" CM_SCRATCH_LOG="$base/t$n/log"
}
refuses() { # name [env assignments...]: script (dry-run) must exit 2 and say REFUSE
  local name="$1"; shift; local out rc
  new_roots; out="$(env "$@" bash "$S" 2>&1)"; rc=$?
  if [ "$rc" = 2 ] && [[ "$out" == *REFUSE* ]]; then ok "$name"; else bad "$name: rc=$rc out=$out"; fi
}
out=""; want() { if grep -qE "$2" <<<"$out"; then ok "$1"; else bad "$1: no line matching $2 in: $out"; fi; }

# ---- refusals: roots (dry-run only)
new_roots; sentinel="$base/t$n/sentinel"; mkdir "$sentinel"; old "$sentinel" "9 days ago"
refuses "unset roots"            -u CM_SCRATCH_ROOTS
refuses "empty roots"            CM_SCRATCH_ROOTS=
refuses "empty element (middle)" "CM_SCRATCH_ROOTS=$base/t$n/a::$base/t$n/b"
refuses "empty element (leading)" "CM_SCRATCH_ROOTS=:$base/t$n/a"
refuses "empty element (trailing)" "CM_SCRATCH_ROOTS=$base/t$n/a:"
refuses "one bad root among good ones" "CM_SCRATCH_ROOTS=$base/t$n/a:relative/dir"
refuses "relative root"          CM_SCRATCH_ROOTS=relative/dir
refuses "root is /"              CM_SCRATCH_ROOTS=/
refuses "root is //"             CM_SCRATCH_ROOTS=//
refuses "root is ///"            CM_SCRATCH_ROOTS=///
refuses "root is /tmp"           CM_SCRATCH_ROOTS=/tmp
refuses "root is /tmp/ (slash)"  CM_SCRATCH_ROOTS=/tmp/
refuses "root is /usr/local (not allow-listed)" CM_SCRATCH_ROOTS=/usr/local
refuses "root is HOME"           CM_SCRATCH_ROOTS="$HOME"
refuses "HOME unset"             -u HOME
refuses "allow prefix too shallow" CM_SCRATCH_ALLOW=/tmp
refuses "allow entry is HOME"    CM_SCRATCH_ALLOW="$HOME"
refuses "missing root"           CM_SCRATCH_ROOTS="$base/nope/missing"
mkdir -p "$base/real"; ln -s "$base/real" "$base/linkroot"
refuses "symlink root"           CM_SCRATCH_ROOTS="$base/linkroot"
refuses "symlink root (trailing slash)" CM_SCRATCH_ROOTS="$base/linkroot/"
refuses "symlink root (trailing //)"    CM_SCRATCH_ROOTS="$base/linkroot//"
mkdir -p "$base/repo"; git -C "$base/repo" init -q
refuses "root is a git repo"     CM_SCRATCH_ROOTS="$base/repo"
mkdir -p "$base/repo/src/pkg"
refuses "root inside a git working tree" CM_SCRATCH_ROOTS="$base/repo/src"
mkdir -p "$base/stray/.git" "$base/stray/root"
out="$(CM_SCRATCH_ROOTS="$base/stray/root" bash "$S" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "an empty stray .git dir above a root is not a repo (as a stray /tmp/.git on a shared host)" || bad "stray .git: rc=$rc $out"
mkdir -p "$base/emptygit-root/.git"
refuses "root with a stray empty .git of its own" CM_SCRATCH_ROOTS="$base/emptygit-root"
mkdir -p "$base/bare.git/objects" "$base/bare.git/refs" "$base/bare.git/hooks"; echo "ref: refs/heads/main" > "$base/bare.git/HEAD"
refuses "root is a bare repo"                  CM_SCRATCH_ROOTS="$base/bare.git"
refuses "root inside a bare repo (objects)"    CM_SCRATCH_ROOTS="$base/bare.git/objects"
refuses "root inside a bare repo (hooks)"      CM_SCRATCH_ROOTS="$base/bare.git/hooks"
mkdir -p "$base/lockrepo/.git" "$base/lockrepo/root"; chmod 000 "$base/lockrepo/.git"
refuses "root under an unreadable .git (treated as a repo)" CM_SCRATCH_ROOTS="$base/lockrepo/root"
chmod 755 "$base/lockrepo/.git"
mkdir -p "$HOME/.local/share"
refuses "root under the real HOME"             CM_SCRATCH_ROOTS="$HOME/.local/share" CM_SCRATCH_ALLOW="$HOME/.local"
refuses "unreadable mountinfo hook file"       CM_SCRATCH_MOUNTINFO=/nonexistent
mkdir -p "$base/mnt/rootm"; printf '%s\n' "36 35 0:30 / $base/mnt/rootm rw - tmpfs tmpfs rw" > "$base/mnt/mi"
refuses "root is itself a mount point (mountinfo)" CM_SCRATCH_ROOTS="$base/mnt/rootm" CM_SCRATCH_MOUNTINFO="$base/mnt/mi"
mkdir -p "$base/wt"; echo "gitdir: /elsewhere" > "$base/wt/.git"
refuses "root is a worktree"     CM_SCRATCH_ROOTS="$base/wt"
mkdir -p "$base/plugly/workspaces/x/wt"
refuses "root under plugly/workspaces" CM_SCRATCH_ROOTS="$base/plugly/workspaces/x/wt"
mkdir -p "$base/gate-abc/runs" "$base/x.GATE-abc/runs"
refuses "root inside a gate- path"     CM_SCRATCH_ROOTS="$base/gate-abc/runs"
refuses "root inside a GATE- path (case, prefix text)" CM_SCRATCH_ROOTS="$base/x.GATE-abc/runs"
refuses "age floor below 24h clone"    CM_SCRATCH_CLONE_HOURS=1
refuses "age floor below 48h run"      CM_SCRATCH_RUN_HOURS=24
# the session dirs above a scratchpad: only meaningful when this test itself runs inside one
if [[ "${TMPDIR:-}" =~ ^/tmp/claude-[0-9]+/[^/]+/[^/]+/scratchpad$ ]]; then
  sess="$(dirname "$TMPDIR")"; proj="$(dirname "$sess")"; uid="$(dirname "$proj")"
  refuses "root is /tmp/claude-<uid>"          CM_SCRATCH_ROOTS="$uid" CM_SCRATCH_ALLOW=
  refuses "root is the project dir"            CM_SCRATCH_ROOTS="$proj" CM_SCRATCH_ALLOW=
  refuses "root is the session dir"            CM_SCRATCH_ROOTS="$sess" CM_SCRATCH_ALLOW=
  new_roots; out="$(CM_SCRATCH_ROOTS="$TMPDIR" CM_SCRATCH_ALLOW='' bash "$S" --only "$(dirname "$base")" 2>&1)"; rc=$?
  [ "$rc" = 0 ] && ok "a scratchpad itself is an accepted root" || bad "scratchpad root: rc=$rc $out"
fi
[ -d "$sentinel" ] && ok "refusals touched nothing" || bad "sentinel gone"

# ---- the owner's approval and the template's own refusals
new_roots; mkdir "$A/run-noapproval"; echo x > "$A/run-noapproval/f"; old "$A/run-noapproval" "9 days ago"
out="$(CM_SCRATCH_APPROVED_BY= bash "$S" --apply 2>&1)"; rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"needs the owner's approval"* ]] && [ -d "$A/run-noapproval" ] && ok "--apply without the owner's approval is refused, nothing removed" || bad "no approval: rc=$rc $out"
out="$(CM_SCRATCH_APPROVED_AT= bash "$S" --apply 2>&1)"; rc=$?
[ "$rc" = 2 ] && [ -d "$A/run-noapproval" ] && ok "--apply with approved_by but no approved_at is refused" || bad "no approved_at: rc=$rc $out"
out="$(CM_SCRATCH_APPROVED_BY= bash "$S" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"WOULD-REMOVE run"*"run-noapproval"* ]] && ok "a dry run needs no approval" || bad "dry no approval: rc=$rc $out"
mkdir "$A/keep-me"; echo x > "$A/keep-me/f"; old "$A/keep-me" "9 days ago"
out="$(bash "$S" --apply --only "$A/keep-me" 2>&1)"
[[ "$out" == *"REFUSE"*"never_touch"* ]] && [ -d "$A/keep-me" ] && ok "a worktrees.never_touch name is refused (case ignored)" || bad "never_touch: $out"
mkdir -p "$base/acme-wt/x"
refuses "root under worktrees.path_match" CM_SCRATCH_ROOTS="$base/acme-wt/x"
new_roots; mkdir "$A/run-cfg"; echo x > "$A/run-cfg/f"; old "$A/run-cfg" "9 days ago"
printf 'retention: { roots: ["%s"], allow: ["%s"] }\n' "$A" "$base" >> "$CM_CONFIG"
out="$(env -u CM_SCRATCH_ROOTS -u CM_SCRATCH_ALLOW bash "$S" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"WOULD-REMOVE run"*"run-cfg"* ]] && ok "roots and allow come from config retention when the env is unset" || bad "config roots: rc=$rc $out"
printf 'schema: concertmaster.config/v1\ngithub: { org: Acme, main_repo: app }\nworktrees: { path_match: "/acme-wt/", plugly_repo: app, never_touch: [Keep-Me] }\n' > "$CM_CONFIG"

# ---- refusal: path outside the roots
new_roots; mkdir "$base/outside"; old "$base/outside" "9 days ago"
out="$(bash "$S" --apply --only "$base/outside" 2>&1)"; rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"outside the scratch roots"* ]] && [ -d "$base/outside" ] && ok "--only outside roots refused" || bad "--only outside: rc=$rc $out"
ln -s "$base/outside" "$A/sneaky"
out="$(bash "$S" --apply --only "$A/sneaky" 2>&1)"
[[ "$out" == *"REFUSE"*"symlink"* ]] && [ -d "$base/outside" ] && ok "symlink child refused, target survives" || bad "symlink child: $out"
out="$(bash "$S" --apply --only "$A/sneaky/" 2>&1)"
[ -d "$base/outside" ] && ok "symlink child with trailing slash: target survives" || bad "trailing slash symlink: $out"
out="$(bash "$S" --apply --only "$A/../../outside" 2>&1)"; rc=$?
[ "$rc" = 2 ] && [ -d "$base/outside" ] && ok "dot-dot escape refused" || bad "dot-dot: rc=$rc $out"
mkdir "$A/real-kid"; old "$A/real-kid" "9 days ago"
out="$(bash "$S" --apply --only "$A/." 2>&1)"
[[ "$out" == *"REFUSE"*"outside root"* ]] && [ -d "$A/real-kid" ] && [ -d "$A" ] && ok "--only <root>/. refused, root survives" || bad "--only dot: $out"

# ---- behaviour: two roots, dry-run then apply
new_roots; : > "$GH_LOG"; printf 'CLOSED\n' > "$GH_DIR/pr-7"; printf 'OPEN\n' > "$GH_DIR/pr-8"
clone "$A" cr-merged   'closed\nclosed\n'      # every PR for the head is closed
clone "$A" cr-open     'open\n'                # open PR for the head
clone "$A" cr-mixed    'closed\nopen\n'        # one closed, one open: kept
clone "$A" cr-young    'closed\n' "2 hours ago"
clone "$A" cr-nopr     ''                      # no PR for the head
clone "$A" cr-lookup   -                       # gh api fails
clone "$A" cr-noorigin 'closed\n' "3 days ago" none
clone "$A" cr-notgh    'closed\n' "3 days ago" https://example.com/o/r.git
clone "$A" cr-pr7-name ''                      # head has no PR, name number 7 is closed
clone "$A" cr-pr8-name 'closed\n'              # head closed but name number 8 is open: kept
clone "$A" cr-pr9-name 'closed\n'              # head closed, name number 9 lookup FAILS: kept
clone "$A" cr-linked   'closed\n'              # closed PR but a linked worktree exists
mkdir -p "$A/cr-linked/.git/worktrees/w1"; echo "/elsewhere/wt/.git" > "$A/cr-linked/.git/worktrees/w1/gitdir"; old "$A/cr-linked" "3 days ago"
clone "$A" cr-closed-nested 'closed\n'            # closed PR but an independent repo sits inside it
mkdir -p "$A/cr-closed-nested/vendor/lib/.git"; echo "ref: refs/heads/main" > "$A/cr-closed-nested/vendor/lib/.git/HEAD"; old "$A/cr-closed-nested" "3 days ago"
clone "$A" cr-closed-nested-bare 'closed\n'       # same, with a bare repo inside
mkdir -p "$A/cr-closed-nested-bare/vendor/lib.git/objects"; echo "ref: refs/heads/main" > "$A/cr-closed-nested-bare/vendor/lib.git/HEAD"; old "$A/cr-closed-nested-bare" "3 days ago"
clone "$B" cr-b-merged 'closed\n'
mkdir "$A/run-old" "$A/run-30h" "$A/run-fresh-inside" "$A/gate-old" "$A/evidence-old" "$A/holds-gate" "$A/claude-1000" "$A/wt-old"
mkdir "$A/.gate-tmp" "$A/GATE-X" "$A/mnt-x-old" "$A/run-unreadable" "$A/run-deep-wt" "$A/run-deep-gate"
echo x > "$A/run-old/f"; old "$A/run-old" "3 days ago"
echo x > "$A/run-30h/f"; old "$A/run-30h" "30 hours ago"
echo x > "$A/run-fresh-inside/f"; old "$A/run-fresh-inside" "5 days ago"; touch -d "@$NOW" "$A/run-fresh-inside/f"
echo x > "$A/gate-old/f"; old "$A/gate-old" "9 days ago"
echo x > "$A/evidence-old/f"; old "$A/evidence-old" "9 days ago"
echo x > "$A/claude-1000/f"; old "$A/claude-1000" "9 days ago"
echo x > "$A/.gate-tmp/f"; old "$A/.gate-tmp" "9 days ago"
echo x > "$A/GATE-X/f"; old "$A/GATE-X" "9 days ago"
echo x > "$A/mnt-x-old/f"; old "$A/mnt-x-old" "9 days ago"
mkdir -p "$A/holds-gate/sub/gate-1"; echo x > "$A/holds-gate/sub/gate-1/f"; old "$A/holds-gate" "9 days ago"
mkdir -p "$A/run-deep-wt/a/b/c/wt"; echo "gitdir: /elsewhere" > "$A/run-deep-wt/a/b/c/wt/.git"; old "$A/run-deep-wt" "9 days ago"
mkdir -p "$A/run-deep-gate/a/b/c/d/gate-deep"; echo x > "$A/run-deep-gate/a/b/c/d/gate-deep/f"; old "$A/run-deep-gate" "9 days ago"
echo "gitdir: /elsewhere" > "$A/wt-old/.git"; old "$A/wt-old" "9 days ago"
mkdir -p "$A/run-holds-backing/sub/repo/.git/worktrees/w1"; echo "/elsewhere/outside-wt2/.git" > "$A/run-holds-backing/sub/repo/.git/worktrees/w1/gitdir"; old "$A/run-holds-backing" "9 days ago"
mkdir -p "$A/bare-backing.git/worktrees/w"; echo "/elsewhere/bare-wt/.git" > "$A/bare-backing.git/worktrees/w/gitdir"; echo "ref: refs/heads/main" > "$A/bare-backing.git/HEAD"; old "$A/bare-backing.git" "9 days ago"
mkdir -p "$A/bind-x" "$A/run-nested-mnt/sub"; echo x > "$A/bind-x/f"; echo x > "$A/run-nested-mnt/sub/f"; old "$A/bind-x" "9 days ago"; old "$A/run-nested-mnt" "9 days ago"
# names with a glob character: a dir path used as a find -path pattern would match the nested repo's .git and prune it
mkdir -p "$A/run-*/sub/c/.git"; echo "ref: refs/heads/main" > "$A/run-*/sub/c/.git/HEAD"; old "$A/run-*" "9 days ago"
clone "$A" 'cr-*' 'closed\n'; mkdir -p "$A/cr-*/vendor/lib/.git"; echo "ref: refs/heads/main" > "$A/cr-*/vendor/lib/.git/HEAD"; old "$A/cr-*" "3 days ago"
mkdir -p "$A/run-nested-bare/sub/remote.git/objects" "$A/run-nested-bare/sub/remote.git/refs" "$A/run-nested-bare-noext/x/store/objects" "$A/run-nested-bare-noext/x/store/refs"
echo "ref: refs/heads/main" > "$A/run-nested-bare/sub/remote.git/HEAD"; echo "ref: refs/heads/main" > "$A/run-nested-bare-noext/x/store/HEAD"
old "$A/run-nested-bare" "9 days ago"; old "$A/run-nested-bare-noext" "9 days ago"
mkdir -p "$A/run 1/sub" "$A/bare-child.git/objects" "$A/bare-child.git/refs" "$A/run-nested-repo/x/.git"; echo x > "$A/run 1/f"; echo "ref: refs/heads/main" > "$A/bare-child.git/HEAD"; echo "ref: refs/heads/main" > "$A/run-nested-repo/x/.git/HEAD"
old "$A/run 1" "9 days ago"; old "$A/bare-child.git" "9 days ago"; old "$A/run-nested-repo" "9 days ago"
printf '%s\n' "36 35 0:30 / $A/bind-x rw - tmpfs tmpfs rw" "37 35 0:31 / $A/run-nested-mnt/sub rw - tmpfs tmpfs rw" "38 35 0:32 / $A/run\\0401 rw - tmpfs tmpfs rw" > "$base/t$n/mountinfo"; export CM_SCRATCH_MOUNTINFO="$base/t$n/mountinfo"
nlname=$'run-nl\nWOULD-REMOVE run etc-forged'; mkdir "$A/$nlname"; echo x > "$A/$nlname/f"; old "$A/$nlname" "9 days ago"
mkdir -p "$A/run-unreadable/locked"; echo x > "$A/run-unreadable/locked/f"; old "$A/run-unreadable" "9 days ago"; chmod 000 "$A/run-unreadable/locked"
mkdir "$B/run-b-old"; echo x > "$B/run-b-old/f"; old "$B/run-b-old" "4 days ago"
mkdir "$base/t$n/sibling"; echo x > "$base/t$n/sibling/f"; old "$base/t$n/sibling" "9 days ago"

dry="$(bash "$S" 2>&1)"; rc=$?; out="$dry"
[ "$rc" = 0 ] && ok "dry-run exits 0" || bad "dry-run rc=$rc"
for d in "$A"/* "$A"/.[!.]* "$B"/*; do [ -e "$d" ] || bad "dry-run removed $d"; done
[ ! -e "$base/t$n/log" ] && ok "dry-run writes no log" || bad "dry-run wrote a log"
want "dry: all-closed clone listed with size" "^WOULD-REMOVE clone .*cr-merged CLOSED, [0-9]+K, older than 24h"
want "dry: clone in the second root listed"  "^WOULD-REMOVE clone .*b/cr-b-merged CLOSED"
want "dry: old run dir listed"               "^WOULD-REMOVE run .*run-old not a clone, [0-9]+K"
want "dry: run dir in the second root listed" "^WOULD-REMOVE run .*b/run-b-old "
want "dry: name number closed, head has no PR" "^WOULD-REMOVE clone .*cr-pr7-name CLOSED"
want "dry: open PR kept"                     "^KEEP clone .*cr-open pr state: OPEN"
want "dry: one open PR among closed kept"    "^KEEP clone .*cr-mixed pr state: OPEN"
want "dry: open PR by name number kept"      "^KEEP clone .*cr-pr8-name pr state: OPEN"
want "dry: name-number lookup failure kept (head closed)" "^KEEP clone .*cr-pr9-name pr state: lookup-failed"
want "dry: closed but young kept"            "^KEEP clone .*cr-young changed within 24h"
want "dry: no PR for head kept"              "^KEEP clone .*cr-nopr pr state: no-pr-for-head"
want "dry: gh failure kept"                  "^KEEP clone .*cr-lookup pr state: lookup-failed"
want "dry: no origin kept"                   "^KEEP clone .*cr-noorigin pr state: no-origin"
want "dry: non-GitHub origin kept"           "^KEEP clone .*cr-notgh pr state: origin-not-github"
want "dry: clone with linked worktrees refused" "^REFUSE - .*cr-linked holds a worktree"
want "dry: repo backing a worktree, nested, refused" "^REFUSE - .*run-holds-backing holds a worktree"
want "dry: bare repo backing a worktree refused" "^REFUSE - .*bare-backing.git holds a worktree"
want "dry: bind-mount dir refused (mountinfo)" "^REFUSE - .*bind-x is or holds a mount point"
want "dry: dir holding a mount refused (mountinfo)" "^REFUSE - .*run-nested-mnt is or holds a mount point"
want "dry: kernel-escaped mount target decoded ('run 1' as run\\0401)" "^REFUSE - .*run\\\\ 1 is or holds a mount point"
want "dry: bare repo child refused"            "^REFUSE - .*bare-child.git bare repo"
want "dry: run dir holding a repo refused"     "^REFUSE - .*run-nested-repo run dir holds a git repo"
want "dry: run dir holding a nested bare repo (.git suffix) refused" "^REFUSE - .*run-nested-bare run dir holds a git repo"
want "dry: run dir holding a nested bare repo (no suffix) refused"   "^REFUSE - .*run-nested-bare-noext run dir holds a git repo"
want "dry: run dir with a * in its name holding a nested clone refused" "^REFUSE - .*/a/run-\\\\\\* run dir holds a git repo"
want "dry: closed clone with a * in its name holding a nested repo refused" "^REFUSE - .*/a/cr-\\\\\\* clone holds another repo"
want "dry: closed clone holding a nested repo refused"        "^REFUSE - .*cr-closed-nested clone holds another repo"
want "dry: closed clone holding a nested bare repo refused"   "^REFUSE - .*cr-closed-nested-bare clone holds another repo"
if grep -q '^WOULD-REMOVE run etc-forged' <<<"$dry"; then bad "newline in a name forged a dry-run line"; else ok "newline in a name cannot forge a dry-run line"; fi
want "dry: 30h run dir kept"                 "^KEEP run .*run-30h changed within 48h"
want "dry: fresh file inside keeps old dir"  "^KEEP run .*run-fresh-inside changed within 48h"
want "dry: gate-* refused"                   "^REFUSE - .*gate-old gate, evidence or claude-\* dir"
want "dry: evidence refused"                 "^REFUSE - .*evidence-old gate, evidence or claude-\* dir"
want "dry: claude-* refused"                 "^REFUSE - .*/a/claude-1000 gate, evidence or claude-\* dir"
want "dry: .gate-tmp refused (gate- not at the start)" "^REFUSE - .*\.gate-tmp gate, evidence or claude-\* dir"
want "dry: GATE-X refused (case)"            "^REFUSE - .*GATE-X gate, evidence or claude-\* dir"
want "dry: mount point refused"              "^REFUSE - .*mnt-x-old mount point"
want "dry: dir holding gate-* refused"       "^REFUSE - .*holds-gate holds a worktree"
want "dry: worktree four levels down refused" "^REFUSE - .*run-deep-wt holds a worktree"
want "dry: gate dir five levels down refused" "^REFUSE - .*run-deep-gate holds a worktree"
want "dry: unreadable tree refused"          "^REFUSE - .*run-unreadable holds a worktree, gate or evidence dir, or is unreadable"
want "dry: worktree refused"                 "^REFUSE - .*wt-old worktree"
want "dry: summary line"                     "^SUMMARY would-remove=6 removed=0 keep=[0-9]+ refuse=[0-9]+ failed=0"
grep -q "repos/o/r/commits/[0-9a-f]\{40\}/pulls --paginate" "$GH_LOG" && ok "gh asked about the clone's own origin and head, all pages" || bad "gh calls: $(cat "$GH_LOG")"

bash "$S" --apply >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "apply exits 0" || bad "apply rc=$rc"
for d in "$A/cr-merged" "$A/cr-pr7-name" "$B/cr-b-merged" "$A/run-old" "$B/run-b-old"; do [ ! -e "$d" ] && ok "apply removed ${d##*/}" || bad "apply left $d"; done
for d in run-holds-backing bare-backing.git bind-x run-nested-mnt "run 1" bare-child.git run-nested-repo run-nested-bare run-nested-bare-noext cr-closed-nested cr-closed-nested-bare 'run-*' 'cr-*'; do [ -d "$A/$d" ] && ok "apply kept $d" || bad "apply removed $d"; done
[ -f "$A/run-holds-backing/sub/repo/.git/worktrees/w1/gitdir" ] && ok "backing repo contents intact" || bad "backing repo lost"
for d in cr-open cr-mixed cr-young cr-nopr cr-lookup cr-noorigin cr-notgh cr-pr8-name cr-pr9-name cr-linked run-30h run-fresh-inside gate-old evidence-old holds-gate claude-1000 wt-old .gate-tmp GATE-X mnt-x-old run-deep-wt run-deep-gate run-unreadable; do
  [ -d "$A/$d" ] && ok "apply kept $d" || bad "apply removed $d"
done
[ -f "$A/run-deep-wt/a/b/c/wt/.git" ] && [ -f "$A/run-deep-gate/a/b/c/d/gate-deep/f" ] && ok "deep worktree and gate dir contents intact" || bad "deep contents lost"
[ -d "$base/t$n/sibling" ] && ok "apply left a dir outside the roots" || bad "apply removed the sibling"
grep -q "REMOVED clone .*cr-merged" "$base/t$n/log" && grep -q "REMOVED run .*run-old" "$base/t$n/log" && ok "apply logged what it removed" || bad "log: $(cat "$base/t$n/log" 2>&1)"
second="$(bash "$S" --apply 2>&1)"; grep -q "^REMOVED" <<<"$second" && bad "second apply removed more" || ok "second apply is a no-op"
chmod 755 "$A/run-unreadable/locked"

# ---- ctime: an old mtime that was set after the fact (cp -p, tar) does not hide a recent change
new_roots; export CM_SCRATCH_NOW=$((real_now + 3600)); AGE_NOW=$CM_SCRATCH_NOW
mkdir "$A/run-ctime"; echo x > "$A/run-ctime/f"; old "$A/run-ctime" "5 days ago"   # mtime 5 days old, ctime = real_now
out="$(bash "$S" 2>&1)"
want "ctime inside the floor keeps a backdated mtime" "^KEEP run .*run-ctime changed within 48h"
unset AGE_NOW; export CM_SCRATCH_NOW="$NOW"

# ---- regression for the pinned rm: a racing writer swaps the ROOT for a symlink after the age check
new_roots; unset CM_SCRATCH_MOUNTINFO
mkdir -p "$base/t$n/elsewhere/kid" "$base/t$n/swapA/kid"; echo precious > "$base/t$n/elsewhere/kid/f"; echo x > "$base/t$n/swapA/kid/f"
old "$base/t$n/swapA/kid" "9 days ago"; old "$base/t$n/elsewhere" "9 days ago"
out="$(CM_SCRATCH_ROOTS="$base/t$n/swapA" SWAP_ROOT="$base/t$n/swapA" SWAP_TO="$base/t$n/elsewhere" bash "$S" --apply 2>&1)"
[ -f "$base/t$n/elsewhere/kid/f" ] && ok "root swapped for a symlink: the outside dir survives" || bad "outside dir was deleted through the swapped root"
want "root swap: reported FAILED, not REMOVED" "^FAILED run .*kid "

echo; [ "$fails" = 0 ] && echo "all ok" || echo "$fails failed"
exit $((fails > 0))
