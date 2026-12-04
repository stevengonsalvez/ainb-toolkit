#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# research-salvage.sh + salv3.sh research step: fixture git repos in a mktemp dir, a local bare repo as plugly-research,
# an ssh-signed commit key, no network. Asserts: a worktree with no research or spec file files nothing and clones
# nothing; a dry run copies nothing; one research and one spec file land under dated names with INDEX rows and a signed
# commit pushed to main; a re-run adds no file, row or commit; changed content under the same name gets -2; a
# secret-shaped file blocks the whole copy (exit 3, the value never printed); a signing failure and a rejected push
# fail without an unsigned commit, and a re-run after the push is fixed finishes the job; a symlink is skipped;
# salv3.sh reports research=filed|none|blocked|skipped and exits 1 on a block.
#
#   scripts/test/research-salvage.sh        # exit 0 when every case passes
set -uo pipefail
SD="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-research.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
command -v ssh-keygen >/dev/null 2>&1 || { echo "skip: ssh-keygen needed to sign the test commits"; exit 0; }
if ! tar --version 2>/dev/null | grep -q GNU; then echo "skip: GNU tar needed (salv3.sh)"; exit 0; fi
export HOME="$ROOT/home" CM_HOME="$ROOT/cm" GIT_CONFIG_GLOBAL="$ROOT/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
mkdir -p "$HOME"
ssh-keygen -q -t ed25519 -N '' -f "$ROOT/signkey" >/dev/null || { echo "cannot make a signing key" >&2; exit 1; }
printf '[user]\n\tname = Fixture\n\temail = fixture@example.com\n\tsigningkey = %s\n[gpg]\n\tformat = ssh\n[init]\n\tdefaultBranch = main\n' "$ROOT/signkey" > "$GIT_CONFIG_GLOBAL"
export CM_RESEARCH_REPO="$ROOT/research-origin.git" CM_RESEARCH_CLONE="$ROOT/research-clone"
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want '$3' got '$2'"; fail=1; fi; }
# shellcheck source=/dev/null
. "$SD/secret-shape.sh"
# shellcheck source=/dev/null
. "$SD/research-salvage.sh"

# plugly-research stand-in (INDEX.md in the real repo's shape)
git init -q --bare "$CM_RESEARCH_REPO"
git clone -q "$CM_RESEARCH_REPO" "$ROOT/seed" 2>/dev/null
( cd "$ROOT/seed" && mkdir research specs && : > research/.keep && : > specs/.keep \
  && printf '# Index\n\nOne row per document. Newest first.\n\n| Date | Title | Source | Tags |\n|------|-------|--------|------|\n| 2026-12-03 | [Old](research/2026-12-03_old.md) | https://example.com/1 | old |\n' > INDEX.md \
  && git add -A && git -c commit.gpgsign=false commit -q -m seed && git push -q origin main )
origin_count() { git -C "$CM_RESEARCH_REPO" rev-list --count main; }
origin_has() { git -C "$CM_RESEARCH_REPO" cat-file -e "main:$1" 2>/dev/null && echo yes || echo no; }

# a lane worktree: a repo on branch lane-x with a committed research file and an untracked spec
mklane() { # <dir>
  git init -q "$1" && mkdir -p "$1/.agents/research" "$1/.agents/plans"
  ( cd "$1" && git checkout -q -b lane-x && printf 'x\n' > a.txt && git add a.txt && git commit -q -m init )
}
W="$ROOT/lane"; mklane "$W"
printf -- '---\ndate: 2026-12-04\ntitle: "Front"\nsource: https://github.com/o/r/issues/7\ntags: [alpha, beta]\n---\n\n# Salvage Research Title\n\nbody one\n' > "$W/.agents/research/notes-a.md"
printf '# The Spec | with a pipe\n\nspec body\n' > "$W/.agents/plans/thing-spec.md"
printf 'not a spec\n' > "$W/.agents/plans/plain-plan.md"
E="$ROOT/empty"; mklane "$E"

# no files: nothing cloned, nothing pushed
OUT="$(research_salvage --apply "$E")"; RC=$?
check "no research files: exit 0" "$RC" "0"
check "no research files: line" "${OUT#RESEARCH * }" "none"
check "no research files: no clone made" "$([ -e "$CM_RESEARCH_CLONE" ] && echo yes || echo no)" "no"

# dry run
OUT="$(research_salvage "$W")"; RC=$?
check "dry run: exit 0" "$RC" "0"
check "dry run: counts the files" "$(printf '%s' "$OUT" | grep -c 'would-copy=2')" "1"
check "dry run: no clone made" "$([ -e "$CM_RESEARCH_CLONE" ] && echo yes || echo no)" "no"

# apply
BEFORE="$(origin_count)"
OUT="$(research_salvage --apply "$W")"; RC=$?
check "apply: exit 0" "$RC" "0"
check "apply: two new files" "$(printf '%s' "$OUT" | grep -c 'ok new=2 skipped=0')" "1"
check "apply: one commit pushed" "$(( $(origin_count) - BEFORE ))" "1"
TODAY="$(date -u +%Y-%m-%d)"
RF="research/${TODAY}_notes-a.md"; SF="specs/${TODAY}_thing.md"; SF2="specs/${TODAY}_thing-spec.md"
check "apply: research file in research/" "$(origin_has "$RF")" "yes"
check "apply: spec file in specs/" "$([ "$(origin_has "$SF")" = yes ] || [ "$(origin_has "$SF2")" = yes ] && echo yes || echo no)" "yes"
check "apply: a non-spec plan is not copied" "$(git -C "$CM_RESEARCH_REPO" ls-tree -r --name-only main | grep -c plain-plan)" "0"
check "apply: the commit is signed" "$(git -C "$CM_RESEARCH_REPO" cat-file commit main | grep -c '^gpgsig')" "1"
IDX="$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md)"
check "apply: INDEX has the research row (title, branch, issue, tags)" \
  "$(printf '%s\n' "$IDX" | grep -c "^| ${TODAY} | \[Salvage Research Title\](${RF}) | branch lane-x (https://github.com/o/r/issues/7) | alpha, beta |$")" "1"
check "apply: INDEX row for the spec, pipe in the title made safe" "$(printf '%s\n' "$IDX" | grep -c '\[The Spec   with a pipe\](specs/')" "1"
check "apply: new rows sit above the old row" "$(printf '%s\n' "$IDX" | grep -n 'Old\]' | cut -d: -f1 | awk '{ print ($1 > 8) ? "below" : "above" }')" "below"
check "apply: the old row is kept" "$(printf '%s\n' "$IDX" | grep -c '^| 2026-12-03 | \[Old\]')" "1"
check "apply: source file bytes unchanged" "$(git -C "$CM_RESEARCH_REPO" show "main:$RF" | cmp -s - "$W/.agents/research/notes-a.md" && echo same)" "same"

# re-run: no duplicates
C1="$(origin_count)"; ROWS1="$(printf '%s\n' "$IDX" | grep -c '^| ')"
OUT="$(research_salvage --apply "$W")"; RC=$?
check "re-run: exit 0, nothing new" "$RC:$(printf '%s' "$OUT" | grep -c 'ok new=0 skipped=2 commit=none')" "0:1"
check "re-run: no new commit" "$(origin_count)" "$C1"
check "re-run: no new INDEX row" "$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -c '^| ')" "$ROWS1"

# changed content under the same name: -2
printf 'body two\n' >> "$W/.agents/research/notes-a.md"
OUT="$(research_salvage --apply "$W")"; RC=$?
check "changed content: exit 0, one new" "$RC:$(printf '%s' "$OUT" | grep -c 'ok new=1 skipped=1')" "0:1"
check "changed content: -2 suffix" "$(origin_has "research/${TODAY}_notes-a-2.md")" "yes"
check "changed content: first copy untouched" "$(git -C "$CM_RESEARCH_REPO" show "main:$RF" | grep -c 'body two')" "0"

# a symlink is not followed
ln -s /etc/hostname "$W/.agents/research/link.md"
OUT="$(research_salvage --apply "$W")"
check "symlink: skipped, nothing new, exit 0" "$(printf '%s' "$OUT" | grep -c 'ok new=0 skipped=2')" "1"
check "symlink: not filed" "$(git -C "$CM_RESEARCH_REPO" ls-tree -r --name-only main | grep -c link)" "0"
rm -f "$W/.agents/research/link.md"

# secret-shaped: the whole copy is blocked, the value is never printed
S="$ROOT/secretlane"; mklane "$S"
TOK="gh""p_$(printf 'a1B2c3D4e5F6g7H8i9J0%.0s' 1 2)"
printf '# Clean one\n\nfine\n' > "$S/.agents/research/clean.md"
printf '# Leaky\n\ntoken %s here\n' "$TOK" > "$S/.agents/research/leaky.md"
C2="$(origin_count)"
OUT="$(research_salvage --apply "$S" 2>&1)"; RC=$?
check "secret: exit 3" "$RC" "3"
check "secret: BLOCKED line names the file" "$(printf '%s' "$OUT" | grep -c 'BLOCKED secret-shaped: .agents/research/leaky.md$')" "1"
check "secret: value never printed" "$(printf '%s' "$OUT" | grep -c "$TOK")" "0"
check "secret: the clean file is not filed either" "$(origin_has "research/${TODAY}_clean.md")" "no"
check "secret: origin untouched" "$(origin_count)" "$C2"
check "secret: dry run blocks too" "$(research_salvage "$S" >/dev/null 2>&1; echo $?)" "3"

# a mixed-case token with one dash in it (no vendor prefix) is still blocked; kebab slugs and rulers are not
P="$ROOT/probe"; mklane "$P"
printf '# Probe\n\nclient_secret %s\n' "Q7xK2mP9vL4nR8tW1yB5cJ3h-F6gD0sA2zE7uN4kM9pX1qV" > "$P/.agents/research/probe.md"
OUT="$(research_salvage --apply "$P" 2>&1)"; RC=$?
check "dashed mixed-case token: blocked" "$RC:$(printf '%s' "$OUT" | grep -c 'BLOCKED secret-shaped: .agents/research/probe.md')" "3:1"
check "dashed mixed-case token: value not printed" "$(printf '%s' "$OUT" | grep -c 'Q7xK2mP9')" "0"
printf '# Probe\n\nsee a-very-long-kebab-case-slug-that-names-a-research-note-about-secret-handling-in-teardown\n\n------------------------------------------------------------\n' > "$P/.agents/research/probe.md"
check "kebab slug and ruler: not blocked" "$(research_salvage "$P" >/dev/null 2>&1; echo $?)" "0"

# a symlinked research dir is not followed; a newline in a file name cannot break the INDEX row
L="$ROOT/linklane"; mklane "$L"; rmdir "$L/.agents/research"; mkdir "$ROOT/elsewhere"; printf '# Else\n' > "$ROOT/elsewhere/else.md"; ln -s "$ROOT/elsewhere" "$L/.agents/research"
OUT="$(research_salvage --apply "$L" 2>&1)"; RC=$?
check "symlinked research dir: FAILED, never a silent none" "$RC:$(printf '%s' "$OUT" | grep -c 'FAILED .agents/research is a symlink')" "1:1"
L2="$ROOT/linklane2"; mklane "$L2"; printf '# Real note\n\nx\n' > "$L2/.agents/research/real.md"; rmdir "$L2/.agents/plans"; ln -s "$ROOT/elsewhere" "$L2/.agents/plans"
OUT="$(research_salvage --apply "$L2" 2>&1)"; RC=$?
check "symlinked plans dir next to a real research file: FAILED, note not dropped" "$RC:$(printf '%s' "$OUT" | grep -c 'FAILED .agents/plans is a symlink')" "1:1"
N="$ROOT/nllane"; mklane "$N"; printf '# Odd name\n\nx\n' > "$N/.agents/research/$(printf 'odd\nname.md')"
OUT="$(research_salvage --apply "$N" 2>&1)"
check "newline in a file name: filed under a clean name" "$(printf '%s' "$OUT" | grep -c 'ok new=1')" "1"
check "newline in a file name: INDEX table intact" "$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -v '^|' | grep -c 'name')" "0"

# a secret-shaped FILE NAME is blocked too, and never printed
SN="$ROOT/namelane"; mklane "$SN"; printf '# Fine body\n\nx\n' > "$SN/.agents/research/${TOK}.md"
OUT="$(research_salvage --apply "$SN" 2>&1)"; RC=$?
check "secret-shaped file name: blocked, value not printed" "$RC:$(printf '%s' "$OUT" | grep -c 'file name of file 1'):$(printf '%s' "$OUT" | grep -c "$TOK")" "3:1:0"
# a front matter title cannot add a link to the INDEX row
FM="$ROOT/fmlane"; mklane "$FM"; printf -- '---\ntitle: Report](https://example.org) [More\n---\n\nno heading here\n' > "$FM/.agents/research/fm.md"
research_salvage --apply "$FM" >/dev/null 2>&1
check "front matter title: brackets escaped in the INDEX row" "$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -c 'Report\\\](https://example.org) \\\[More')" "1"
# a matching but IGNORED file in the clone is not proof of filing
echo "research/*_ign.md" >> "$CM_RESEARCH_CLONE/.git/info/exclude"
printf '# Ign\n\nsame\n' > "$CM_RESEARCH_CLONE/research/${TODAY}_ign.md"
IG="$ROOT/ignlane"; mklane "$IG"; printf '# Ign\n\nsame\n' > "$IG/.agents/research/ign.md"
check "ignored clone file: still filed (new=1)" "$(research_salvage --apply "$IG" 2>&1 | grep -c 'ok new=1 skipped=0')" "1"
# a clone of another repo, and a foreign commit ahead of origin/main, are refused
git init -q --bare "$ROOT/other.git"; git clone -q "$ROOT/other.git" "$ROOT/other-clone" 2>/dev/null
( cd "$ROOT/other-clone" && git -c commit.gpgsign=false commit -q --allow-empty -m x && git push -q origin HEAD:main ) >/dev/null 2>&1
OUT="$(research_salvage --apply --clone "$ROOT/other-clone" "$IG" 2>&1)"; RC=$?
check "clone of another repo: refused" "$RC:$(printf '%s' "$OUT" | grep -c 'is not a clone of')" "1:1"
git -C "$CM_RESEARCH_CLONE" -c commit.gpgsign=false commit -q --allow-empty -m "local foreign"
OUT="$(research_salvage --apply "$IG" 2>&1)"; RC=$?
check "foreign commit ahead of origin/main: refused" "$RC:$(printf '%s' "$OUT" | grep -c 'did not make')" "1:1"
git -C "$CM_RESEARCH_CLONE" reset -q --hard origin/main

# a token on line 1 followed by a huge file is still blocked (a here-string, not a pipe: pipefail must not read a match as clean)
BG="$ROOT/biglane"; mklane "$BG"
{ printf '# Big\n\ntoken %s\n' "$TOK"; i=0; while [ "$i" -lt 30000 ]; do echo "plain prose line number $i here"; i=$((i + 1)); done; } > "$BG/.agents/research/big.md"
check "large file, token first: blocked" "$(research_salvage "$BG" >/dev/null 2>&1; echo $?)" "3"
# a push url that differs from the fetch url is refused (the push could land in another repo)
git -C "$CM_RESEARCH_CLONE" remote set-url --push origin "$ROOT/other.git"
OUT="$(research_salvage --apply "$IG" 2>&1)"; RC=$?
check "different push url: refused" "$RC:$(printf '%s' "$OUT" | grep -c 'is not a clone of')" "1:1"
git -C "$CM_RESEARCH_CLONE" config --unset-all remote.origin.pushurl
# an unsigned commit with our subject and a body line that starts with gpgsig is still foreign
git -C "$CM_RESEARCH_CLONE" -c commit.gpgsign=false commit -q --allow-empty -m "docs(research): salvage 1 file(s) from lane x" -m "gpgsig fake"
OUT="$(research_salvage --apply "$IG" 2>&1)"; RC=$?
check "unsigned commit faking a gpgsig body line: refused" "$RC:$(printf '%s' "$OUT" | grep -c 'did not make')" "1:1"
git -C "$CM_RESEARCH_CLONE" reset -q --hard origin/main
# an ignore rule that swallows the new note: the INDEX-only commit must not pass for success
echo "research/*_ignall*" >> "$CM_RESEARCH_CLONE/.git/info/exclude"
IA="$ROOT/ignalllane"; mklane "$IA"; printf '# Ignall\n\nx\n' > "$IA/.agents/research/ignall.md"
C5="$(origin_count)"
OUT="$(research_salvage --apply "$IA" 2>&1)"; RC=$?
check "note ignored by the clone's rules: FAILED, nothing pushed" "$RC:$(printf '%s' "$OUT" | grep -c 'git add failed'):$(( $(origin_count) - C5 ))" "1:1:0"
sed -i '/ignall/d' "$CM_RESEARCH_CLONE/.git/info/exclude"; rm -f "$CM_RESEARCH_CLONE"/research/*_ignall*
git -C "$CM_RESEARCH_CLONE" status --porcelain | grep -q . && git -C "$CM_RESEARCH_CLONE" reset -q --hard HEAD
# an unreadable source dir is a failure, not "none"
if [ "$(id -u)" != 0 ]; then
  UR="$ROOT/unreadlane"; mklane "$UR"; printf '# U\n\nx\n' > "$UR/.agents/research/u.md"; chmod 000 "$UR/.agents/research"
  OUT="$(research_salvage --apply "$UR" 2>&1)"; RC=$?
  chmod 755 "$UR/.agents/research"
  check "unreadable research dir: FAILED, not none" "$RC:$(printf '%s' "$OUT" | grep -c 'cannot be read')" "1:1"
fi
# a detached HEAD worktree whose directory name is secret-shaped: the published label is scanned
DT="$ROOT/$TOK"; mklane "$DT"; printf '# Detached\n\nx\n' > "$DT/.agents/research/d.md"; git -C "$DT" checkout -q --detach
OUT="$(research_salvage --apply "$DT" 2>&1)"; RC=$?
check "detached worktree with a secret-shaped dir name: blocked" "$RC:$(printf '%s' "$OUT" | grep -c '(branch name)')" "3:1"
check "detached worktree: the secret-shaped dir name is not printed" "$(printf '%s' "$OUT" | grep -c "$TOK")" "0"
# a title that ends in a backslash cannot close the link label early
BS="$ROOT/bslane"; mklane "$BS"; printf -- '---\ntitle: A\\](https://example.invalid)\n---\n\nbody\n' > "$BS/.agents/research/bs.md"
research_salvage --apply "$BS" >/dev/null 2>&1
check "backslash-bracket title: both escaped in the INDEX row" "$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -cF '[A\\\](https://example.invalid)](research/')" "1"

# a scanner error (grep exits 2) is a hit, never a clean result
mkdir -p "$ROOT/stubbin"; printf '#!/bin/sh\nexit 2\n' > "$ROOT/stubbin/grep"; chmod +x "$ROOT/stubbin/grep"
check "grep error during the scan: blocked, not clean" "$( (PATH="$ROOT/stubbin:$PATH"; research_salvage "$P" >/dev/null 2>&1; echo $?) )" "3"
# a failed sed in the scan preprocessing (the 40-hex blanking, the kebab blanking) is a hit, never an empty clean text
mkdir -p "$ROOT/sedbin"; printf '#!/bin/sh\nexit 2\n' > "$ROOT/sedbin/sed"; chmod +x "$ROOT/sedbin/sed"
check "sed failure during the scan: blocked, not clean" "$( (PATH="$ROOT/sedbin:$PATH"; research_salvage "$P" >/dev/null 2>&1; echo $?) )" "3"
check "sed failure: secret_shaped reads plain text as a hit" "$( (PATH="$ROOT/sedbin:$PATH"; secret_shaped 'plain words' && echo hit || echo clean) )" "hit"
check "sed failure: secret_shaped_prefix reads plain text as a hit" "$( (PATH="$ROOT/sedbin:$PATH"; secret_shaped_prefix 'plain words' && echo hit || echo clean) )" "hit"
mkdir -p "$ROOT/trbin"; printf '#!/bin/sh\nexit 2\n' > "$ROOT/trbin/tr"; chmod +x "$ROOT/trbin/tr"
check "tr failure in the phrase check: a hit, not clean" "$( (PATH="$ROOT/trbin:$PATH"; secret_shaped_prefix 'plain words' && echo hit || echo clean) )" "hit"
# an empty first listing: a note that shows up before the second listing is not "none"
E2="$ROOT/empty2"; mklane "$E2"
OUT="$( (eval "$(declare -f _rs_count_notes | sed '1s/_rs_count_notes/_rs_real_count/')"
  _rs_count_notes() { printf '# Late\n\nx\n' > "$E2/.agents/research/late.md"; _rs_real_count "$@"; }
  research_salvage --apply "$E2" 2>&1; echo "rc=$?") )"
check "note appears after an empty first listing: FAILED, not none" "$(printf '%s' "$OUT" | grep -c 'FAILED a note appeared')/$(printf '%s' "$OUT" | grep -c ' none')/$(printf '%s' "$OUT" | grep -c 'rc=1')" "1/0/1"
# a TERM while the clone is still being validated must not reset a clone this run has not yet proven clean
research_salvage --apply "$W" >/dev/null 2>&1   # make sure the clone exists
printf 'user work\n' > "$CM_RESEARCH_CLONE/user-notes.txt"
mkdir -p "$ROOT/termbin"; REALGIT="$(command -v git)"
printf '#!/bin/sh\ncase " $* " in *" status "*) kill -TERM "$(cut -d" " -f1 "$CM_RESEARCH_CLONE.lock/owner")"; sleep 2 ;; esac\nexec "%s" "$@"\n' "$REALGIT" > "$ROOT/termbin/git"; chmod +x "$ROOT/termbin/git"
TW="$ROOT/termlane"; mklane "$TW"; printf '# Term note\n\nx\n' > "$TW/.agents/research/term.md"
( PATH="$ROOT/termbin:$PATH"; research_salvage --apply "$TW" >/dev/null 2>&1 )
check "TERM before the clone is proven clean: the user's file survives" "$([ -f "$CM_RESEARCH_CLONE/user-notes.txt" ] && echo kept || echo wiped)" "kept"
check "TERM before the clone is proven clean: the lock is freed" "$([ -e "$CM_RESEARCH_CLONE.lock" ] && echo held || echo free)" "free"
rm -f "$CM_RESEARCH_CLONE/user-notes.txt"
# a scan that cannot make a temp file (a read-only or missing TMPDIR) must not read a 200 KB phrase as clean
# The scan predicates read no here-string, here-document or process substitution: each needs a temp file or fd, and a failed
# redirection skips the command silently (read as "no match"). Static check, because bash falls back to /tmp when TMPDIR is
# read-only, so the runtime cases below only bite on a host whose /tmp is unwritable.
check "scan scripts: no here-string, here-document or process substitution" "$(cat "$SD/secret-shape.sh" "$SD/research-salvage.sh" | grep -v '^[[:space:]]*#' | grep -c '<<\|< <(')" "0"
mkdir -p "$ROOT/ro-tmp"; chmod 555 "$ROOT/ro-tmp"
BIG="$(printf 'password: Hunter2xyz9\n'; yes 'plain filler words here' | head -c 200000)"
check "read-only temp dir, password phrase in a big text: a hit" "$( (TMPDIR="$ROOT/ro-tmp"; secret_shaped_prefix "$BIG" && echo hit || echo clean) )" "hit"
BIGB="$(printf 'Bearer abcdefghij0123456789abcdef\n'; yes 'plain filler words here' | head -c 200000)"
check "read-only temp dir, Bearer token in a big text: a hit" "$( (TMPDIR="$ROOT/ro-tmp"; secret_shaped_prefix "$BIGB" && echo hit || echo clean) )" "hit"
BIGC="$(yes 'plain filler words here' | head -c 200000)"
check "read-only temp dir, a big clean text stays clean" "$( (TMPDIR="$ROOT/ro-tmp"; secret_shaped_prefix "$BIGC" && echo hit || echo clean) )" "clean"
# a NUL byte hides the text after it from a variable-based scan: such a note is blocked, nothing is filed
NL="$ROOT/nullane"; mklane "$NL"; printf 'label\0password: Hunter2xyz9\n' > "$NL/.agents/research/nul.md"
C9="$(origin_count)"
OUT="$(research_salvage --apply "$NL" 2>&1)"; RC=$?
check "NUL-bearing note: blocked (exit 3), nothing pushed" "$RC:$(( $(origin_count) - C9 ))" "3:0"
check "NUL-bearing note: the value is never printed" "$(printf '%s' "$OUT" | grep -c 'Hunter2xyz9')" "0"
check "NUL-bearing note: the dry run blocks too" "$(research_salvage "$NL" >/dev/null 2>&1; echo $?)" "3"
# a control character inside a heading is turned into a space in the INDEX, never deleted: the rendered cell is scanned too
TB="$ROOT/tablane"; mklane "$TB"; printf '# Password: Example\t123\n\nx\n' > "$TB/.agents/research/tab.md"
C11="$(origin_count)"
OUT="$(research_salvage --apply "$TB" 2>&1)"; RC=$?
check "tab inside a password-like heading: the row keeps the words apart, never joined" "$(( $(origin_count) - C11 ))/$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -c 'Example123')/$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -c 'Password: Example 123')" "1/0/1"
printf '# Title with a\ttab and bell\a only\n\nx\n' > "$TB/.agents/research/tab.md"
research_salvage --apply "$TB" >/dev/null 2>&1
check "control characters in a title become spaces in the INDEX row" "$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -c 'Title with a tab and bell  only')" "1"
# what is pushed is scanned as written. A file name turned into a credential shape by the slug conversion ('+' becomes '-')
GN="$ROOT/genname"; mklane "$GN"; printf '# Plain\n\nx\n' > "$GN/.agents/research/glpat+Example123.md"
C12="$(origin_count)"
OUT="$(research_salvage --apply "$GN" 2>&1)"; RC=$?
check "generated file name turns into a credential shape: refused, nothing pushed" "$RC:$(( $(origin_count) - C12 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD):$(printf '%s' "$OUT" | grep -c 'FAILED a generated file name looks like a credential')" "1:0:0:1"
check "generated file name: the dropped commit leaves the clone clean" "$(git -C "$CM_RESEARCH_CLONE" status --porcelain | wc -l | tr -d ' ')" "0"
rm -f "$GN/.agents/research/glpat+Example123.md"
# a cell extraction that fails at scan time and works at filing time cannot publish an unscanned row
TG="$ROOT/taglane"; mklane "$TG"; printf -- '---\ntags: [gh][p_Example123]\n---\n\n# Tagged\n\nx\n' > "$TG/.agents/research/tg.md"
C13="$(origin_count)"
OUT="$( (eval "$(declare -f _rs_tags_raw | sed '1s/_rs_tags_raw/_rs_real_tags/')"
  : > "$ROOT/tagcalls"
  _rs_tags_raw() { if [ -s "$ROOT/tagcalls" ]; then _rs_real_tags "$@"; else printf x > "$ROOT/tagcalls"; fi; }
  research_salvage --apply "$TG" 2>&1; echo "rc=$?") )"
check "tag extraction empty at scan time: the outgoing scan still refuses" "$(printf '%s' "$OUT" | grep -c 'FAILED what would be pushed')/$(( $(origin_count) - C13 ))/$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1/0/0"
# an unpushed commit from an earlier run that holds an unsafe row is scanned before its retry push, then dropped
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf 'old\n' > research/2026-12-04_stale-old.md && printf '| 2026-12-04 | [Password: Example123](research/2026-12-04_stale-old.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_stale-old.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
SC="$ROOT/stalecommit"; mklane "$SC"; printf '# Fresh clean note\n\nx\n' > "$SC/.agents/research/fresh-clean.md"
C14="$(origin_count)"
OUT="$(research_salvage --apply "$SC" 2>&1)"; RC=$?
check "unpushed commit with an unsafe row: refused and dropped, nothing pushed" "$RC:$(( $(origin_count) - C14 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD):$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -c 'Example123')" "1:0:0:0"
check "after the dropped commit, a re-run files the clean note" "$(research_salvage --apply "$SC" 2>&1 | grep -c 'ok new=1')" "1"
# a token-shaped query string in the archive url is refused and never printed
OUT="$(research_salvage --apply --repo 'https://example.invalid/r.git?t=ghp_abcdefghijklmnopqrstuvwxyz0123' "$E2" 2>&1)"; RC=$?
check "token in the url query: refused, not printed" "$RC:$(printf '%s' "$OUT" | grep -c 'carries a credential'):$(printf '%s' "$OUT" | grep -c ghp_abcdef)" "1:1:0"
UL="$ROOT/urllane"; mklane "$UL"; printf '# Url lane\n\nx\n' > "$UL/.agents/research/ul.md"
OUT="$(research_salvage --apply --repo 'https://example.invalid/ghp_abcdefghijklmnopqrstuvwxyz0123/r.git' "$UL" 2>&1)"; RC=$?
check "token in the url path: refused, not printed" "$RC:$(printf '%s' "$OUT" | grep -c 'carries a credential'):$(printf '%s' "$OUT" | grep -c ghp_abcdef)" "1:1:0"
# every outgoing commit is scanned on its own: a row one commit adds and a later commit removes is still pushed
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf 'old\n' > research/2026-12-04_add-remove.md && printf '| 2026-12-04 | [Password: Example123](research/2026-12-04_add-remove.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_add-remove.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" \
  && git rm -q research/2026-12-04_add-remove.md && sed '$d' INDEX.md > INDEX.md.t && mv INDEX.md.t INDEX.md && git add -- INDEX.md \
  && git commit -q -S -m "docs(research): salvage 0 file(s) from lane x" )
AR="$ROOT/addremove"; mklane "$AR"; printf '# Add remove fresh\n\nx\n' > "$AR/.agents/research/ar.md"
C15="$(origin_count)"
OUT="$(research_salvage --apply "$AR" 2>&1)"; RC=$?
check "row added by one commit, removed by the next: refused, dropped, nothing pushed" "$RC:$(( $(origin_count) - C15 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1:0:0"
# a binary-looking INDEX change (a NUL in the row) is read as text
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf '| 2026-12-04 | [Password: Example123](research/x.md) | b |\0 |\n' >> INDEX.md \
  && git add -- INDEX.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
BN="$ROOT/binlane"; mklane "$BN"; printf '# Bin fresh\n\nx\n' > "$BN/.agents/research/bn.md"
C16="$(origin_count)"
OUT="$(research_salvage --apply "$BN" 2>&1)"; RC=$?
check "NUL inside an INDEX row (binary diff): refused, dropped, nothing pushed" "$RC:$(( $(origin_count) - C16 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1:0:0"
# an ordinary note headed "Password:" is not a false positive once its row is rendered
PW="$ROOT/pwlane"; mklane "$PW"; printf '# Password:\nRotation notes\n' > "$PW/.agents/research/pw-rotation.md"
check "heading 'Password:' on a clean note: files" "$(research_salvage --apply "$PW" 2>&1 | grep -c 'ok new=1')" "1"
# an insteadOf rule that rewrites the archive url into one with a query string is refused before any clone or fetch
git config --file "$GIT_CONFIG_GLOBAL" "url.https://h.invalid/r.git?x=1.insteadOf" "$CM_RESEARCH_REPO"
IR="$ROOT/irlane"; mklane "$IR"; printf '# Rewrite lane\n\nx\n' > "$IR/.agents/research/ir.md"
OUT="$(research_salvage --apply "$IR" 2>&1)"; RC=$?
git config --file "$GIT_CONFIG_GLOBAL" --unset-all "url.https://h.invalid/r.git?x=1.insteadOf"
check "insteadOf to a url with a query: refused" "$RC:$(printf '%s' "$OUT" | grep -c 'after the host.s url rewrite rules')" "1:1"
check "after the rule is removed the note files" "$(research_salvage --apply "$IR" 2>&1 | grep -c 'ok new=1')" "1"
# a mixed-case name of about 31 characters is not pushed over the long-run rule by the date prefix added to it
SN="$ROOT/slugname"; mklane "$SN"; printf '# S1b spec\n\nx\n' > "$SN/.agents/plans/S1b-stored-dest-check-plan-spec.md"
check "31 character mixed-case spec name: dry run and apply agree, it files" "$(research_salvage "$SN" 2>&1 | grep -c 'scan clean')/$(research_salvage --apply "$SN" 2>&1 | grep -c 'ok new=1')" "1/1"
# a git read failure while scanning the outgoing commits keeps the commit (nothing pushed, nothing dropped): not a hit
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf 'keep\n' > research/2026-12-04_keep-me.md && printf '| 2026-12-04 | [Keep me](research/2026-12-04_keep-me.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_keep-me.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
mkdir -p "$ROOT/logbin"; printf '#!/bin/sh\ncase " $* " in *" log -m -p "*) exit 128 ;; esac\nexec "%s" "$@"\n' "$REALGIT" > "$ROOT/logbin/git"; chmod +x "$ROOT/logbin/git"
RE="$ROOT/readerr"; mklane "$RE"; printf '# Read error lane\n\nx\n' > "$RE/.agents/research/re.md"
C17="$(origin_count)"
OUT="$( (PATH="$ROOT/logbin:$PATH"; research_salvage --apply "$RE" 2>&1; echo "rc=$?") )"
check "git log fails while scanning the outgoing commits: refused, the commit is kept" "$(printf '%s' "$OUT" | grep -c 'FAILED cannot read what would be pushed')/$(printf '%s' "$OUT" | grep -c 'rc=1')/$(( $(origin_count) - C17 ))/$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1/1/0/2"
check "after the read error a re-run pushes the kept commits (note already in them)" "$(research_salvage --apply "$RE" 2>&1 | grep -c 'ok new=0 skipped=1')/$(( $(origin_count) - C17 ))" "1/2"
# a pending commit that holds a credential line in a note body: the diff's `+` marker must not hide it
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf 'Password: Example123\n' > research/2026-12-04_pending-body.md && printf '| 2026-12-04 | [Pending body](research/2026-12-04_pending-body.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_pending-body.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
PB="$ROOT/pendbody"; mklane "$PB"; printf '# Pending body fresh\n\nx\n' > "$PB/.agents/research/pb.md"
C18="$(origin_count)"
OUT="$(research_salvage --apply "$PB" 2>&1)"; RC=$?
check "pending commit with a password line in a note: refused, dropped, nothing pushed" "$RC:$(( $(origin_count) - C18 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1:0:0"
# the date substitution must not split a credential-shaped run that holds a date: a pending note with one
LONG="$(printf 'Qa7Lm9Xk2Zp4Rt6Wv8Yb1Nc3Hd5Jf')2026-12-04_$(printf 'Ge7Ks9Mu2Pq4Tx6Vz8Ab1Cd3Ef5Gh')"
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf '%s\n' "$LONG" > research/2026-12-04_pending-long.md && printf '| 2026-12-04 | [Pending long](research/2026-12-04_pending-long.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_pending-long.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
PL="$ROOT/pendlong"; mklane "$PL"; printf '# Pending long fresh\n\nx\n' > "$PL/.agents/research/pl.md"
C19="$(origin_count)"
OUT="$(research_salvage --apply "$PL" 2>&1)"; RC=$?
check "pending note with a long run that holds a date: refused, dropped, nothing pushed" "$RC:$(( $(origin_count) - C19 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1:0:0"
# an insteadOf rule to a url with a token in its PATH is refused before any clone or fetch
git config --file "$GIT_CONFIG_GLOBAL" "url.https://h.invalid/ghp_abcdefghijklmnopqrstuvwxyz0123/r.git.insteadOf" "$CM_RESEARCH_REPO"
IP="$ROOT/iplane"; mklane "$IP"; printf '# Path token lane\n\nx\n' > "$IP/.agents/research/ip.md"
OUT="$(research_salvage --apply "$IP" 2>&1)"; RC=$?
git config --file "$GIT_CONFIG_GLOBAL" --unset-all "url.https://h.invalid/ghp_abcdefghijklmnopqrstuvwxyz0123/r.git.insteadOf"
check "insteadOf to a url with a token in the path: refused, token not printed" "$RC:$(printf '%s' "$OUT" | grep -c 'after the host.s url rewrite rules'):$(printf '%s' "$OUT" | grep -c ghp_abcdef)" "1:1:0"
# a scanner failure while reading the outgoing rows is not a hit: the pending commit is kept, not dropped
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf 'fine\n' > research/2026-12-04_pending-fine.md && printf '| 2026-12-04 | [Pending fine](research/2026-12-04_pending-fine.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_pending-fine.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
REALSED="$(command -v sed)"; mkdir -p "$ROOT/rowsedbin"
printf '#!/bin/sh\ncase "$*" in *"(research|specs)"*) exit 2 ;; esac\nexec "%s" "$@"\n' "$REALSED" > "$ROOT/rowsedbin/sed"; chmod +x "$ROOT/rowsedbin/sed"
RS="$ROOT/rowsed"; mklane "$RS"; printf '# Row sed lane\n\nx\n' > "$RS/.agents/research/rs.md"
C20="$(origin_count)"
OUT="$( (PATH="$ROOT/rowsedbin:$PATH"; research_salvage --apply "$RS" 2>&1; echo "rc=$?") )"
check "scanner failure on the outgoing rows: refused, the commits are kept" "$(printf '%s' "$OUT" | grep -c 'FAILED cannot read what would be pushed')/$(( $(origin_count) - C20 ))/$([ "$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" -ge 1 ] && echo kept || echo dropped)" "1/0/kept"
check "after the scanner failure a re-run pushes the kept commits" "$(research_salvage --apply "$RS" 2>&1 | grep -c ' ok new=')/$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1/0"
# an added line that itself starts with '++ ' is content, not a diff header
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf '++ Password: Example123\n' > research/2026-12-04_plusplus.md && printf '| 2026-12-04 | [Plusplus](research/2026-12-04_plusplus.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_plusplus.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
PP="$ROOT/pluslane"; mklane "$PP"; printf '# Plus fresh\n\nx\n' > "$PP/.agents/research/pp.md"
C21="$(origin_count)"
OUT="$(research_salvage --apply "$PP" 2>&1)"; RC=$?
check "pending note line starting with '++ ': refused, dropped, nothing pushed" "$RC:$(( $(origin_count) - C21 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1:0:0"
# two clean notes are scanned apart: one ends with a bare 'Password:', the next starts with a word that has a digit
TW2="$ROOT/twonotes"; mklane "$TW2"; printf '# Alpha\n\nPassword:\n' > "$TW2/.agents/research/alpha.md"; printf 'Rotation2026 starts in January.\n' > "$TW2/.agents/research/beta.md"
check "two clean notes, the first ends in 'Password:': both file" "$(research_salvage --apply "$TW2" 2>&1 | grep -c 'ok new=2')" "1"
# a parenthetical title that looks like a link target does not hide its text from the row scan
( cd "$CM_RESEARCH_CLONE" && git checkout -q main && git merge -q --ff-only origin/main \
  && printf 'p\n' > research/2026-12-04_paren.md && printf '| 2026-12-04 | [Note (a/ Password: Example123)](research/2026-12-04_paren.md) | branch x | |\n' >> INDEX.md \
  && git add -- INDEX.md research/2026-12-04_paren.md && git commit -q -S -m "docs(research): salvage 1 file(s) from lane x" )
PA="$ROOT/parenlane"; mklane "$PA"; printf '# Paren fresh\n\nx\n' > "$PA/.agents/research/pa.md"
C22="$(origin_count)"
OUT="$(research_salvage --apply "$PA" 2>&1)"; RC=$?
check "title with an '(a/ ...)' parenthetical holding a password: refused, dropped, nothing pushed" "$RC:$(( $(origin_count) - C22 )):$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1:0:0"
# a space in a file name that becomes a credential shape once it is a slug is refused before git sees the path
SK="$ROOT/sklane"; mklane "$SK"; printf '# Plain\n\nx\n' > "$SK/.agents/research/sk ant-FakeValue123.md"
C23="$(origin_count)"
OUT="$(research_salvage --apply "$SK" 2>&1)"; RC=$?
check "generated name sk-ant-...: refused before git, nothing pushed, clone clean" "$RC:$(( $(origin_count) - C23 )):$(git -C "$CM_RESEARCH_CLONE" status --porcelain | wc -l | tr -d ' '):$(printf '%s' "$OUT" | grep -c 'FAILED a generated file name')" "1:0:0:1"
rm -f "$SK/.agents/research/sk ant-FakeValue123.md"
# a failed listing of the commits ahead (git rev-list exits 128) is not an empty list: refuse before any sync or reset
mkdir -p "$ROOT/revbin"; printf '#!/bin/sh\ncase " $* " in *" rev-list "*--count*) ;; *" rev-list "*) exit 128 ;; esac\nexec "%s" "$@"\n' "$REALGIT" > "$ROOT/revbin/git"; chmod +x "$ROOT/revbin/git"
RV="$ROOT/revlane"; mklane "$RV"; printf '# Rev note\n\nx\n' > "$RV/.agents/research/rv.md"
C10="$(origin_count)"
OUT="$( (PATH="$ROOT/revbin:$PATH"; research_salvage --apply "$RV" 2>&1; echo "rc=$?") )"
check "failed rev-list: refused, not read as nothing ahead" "$(printf '%s' "$OUT" | grep -c 'FAILED clone has a commit ahead')/$(printf '%s' "$OUT" | grep -c 'rc=1')/$(( $(origin_count) - C10 ))" "1/1/0"
# a host-wide pushInsteadOf rule must not send the push to another repo: refused before anything is filed or pushed
PI="$ROOT/pilane"; mklane "$PI"; printf '# Push redirect note\n\nx\n' > "$PI/.agents/research/pi.md"
C8="$(origin_count)"
git -C "$CM_RESEARCH_CLONE" config "url.$ROOT/pi-other.git.pushInsteadOf" "$CM_RESEARCH_REPO"
OUT="$(research_salvage --apply "$PI" 2>&1)"; RC=$?
check "pushInsteadOf rule: refused, worktree kept (exit 1)" "$RC:$(printf '%s' "$OUT" | grep -c 'FAILED a pushInsteadOf rule')" "1:1"
check "pushInsteadOf rule: nothing sent to the other repo" "$([ -e "$ROOT/pi-other.git" ] && echo created || echo untouched)" "untouched"
check "pushInsteadOf rule: archive repo unchanged" "$(( $(origin_count) - C8 ))" "0"
git -C "$CM_RESEARCH_CLONE" config --unset-all "url.$ROOT/pi-other.git.pushInsteadOf"
check "pushInsteadOf rule removed: the note files" "$(research_salvage --apply "$PI" 2>&1 | grep -c 'ok new=1')" "1"
# two push urls (the first is right, the second elsewhere) are refused
git -C "$CM_RESEARCH_CLONE" config --add remote.origin.pushurl "$CM_RESEARCH_REPO"; git -C "$CM_RESEARCH_CLONE" config --add remote.origin.pushurl "$ROOT/other.git"
check "second push url: refused" "$(research_salvage --apply "$IG" 2>&1 | grep -c 'is not a clone of')" "1"
git -C "$CM_RESEARCH_CLONE" config --unset-all remote.origin.pushurl
# a fetch mapping that skips main cannot leave a stale origin/main: the note removed upstream is filed again
SL="$ROOT/stalelane"; mklane "$SL"; printf '# Stale note\n\nx\n' > "$SL/.agents/research/stale.md"
research_salvage --apply "$SL" >/dev/null 2>&1
( cd "$ROOT/seed" && git pull -q origin main && git rm -q "research/${TODAY}_stale.md" && git -c commit.gpgsign=false commit -q -m "drop stale" && git push -q origin main )
git -C "$CM_RESEARCH_CLONE" config remote.origin.fetch '+refs/heads/none:refs/remotes/origin/none'
check "stale tracking ref: note removed upstream is filed again" "$(research_salvage --apply "$SL" 2>&1 | grep -c 'ok new=1')" "1"
git -C "$CM_RESEARCH_CLONE" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
# an attributes rule that rewrites the note's bytes on the way in: FAILED, never ok
( cd "$ROOT/seed" && git pull -q origin main && printf 'research/*.md text eol=lf\n' > .gitattributes && git add .gitattributes && git -c commit.gpgsign=false commit -q -m attrs && git push -q origin main )
CR="$ROOT/crlane"; mklane "$CR"; printf '# Crlf\r\n\r\nline\r\n' > "$CR/.agents/research/crlf.md"
OUT="$(research_salvage --apply "$CR" 2>&1)"; RC=$?
C6="$(origin_count)"
check "bytes rewritten by .gitattributes: FAILED before anything is committed" "$RC:$(printf '%s' "$OUT" | grep -c 'did not stage as the staged note'):$(( $(origin_count) - C6 ))" "1:1:0"
( cd "$ROOT/seed" && git pull -q origin main && git rm -q .gitattributes && git -c commit.gpgsign=false commit -q -m noattrs && git push -q origin main )
# a missing blob never matches an EMPTY note (the streamed form runs without pipefail)
: > "$ROOT/empty.md"
check "blob compare: a missing blob does not match an empty file" "$(bash -c '. "$1/secret-shape.sh"; . "$1/research-salvage.sh"; _rs_blob_same "$2" origin/main:research/no-such-note.md "$3"; echo $?' x "$SD" "$CM_RESEARCH_CLONE" "$ROOT/empty.md")" "1"
# hidden untracked files in the clone: still seen, and never staged along
git -C "$CM_RESEARCH_CLONE" config status.showUntrackedFiles no
printf 'draft\n' > "$CM_RESEARCH_CLONE/research/draft.md"
OUT="$(research_salvage --apply "$SL" 2>&1)"; RC=$?
check "untracked file in the clone (status hides it): refused" "$RC:$(printf '%s' "$OUT" | grep -c 'uncommitted changes')" "1:1"
rm -f "$CM_RESEARCH_CLONE/research/draft.md"; git -C "$CM_RESEARCH_CLONE" config --unset status.showUntrackedFiles
# a credential in the repo url is never printed
OUT="$(research_salvage --apply --repo 'https://user:hunter2pw@example.invalid/r.git' --clone "$ROOT/cred-clone" "$SL" 2>&1)"; RC=$?
check "failing clone: url (credential) not printed" "$RC:$(printf '%s' "$OUT" | grep -c 'hunter2pw')" "1:0"

# two hosts filing at once: the second host's clone is never wedged by an INDEX conflict (reset to origin and file again)
mkdir -p "$ROOT/hooks-flag"; HK="$CM_RESEARCH_REPO/hooks/pre-receive"
printf '#!/bin/sh\n[ -e "%s/reject" ] && exit 1\nexit 0\n' "$ROOT/hooks-flag" > "$HK"; chmod +x "$HK"
HA="$ROOT/hostA"; mklane "$HA"; printf '# Host A note\n\nx\n' > "$HA/.agents/research/hosta.md"
HB="$ROOT/hostB"; mklane "$HB"; printf '# Host B note\n\nx\n' > "$HB/.agents/research/hostb.md"
: > "$ROOT/hooks-flag/reject"
check "host A, push rejected: FAILED, commit kept" "$(research_salvage --apply "$HA" 2>&1 | grep -c 'FAILED push to origin main failed')" "1"
rm -f "$ROOT/hooks-flag/reject"
check "host B (own clone) files and pushes" "$( (CM_RESEARCH_CLONE="$ROOT/clone-b"; research_salvage --apply "$HB" 2>&1) | grep -c 'ok new=1')" "1"
OUT="$(research_salvage --apply "$HA" 2>&1)"; RC=$?
check "host A re-run after host B filed: not wedged, filed on top" "$RC:$(printf '%s' "$OUT" | grep -c 'ok new=1')" "0:1"
check "both notes are on origin and in INDEX" "$(git -C "$CM_RESEARCH_REPO" ls-tree -r --name-only main | grep -c -e hosta -e hostb):$(git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -c -e 'Host A note' -e 'Host B note')" "2:2"
rm -f "$HK"
# a host-wide insteadOf rule does not make the clone look foreign
git config --global "url.$ROOT/.insteadOf" "rsalias:"
IO="$ROOT/iolane"; mklane "$IO"; printf '# Alias\n\nx\n' > "$IO/.agents/research/alias.md"
OUT="$(research_salvage --apply --repo "rsalias:research-origin.git" --clone "$ROOT/clone-io" "$IO" 2>&1)"; RC=$?
git config --global --unset "url.$ROOT/.insteadOf"
check "insteadOf on the host: filed" "$RC:$(printf '%s' "$OUT" | grep -c 'ok new=1')" "0:1"
# a url that carries a credential is refused before anything runs, and never printed
OUT="$(research_salvage --apply --repo 'https://user:hunter2pw@example.invalid/r.git' "$IO" 2>&1)"; RC=$?
check "credential in the url: refused, not printed" "$RC:$(printf '%s' "$OUT" | grep -c 'carries a credential'):$(printf '%s' "$OUT" | grep -c hunter2pw)" "1:1:0"

# token-only https userinfo is a credential too; ssh://git@host is not
check "https token-only userinfo: refused" "$(research_salvage --apply --repo 'https://tok3n@example.invalid/r.git' "$IO" 2>&1 | grep -c 'carries a credential')" "1"
check "ssh git@ url: not mistaken for a credential" "$(research_salvage --apply --repo 'ssh://git@example.invalid/r.git' --clone "$ROOT/ssh-clone" "$IO" 2>&1 | grep -c 'carries a credential')" "0"

# a very long file name still gives a whole link target
LG="$ROOT/longlane"; mklane "$LG"; LONGSLUG="$(printf 'abcdefghi-%.0s' $(seq 1 20))"; printf '# Long\n\nx\n' > "$LG/.agents/research/${LONGSLUG}.md"
research_salvage --apply "$LG" >/dev/null 2>&1
LN="$(git -C "$CM_RESEARCH_REPO" ls-tree --name-only main research/ | grep abcdefghi | head -n 1 | sed 's|^research/||')"
check "long file name: name fits and the INDEX link names it whole" "$([ "${#LN}" -le 125 ] && git -C "$CM_RESEARCH_REPO" show main:INDEX.md | grep -cF "(research/$LN)")" "1"

# a double-digit -N copy already filed: identical content is still skipped
( cd "$ROOT/seed" && git pull -q origin main && printf '# Tenth\n\nsame\n' > "research/${TODAY}_tenth-10.md" && git add -A && git -c commit.gpgsign=false commit -q -m tenth && git push -q origin main )
T="$ROOT/tenthlane"; mklane "$T"; printf '# Tenth\n\nsame\n' > "$T/.agents/research/tenth.md"
check "-10 copy: identical content skipped" "$(research_salvage --apply "$T" | grep -c 'ok new=0 skipped=1')" "1"

# a lock left by a dead process on this host is taken over; the lock is gone afterwards
( sleep 0 & echo $! > "$ROOT/deadpid"; wait )
mkdir "$CM_RESEARCH_CLONE.lock"; printf '%s %s exact\n' "$(cat "$ROOT/deadpid")" "$(hostname)" > "$CM_RESEARCH_CLONE.lock/owner"
U="$ROOT/locklane"; mklane "$U"; printf '# Lock test\n\nx\n' > "$U/.agents/research/lock.md"
OUT="$(research_salvage --apply "$U" 2>&1)"; RC=$?
check "stale lock: taken over" "$RC:$(printf '%s' "$OUT" | grep -c 'ok new=1')" "0:1"
check "lock released after a run" "$([ -e "$CM_RESEARCH_CLONE.lock" ] && echo held || echo free)" "free"

# the ssh path: rrun streams the library on stdin and %q-quotes every argument; emulate it with a path full of metacharacters
Q="$ROOT/we ird'dir \$x"; mklane "$Q"; printf '# Remote\n\nx\n' > "$Q/.agents/research/remote.md"
SCRIPT_TXT='bash -s -- "$@"'
LINE="bash -c $(printf '%q' "$SCRIPT_TXT") cm-rrun $(printf '%q' --apply) $(printf '%q' "$Q")"
OUT="$({ cat "$SD/secret-shape.sh" "$SD/research-salvage.sh"; echo 'research_salvage "$@"'; } | bash -c "$LINE" 2>&1)"; RC=$?
check "streamed with quoted args (the ssh form): filed" "$RC:$(printf '%s' "$OUT" | grep -c 'ok new=1')" "0:1"

# a signing failure: no unsigned fallback, clone left clean, origin untouched
G="$ROOT/signfail"; mklane "$G"; printf '# Sign me\n\nbody\n' > "$G/.agents/research/sign.md"
git config --global user.signingkey "$ROOT/no-such-key"
C3="$(origin_count)"
OUT="$(research_salvage --apply "$G" 2>&1)"; RC=$?
check "signing failure: exit 1 FAILED" "$RC:$(printf '%s' "$OUT" | grep -c 'FAILED signed commit failed')" "1:1"
check "signing failure: origin untouched" "$(origin_count)" "$C3"
check "signing failure: clone clean" "$(git -C "$CM_RESEARCH_CLONE" status --porcelain | wc -l | tr -d ' ')" "0"
check "signing failure: no commit left in the clone" "$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "0"
git config --global user.signingkey "$ROOT/signkey"

# a rejected push: commit kept in the clone, FAILED; once fixed, a re-run pushes it
printf '#!/bin/sh\nexit 1\n' > "$CM_RESEARCH_REPO/hooks/pre-receive"; chmod +x "$CM_RESEARCH_REPO/hooks/pre-receive"
OUT="$(research_salvage --apply "$G" 2>&1)"; RC=$?
check "rejected push: exit 1 FAILED" "$RC:$(printf '%s' "$OUT" | grep -c 'FAILED push to origin main failed')" "1:1"
check "rejected push: origin untouched" "$(origin_count)" "$C3"
check "rejected push: commit kept in the clone" "$(git -C "$CM_RESEARCH_CLONE" rev-list --count origin/main..HEAD)" "1"
rm -f "$CM_RESEARCH_REPO/hooks/pre-receive"
OUT="$(research_salvage --apply "$G" 2>&1)"; RC=$?
check "after the fix: re-run exit 0" "$RC" "0"
check "after the fix: the kept commit is pushed" "$(origin_has "research/${TODAY}_sign.md")" "yes"
check "after the fix: exactly one commit more" "$(( $(origin_count) - C3 ))" "1"

# salv3.sh: research=filed, none, blocked (exit 1), skipped
mkdir -p "$ROOT/wts"; mv "$W" "$ROOT/wts/lane"; mv "$E" "$ROOT/wts/empty"; mv "$S" "$ROOT/wts/secretlane"
printf 'two\n' >> "$ROOT/wts/lane/.agents/research/notes-a.md"
# OFF by default: salv3 scans and reports, files nothing
C3="$(origin_count)"
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash "$SD/salv3.sh" lane 2>&1)"; RC=$?
check "salv3 default: research=reported, exit 0, nothing pushed" "$RC:$(printf '%s' "$OUT" | grep -c ' research=reported '):$(( $(origin_count) - C3 ))" "0:1:0"
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash "$SD/salv3.sh" secretlane 2>&1)"; RC=$?
check "salv3 default: a secret-shaped note is reported, not refused, never printed" "$RC:$(printf '%s' "$OUT" | grep -c ' research=reported '):$(printf '%s' "$OUT" | grep -c "$TOK")" "0:1:0"
export CM_RESEARCH_PUSH=1   # the cases below exercise the filing itself
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash "$SD/salv3.sh" empty 2>&1)"; RC=$?
check "salv3: no research files: research=none" "$RC:$(printf '%s' "$OUT" | grep -c ' research=none ')" "0:1"
C4="$(origin_count)"
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash "$SD/salv3.sh" lane 2>&1)"; RC=$?
check "salv3: research=filed" "$RC:$(printf '%s' "$OUT" | grep -c ' research=filed ')" "0:1"
check "salv3: the edit was filed as a new copy" "$(( $(origin_count) - C4 ))" "1"
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash "$SD/salv3.sh" secretlane 2>&1)"; RC=$?
check "salv3: a secret blocks: exit 1, FAILED, no RESULT ok line" "$RC:$(printf '%s' "$OUT" | grep -c 'RESULT secretlane FAILED.*research-blocked')" "1:1"
check "salv3: the value is never printed" "$(printf '%s' "$OUT" | grep -c "$TOK")" "0"
OUT="$(CM_NO_RESEARCH_SALVAGE='owner said skip' CM_WORKTREE_BASE="$ROOT/wts" bash "$SD/salv3.sh" secretlane 2>&1)"; RC=$?
check "salv3: CM_NO_RESEARCH_SALVAGE skips" "$RC:$(printf '%s' "$OUT" | grep -c ' research=skipped ')" "0:1"
# the streamed form needs the helpers in front
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash -s -- empty < "$SD/salv3.sh" 2>&1)"; RC=$?
check "salv3 streamed alone, nothing to file: research=none, exit 0" "$RC:$(printf '%s' "$OUT" | grep -c ' research=none ')" "0:1"
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash -s -- lane < "$SD/salv3.sh" 2>&1)"; RC=$?
check "salv3 streamed alone, research files: FAILED, not a success" "$RC:$(printf '%s' "$OUT" | grep -c 'RESULT lane FAILED.*research-unavailable')" "1:1"
OUT="$(cat "$SD/secret-shape.sh" "$SD/research-salvage.sh" "$SD/salv3.sh" | CM_WORKTREE_BASE="$ROOT/wts" bash -s -- secretlane 2>&1)"; RC=$?
check "salv3 streamed with helpers: a secret blocks" "$(printf '%s' "$OUT" | grep -c 'research-blocked')" "1"

exit "$fail"
