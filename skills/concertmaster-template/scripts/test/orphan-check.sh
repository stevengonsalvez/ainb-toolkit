#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015,SC2016  # pass/ok always succeed; stub bodies and assertions are single-quoted on purpose
# orphan-check.sh (test): hermetic tests for scripts/orphan-check.sh.
# Covers: root concertmaster excluded, same-host parentWorktreeId OK, cross-host
# crossStoreLineage.parent.workspaceKey OK, unparented ORPHAN-WT exit 1, worktree show error
# ORPHAN-WT (ERR), main-checkout live terminal ROOT-TERM exit 1 (both JSON and text fallback),
# config-driven repo list and self_name (no hard-coded repos/root), ignored hosts skipped,
# bad usage exit 2.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
SCRIPT="$SCRIPTS/orphan-check.sh"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-orphan-check.XXXXXX")" || exit 1
[ -n "$ROOT" ] && [ -d "$ROOT" ] || exit 1
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "${2:-}"; }
has() { grep -qF -- "$2" <<<"$OUT" && ok "$1" || bad "$1" "missing [$2] in [$OUT]"; }
hasnt() { grep -qF -- "$2" <<<"$OUT" && bad "$1" "unexpected [$2] in [$OUT]" || ok "$1"; }

BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/plugly" <<'STUB'
#!/usr/bin/env bash
env="local"; wt=""; want_json=0; prev=""
for arg in "$@"; do
  case "$prev" in
    --environment) env="$arg"; prev="" ;;
    --worktree) wt="$arg"; prev="" ;;
    *) case "$arg" in --environment|--worktree) prev="$arg" ;; --json) want_json=1 ;; esac ;;
  esac
done
case "$1 $2" in
  "host list") cat "$FX/hosts.json" ;;
  "worktree list") cat "$FX/wl-$env.json" ;;
  "worktree show")
    key="${wt#id:}"; key="${key//\//_}"; key="${key//:/_}"
    cat "$FX/show-$key.json" 2>/dev/null || printf '{"ok":false}\n' ;;
  "terminal list")
    if [ "$want_json" = 1 ] && [ -r "$FX/tl-$env.json" ]; then cat "$FX/tl-$env.json"
    elif [ -r "$FX/tl-$env.txt" ]; then cat "$FX/tl-$env.txt"
    else printf '{"ok":true,"result":{"terminals":[]}}\n'; fi ;;
  *) printf '{"ok":true}\n' ;;
esac
STUB
chmod +x "$BIN/plugly"

cat > "$ROOT/config.yaml" <<'CFG'
schema: concertmaster.config/v1
cli: plugly
project: { name: Acme, id: acme, owner: { name: Alex, id: alex } }
github: { org: acme, main_repo: alpha, only_repos: [alpha, beta] }
worktrees: { plugly_repo: alpha, self_name: alpha-cm-1 }
hosts: { home: local }
health: { ignore_hosts: [dup-host] }
CFG

run_check() {
  FX="$1"
  shift || true
  env PATH="$BIN:$PATH" FX="$FX" CM_TEST=1 CM_CONFIG="$ROOT/config.yaml" PLUGLY_CLI_COMMAND="$BIN/plugly" bash "$SCRIPT" "$@" 2>&1
}

echo "--- 1. clean tree: root skipped, same-host parent OK, cross-host lineage OK, ignored host skipped"
FX1="$ROOT/fx1"; mkdir -p "$FX1"
cat > "$FX1/hosts.json" <<'JSON'
{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"kind":"environment","name":"mac-1"},{"kind":"environment","name":"dup-host"}]}}
JSON
cat > "$FX1/wl-local.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/dev-sweeper","path":"/home/u/plugly/workspaces/alpha/dev-sweeper","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/other-repo/unrelated","path":"/home/u/plugly/workspaces/other-repo/unrelated","isMainWorktree":false},
  {"id":"r9::/home/u/unrelated-main","path":"/home/u/unrelated-main","isMainWorktree":true},
  {"id":"r1::/home/u/code/alpha","path":"/home/u/code/alpha","isMainWorktree":true}
]}}
JSON
cat > "$FX1/wl-mac-1.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r2::/Users/u/plugly/workspaces/beta/worker-1","path":"/Users/u/plugly/workspaces/beta/worker-1","isMainWorktree":false}
]}}
JSON
cat > "$FX1/wl-dup-host.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r9::/home/u/plugly/workspaces/alpha/would-fail-if-checked","path":"/home/u/plugly/workspaces/alpha/would-fail-if-checked","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1"}}}' > "$FX1/show-r1___home_u_plugly_workspaces_alpha_dev-sweeper.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":{"parent":{"workspaceKey":"worktree:r1::/home/u/plugly/workspaces/alpha/dev-sweeper"}}}}}' > "$FX1/show-r2___Users_u_plugly_workspaces_beta_worker-1.json"
echo '{"ok":true,"result":{"terminals":[{"handle":"term_111","worktreePath":"/home/u/plugly/workspaces/alpha/dev-sweeper"},{"handle":"term_112","worktreePath":"/home/u/unrelated-main"}]}}' > "$FX1/tl-local.json"
echo '{"ok":true,"result":{"terminals":[]}}' > "$FX1/tl-mac-1.json"

OUT="$(run_check "$FX1")"; rc=$?
[ "$rc" -eq 0 ] && ok "clean tree exits 0" || bad "clean tree exit" "rc=$rc out=$OUT"
[ -z "$OUT" ] && ok "clean tree prints nothing" || bad "clean tree output" "$OUT"

echo "--- 2. orphan worktree, show failure, and root main-checkout terminals (JSON + text)"
FX2="$ROOT/fx2"; mkdir -p "$FX2"
cp "$FX1/hosts.json" "$FX2/hosts.json"
cat > "$FX2/wl-local.json" <<'JSON'
{"ok":true,"result":{"worktrees":[
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-1","path":"/home/u/plugly/workspaces/alpha/alpha-cm-1","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/alpha-cm-10","path":"/home/u/plugly/workspaces/alpha/alpha-cm-10","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/unparented-task","path":"/home/u/plugly/workspaces/alpha/unparented-task","isMainWorktree":false},
  {"id":"r1::/home/u/plugly/workspaces/alpha/broken-show","path":"/home/u/plugly/workspaces/alpha/broken-show","isMainWorktree":false}
]}}
JSON
echo '{"ok":true,"result":{"worktrees":[]}}' > "$FX2/wl-mac-1.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null,"crossStoreLineage":null}}}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_alpha-cm-10.json"
echo '{"ok":true,"result":{"worktree":{"parentWorktreeId":null}}}' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_unparented-task.json"
printf 'not json\n' > "$FX2/show-r1___home_u_plugly_workspaces_alpha_broken-show.json"
cat > "$FX2/tl-local.json" <<'JSON'
{"ok":true,"result":{"terminals":[
  {"handle":"term_201","worktreePath":"/home/u/plugly/alpha"},
  {"handle":"term_202","worktreePath":"/home/u/plugly/workspaces/alpha/alpha-cm-1"}
]}}
JSON
cat > "$FX2/tl-mac-1.txt" <<'TXT'
term_301  shell  idle  /Users/u/plugly-sync/beta
term_302  claude working /Users/u/plugly/workspaces/beta/some-wt
TXT

OUT="$(run_check "$FX2")"; rc=$?
[ "$rc" -eq 1 ] && ok "orphans found exits 1" || bad "orphans exit" "rc=$rc"
has "prefix-similar non-root flagged (alpha-cm-10 != alpha-cm-1)" "ORPHAN-WT local alpha/alpha-cm-10 (NONE)"
has "unparented worktree flagged" "ORPHAN-WT local alpha/unparented-task (NONE)"
has "unreadable worktree show flagged" "ORPHAN-WT local alpha/broken-show (ERR)"
has "JSON main checkout terminal flagged" "ROOT-TERM local term_201 /home/u/plugly/alpha"
hasnt "workspace terminal not flagged as ROOT-TERM" "term_202"
has "text fallback main checkout terminal flagged" "ROOT-TERM mac-1 term_301 /Users/u/plugly-sync/beta"
hasnt "text fallback workspace terminal not flagged" "term_302"

echo "--- 3. usage errors"
OUT="$(run_check "$FX1" --bogus)"; rc=$?
[ "$rc" -eq 2 ] && ok "unknown flag exits 2" || bad "unknown flag exit" "rc=$rc"

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
