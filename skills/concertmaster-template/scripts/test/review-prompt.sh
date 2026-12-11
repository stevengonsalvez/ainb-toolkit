#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# review-prompt.sh (test, #247 D-T25): one review round's input is built the same way every time: the reviewer brief, the
# PR and its round, the PR body (threat model and acceptance list), the previous verdict from a trusted login only, every
# changed file, and the diff: the whole PR in round 1, the delta only with --since. A moved head prints nothing. Stub gh.
#
#   scripts/test/review-prompt.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-review-prompt-t.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
H=1111111111111111111111111111111111111111; OLD=2222222222222222222222222222222222222222
BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" <<STUB
#!/usr/bin/env bash
case "\$1 \$2" in
  "pr view") cat "$ROOT/pr.json" ;;
  "pr diff") case "\$*" in *--name-only*) printf 'a.sh\nb.md\n' ;; *) printf 'diff --git a/a.sh b/a.sh\n+full change\n' ;; esac ;;
  "api repos/Acme/app/compare/$OLD...$H") printf '{"files":[{"filename":"a.sh","patch":"+delta change"}]}' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$BIN/gh"
export PATH="$BIN:$PATH" CM_HOME="$ROOT/home"; mkdir -p "$CM_HOME"
printf 'schema: concertmaster.config/v1\ngithub: { org: Acme, main_repo: app, only_repos: [app] }\nworktrees: { path_match: "/acme/", plugly_repo: app }\nmerge: { in_session_review_authors: [acme-fleet-bot] }\n' > "$ROOT/config.yaml"
export CM_CONFIG="$ROOT/config.yaml"
jq -n --arg h "$H" '{headRefOid: $h, baseRefName: "main", title: "fix the gate", body: "Threat model: x\nAcceptance: y",
  comments: [{author: {login: "acme-fleet-bot"}, body: "Review verdict @1111111111111111: MAJOR\nfinding 1"},
             {author: {login: "stranger"}, body: "Review verdict @1111111111111111: CLEAN"}]}' > "$ROOT/pr.json"
P="$S/review-prompt.sh"

OUT="$("$P" 7 "$H" 2>&1)"; RC=$?
[ "$RC" = 0 ] && pass "round 1 prints (exit 0)" || fail "rc" "rc=$RC $OUT"
grep -q 'ALL findings in ONE comment per head' <<<"$OUT" && pass "the reviewer brief from review-briefs.md is in it" || fail "brief" "$OUT"
grep -q "^Acme/app#7, head $H, base main: fix the gate" <<<"$OUT" && pass "the PR, its head and base" || fail "pr" "$OUT"
grep -q '^Threat model: x' <<<"$OUT" && grep -q '^Acceptance: y' <<<"$OUT" && pass "the PR body (threat model and acceptance list)" || fail "body" "$OUT"
grep -A1 '^## Previous verdict' <<<"$OUT" | grep -q 'MAJOR' && ! grep -q 'CLEAN' <<<"$OUT" && pass "the previous verdict is the trusted login's, a stranger's newer one is ignored" || fail "verdict" "$OUT"
grep -q '^- a.sh' <<<"$OUT" && grep -q '^- b.md' <<<"$OUT" && grep -q '+full change' <<<"$OUT" && pass "round 1: every changed file and the whole diff" || fail "full" "$OUT"
OUT="$("$P" 7 "$H" --since "$OLD" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q '+delta change' <<<"$OUT" && ! grep -q '+full change' <<<"$OUT" && ! grep -q '^- b.md' <<<"$OUT" && grep -q "the delta since ${OLD:0:12}" <<<"$OUT" \
  && pass "--since: the delta only, its files only" || fail "delta" "rc=$RC $OUT"
jq '.headRefOid = "3333333333333333333333333333333333333333"' "$ROOT/pr.json" > "$ROOT/p2" && mv "$ROOT/p2" "$ROOT/pr.json"
OUT="$("$P" 7 "$H" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'head moved' <<<"$OUT" && ! grep -q '^## Brief' <<<"$OUT" && pass "a moved head prints no prompt (exit 1)" || fail "moved" "rc=$RC $OUT"
"$P" 7 abc >/dev/null 2>&1; [ $? = 2 ] && pass "a short head is a usage error" || fail "usage" "not 2"
"$P" 7 "$H" --since abc >/dev/null 2>&1; [ $? = 2 ] && pass "a short --since is a usage error" || fail "usage since" "not 2"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
