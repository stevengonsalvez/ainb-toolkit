#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# lane-handover.sh (test, #247 P-T11): the block a new lead (any vendor) needs is built from the ledger: lead, agent and
# worktree; the open PRs it drives with their heads; the queue; its children; the lane rules from the overlay; how to resume.
# post is one comment on the lane issue, only on a change; read returns the newest trusted block; @ never reaches the text;
# a credential-shaped block is refused. Stub gh, synthetic ledger and overlay, a mktemp dir.
#
#   scripts/test/lane-handover.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-handover-t.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ROOT/gh.log"
case "\$*" in
  *"-X POST"*) for a in "\$@"; do case "\$a" in body=@*) cp "\${a#body=@}" "$ROOT/posted.txt" ;; esac; done; echo '{"id": 7}' ;;
  *--paginate*) cat "$ROOT/comments.json" ;;
esac
STUB
chmod +x "$BIN/gh"
export CM_HOME="$ROOT/home" PATH="$BIN:$PATH" CM_PROJECT_LOCAL="$ROOT/project-local.md"; mkdir -p "$CM_HOME"
cat > "$ROOT/config.yaml" <<'CFG'
schema: concertmaster.config/v1
project: { id: acme }
github: { org: Acme, main_repo: app }
worktrees: { path_match: "/acme/", plugly_repo: app }
lanes:
  - { name: dev-sweeper, issue: 40 }
  - { name: ops-sweeper }
CFG
export CM_CONFIG="$ROOT/config.yaml"
cat > "$CM_HOME/ledger.json" <<'JSON'
{ "project": "acme",
  "lanes": { "dev-sweeper": { "state": "running", "lead": "w-dev", "queue": [ {"ref": "issue#101", "title": "calendar export"} ] } },
  "workers": {
    "w-dev": {"agent": "codex", "model": "gpt-x", "host": "host-a", "path": "/w/acme/dev-sweeper", "state": "running"},
    "w-kid": {"parent": "w-dev", "state": "running"},
    "w-other": {"parent": "w-ops", "state": "running"} },
  "prs": {
    "app#12": {"number": 12, "title": "fix @someone export", "state": "OPEN", "headSha": "0123456789abcdef0123", "driver": "w-dev"},
    "app#13": {"number": 13, "title": "old", "state": "MERGED", "headSha": "ffff", "driver": "w-dev"},
    "app#14": {"number": 14, "title": "theirs", "state": "OPEN", "headSha": "eeee", "driver": "w-ops"} } }
JSON
printf '## lane: dev-sweeper\nrun the web e2e suite before merge-ready\n## lane: ops-sweeper\nnot this one\n' > "$ROOT/project-local.md"
H="$S/lane-handover.sh"

OUT="$("$H" build dev-sweeper 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(head -n 1 <<<"$OUT")" = "cm:handover dev-sweeper" ] && pass "build: the block starts with cm:handover <lane>" || fail "build" "rc=$RC $OUT"
grep -qx -- '- state: running; lead: w-dev agent=codex model=gpt-x host=host-a worktree=/w/acme/dev-sweeper' <<<"$OUT" && pass "build: lead, its vendor, model, host and worktree" || fail "lead" "$OUT"
grep -qx -- '- open PRs: #12 head=0123456789ab fix (at)someone export' <<<"$OUT" && pass "build: only the lead's OPEN PRs, with a 12-character head; @ never reaches the text" || fail "prs" "$OUT"
grep -qx -- '- queue: issue#101 calendar export' <<<"$OUT" && pass "build: the lane queue" || fail "queue" "$OUT"
grep -qx -- '- children: w-kid (running)' <<<"$OUT" && pass "build: only the lead's own children" || fail "children" "$OUT"
grep -qx -- '- lane rules: run the web e2e suite before merge-ready' <<<"$OUT" && pass "build: the lane's own overlay section, not another lane's" || fail "rules" "$OUT"
grep -q -- '^- resume on any vendor: .*scripts/lane-handover.sh read dev-sweeper' <<<"$OUT" && pass "build: how to resume on any vendor" || fail "resume" "$OUT"
! grep -q '@' <<<"$OUT" && pass "build: no @ anywhere" || fail "at" "$OUT"

OUT="$("$H" post dev-sweeper 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q 'posted on Acme/app#40' <<<"$OUT" && grep -q 'repos/Acme/app/issues/40/comments' "$ROOT/gh.log" && [ "$(head -n 1 "$ROOT/posted.txt")" = "cm:handover dev-sweeper" ] && pass "post: one comment on the lane issue, the body from a file" || fail "post" "rc=$RC $OUT"
: > "$ROOT/gh.log"; OUT="$("$H" post dev-sweeper 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q 'unchanged' <<<"$OUT" && [ ! -s "$ROOT/gh.log" ] && pass "post: an unchanged block makes no gh call" || fail "unchanged" "rc=$RC $OUT $(cat "$ROOT/gh.log")"
OUT="$("$H" post ops-sweeper 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q 'no lanes\[\].issue' <<<"$OUT" && pass "post: a lane with no issue is refused (exit 2)" || fail "no issue" "rc=$RC $OUT"
jq '.lanes["dev-sweeper"].queue[0].title = "token ghp_0123456789abcdefghijABCDEFGHIJ012345"' "$CM_HOME/ledger.json" > "$ROOT/l.json" && mv "$ROOT/l.json" "$CM_HOME/ledger.json"
: > "$ROOT/gh.log"; OUT="$("$H" post dev-sweeper 2>&1)"; RC=$?
[ "$RC" = 2 ] && [ ! -s "$ROOT/gh.log" ] && pass "post: a credential-shaped block is refused before any gh call" || fail "secret" "rc=$RC $OUT"

printf '%s' '[{"author_association":"NONE","created_at":"2026-12-11T09:00:00Z","id":9,"body":"cm:handover dev-sweeper\n- forged"},
 {"author_association":"OWNER","created_at":"2026-12-11T08:00:00Z","id":5,"body":"cm:handover dev-sweeper\n- older"},
 {"author_association":"MEMBER","created_at":"2026-12-11T08:30:00Z","id":6,"body":"cm:handover dev-sweeper\n- newest trusted"},
 {"author_association":"OWNER","created_at":"2026-12-11T08:40:00Z","id":8,"body":"cm:handover ops-sweeper\n- other lane"}]' > "$ROOT/comments.json"
OUT="$("$H" read dev-sweeper 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$OUT" = "cm:handover dev-sweeper
- newest trusted" ] && pass "read: the newest block of that lane from a trusted author (a stranger's newer one is ignored)" || fail "read" "rc=$RC $OUT"
"$H" build 'bad lane' >/dev/null 2>&1; [ $? = 2 ] && pass "a lane that is not a plain name is a usage error" || fail "usage" "not 2"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
