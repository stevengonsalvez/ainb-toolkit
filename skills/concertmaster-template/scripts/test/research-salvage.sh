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
check "symlink: skipped, nothing new" "$(printf '%s' "$OUT" | grep -c 'new=0 skipped=3')" "0"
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
OUT="$(CM_WORKTREE_BASE="$ROOT/wts" bash -s -- empty < "$SD/salv3.sh" 2>&1)"
check "salv3 streamed alone: research=unavailable" "$(printf '%s' "$OUT" | grep -c ' research=unavailable ')" "1"
OUT="$(cat "$SD/secret-shape.sh" "$SD/research-salvage.sh" "$SD/salv3.sh" | CM_WORKTREE_BASE="$ROOT/wts" bash -s -- secretlane 2>&1)"; RC=$?
check "salv3 streamed with helpers: a secret blocks" "$(printf '%s' "$OUT" | grep -c 'research-blocked')" "1"

exit "$fail"
