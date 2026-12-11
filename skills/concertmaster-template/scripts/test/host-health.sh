#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# shellcheck disable=SC2015  # pass() always succeeds, so A && pass || fail is if-then-else here
# host-health.sh (test, #247 P-T5): disk, load per core and available memory against thresholds, on this host (a fake /proc)
# and on a remote host (a stub ssh that runs the shipped probe locally against another fake /proc). A host over a threshold
# is WARN (exit 1) naming which; a cli_only host and a host ssh cannot reach are UNREAD (exit 3), never ok.
#
#   scripts/test/host-health.sh     # exit 0 when every case passes
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/.."
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-host-health-t.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then echo "temp dir missing" >&2; exit 1; fi
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
export CM_HOME="$ROOT/home"; mkdir -p "$CM_HOME"
fakeproc() { # fakeproc <dir> <load1> <cores> <memavail kB> <memtotal kB>
  mkdir -p "$1"; printf '%s 1.00 1.00 1/100 1\n' "$2" > "$1/loadavg"; : > "$1/cpuinfo"
  for ((i = 0; i < $3; i++)); do printf 'processor\t: %d\n' "$i" >> "$1/cpuinfo"; done
  printf 'MemTotal: %s kB\nMemAvailable: %s kB\n' "$5" "$4" > "$1/meminfo"
}
# ssh stub: runs the shipped script locally with /proc pointed at $FAKE_REMOTE_PROC (the probe reads /proc by default)
BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/ssh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do t="\$a"; done
case " \$* " in *" down-host "*) echo "ssh: connect to host down-host: Connection timed out" >&2; exit 255 ;; esac
sed "s#/proc#\$FAKE_REMOTE_PROC#g" | bash
STUB
chmod +x "$BIN/ssh"
cat > "$ROOT/config.yaml" <<CFG
schema: concertmaster.config/v1
github: { org: Acme, main_repo: app }
worktrees: { path_match: "/acme/", plugly_repo: app }
hosts:
  min_free_disk_gb: 0
  per_host:
    local: { role: general, maxWorkers: 4 }
    build-b: { role: general, maxWorkers: 4, hostname: build-b }
    cli-c: { role: general, maxWorkers: 4, cli_only: true }
health: { max_load_per_core: 2.0, min_mem_available_pct: 15 }
CFG
export CM_CONFIG="$ROOT/config.yaml" PATH="$BIN:$PATH" CM_SSH_TARGET=build-b
H="$S/host-health.sh"

fakeproc "$ROOT/p-local" 4.00 8 8000000 16000000; fakeproc "$ROOT/p-remote" 2.00 4 4000000 16000000
OUT="$(CM_PROC_ROOT="$ROOT/p-local" CM_DF_ROOT="$ROOT" FAKE_REMOTE_PROC="$ROOT/p-remote" "$H" 2>&1)"; RC=$?
grep -q '^HOST local disk_free=[0-9.]*G load_per_core=0.50 mem_available=50% ok$' <<<"$OUT" && pass "this host under every threshold is ok (load 4 on 8 cores = 0.50, 50% memory)" || fail "local ok" "$OUT"
grep -q '^HOST build-b disk_free=[0-9.]*G load_per_core=0.50 mem_available=25% ok$' <<<"$OUT" && pass "a remote host is read over ssh with the shipped probe" || fail "remote ok" "$OUT"
grep -q '^HOST cli-c UNREAD cli_only' <<<"$OUT" && pass "a cli_only host is never reached over ssh: UNREAD, not ok" || fail "cli_only" "$OUT"
[ "$RC" = 3 ] && pass "all read hosts ok but one unread: exit 3, never 0" || fail "rc 3" "rc=$RC"

fakeproc "$ROOT/p-local" 40.00 8 1000000 16000000
OUT="$(CM_PROC_ROOT="$ROOT/p-local" CM_DF_ROOT="$ROOT" FAKE_REMOTE_PROC="$ROOT/p-remote" "$H" --host local 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q '^HOST local .* WARN load,memory$' <<<"$OUT" && pass "load 40 on 8 cores and 6% memory: WARN load,memory, exit 1" || fail "warn" "rc=$RC $OUT"
OUT="$(CM_HEALTH_MIN_FREE_DISK_GB=999999 CM_PROC_ROOT="$ROOT/p-remote" CM_DF_ROOT="$ROOT" "$H" --host local 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'WARN disk$' <<<"$OUT" && pass "free disk under the floor: WARN disk" || fail "disk" "rc=$RC $OUT"
# 7.96 GiB free against an 8 GiB floor: the shown value is cut, never rounded up to 8.0 and passed
mkdir -p "$ROOT/dfbin"; printf '#!/usr/bin/env bash\nprintf "Filesystem 1024-blocks Used Available Capacity Mounted\\n/dev/x 100000000 1 8346665 1%% /\\n"\n' > "$ROOT/dfbin/df"; chmod +x "$ROOT/dfbin/df"
OUT="$(PATH="$ROOT/dfbin:$PATH" CM_HEALTH_MIN_FREE_DISK_GB=8 CM_PROC_ROOT="$ROOT/p-remote" "$H" --host local 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'disk_free=7.9G.*WARN disk$' <<<"$OUT" && pass "7.96 GiB free is 7.9G and under an 8 GiB floor (no round-up)" || fail "disk round" "rc=$RC $OUT"
OUT="$(CM_SSH_TARGET=down-host "$H" --host build-b 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q '^HOST build-b UNREAD' <<<"$OUT" && pass "a host ssh cannot reach is UNREAD (exit 3)" || fail "down" "rc=$RC $OUT"
mkdir -p "$ROOT/p-empty"
OUT="$(CM_PROC_ROOT="$ROOT/p-empty" CM_DF_ROOT="$ROOT" "$H" --host local 2>&1)"; RC=$?
[ "$RC" = 3 ] && grep -q '^HOST local UNREAD' <<<"$OUT" && pass "unreadable /proc files are UNREAD, never ok" || fail "empty" "rc=$RC $OUT"
OUT="$(CM_HEALTH_MAX_LOAD_PER_CORE=abc "$H" --host local 2>&1)"; RC=$?
[ "$RC" = 2 ] && pass "a threshold that is not a number is a usage error" || fail "bad threshold" "rc=$RC $OUT"

# the one-heavy-run rule rides in the common footer every brief ends with
awk 'index($0, "## Common footer") == 1 {on=1; next} index($0, "## Lead charter") == 1 {on=0} on' "$S/../references/lanes.md" \
  | grep -q 'One heavy run at a time per terminal' && pass "the common footer carries the one-heavy-run-per-terminal rule" || fail "footer rule" "missing"
# round 2 of the review (#255)
printf 'schema: concertmaster.config/v1\ngithub: { org: Acme, main_repo: app }\nhosts:\n  min_free_disk_gb: false\n' > "$ROOT/cfg-bool.yaml"
OUT="$(CM_CONFIG="$ROOT/cfg-bool.yaml" "$H" --host local 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q 'min_free_disk_gb is a boolean' <<<"$OUT" && pass "min_free_disk_gb: false is refused (exit 2), never read as the default" || fail "disk bool" "rc=$RC $OUT"
mkdir -p "$ROOT/p-nocpu"; cp "$ROOT/p-remote/loadavg" "$ROOT/p-remote/meminfo" "$ROOT/p-nocpu/"
OUT="$(CM_HEALTH_MAX_LOAD_PER_CORE=1 CM_PROC_ROOT="$ROOT/p-nocpu" CM_DF_ROOT="$ROOT" "$H" --host local 2>&1)"; RC=$?
grep -q "load_per_core=$(awk '{ printf "%.2f", $1 }' "$ROOT/p-remote/loadavg")" <<<"$OUT" && [ "$RC" = 1 ] && grep -q 'WARN load' <<<"$OUT" && pass "no cpuinfo: one core is assumed, so the load per core is the whole load (errs toward WARN)" || fail "no cpuinfo" "rc=$RC $OUT"

for k in "health:\n  max_load_per_core: true" "health:\n  min_mem_available_pct: false"; do
  printf "schema: concertmaster.config/v1\ngithub: { org: Acme, main_repo: app }\n$k\n" > "$ROOT/cfg-bool2.yaml"
  OUT="$(CM_CONFIG="$ROOT/cfg-bool2.yaml" "$H" --host local 2>&1)"; RC=$?
  [ "$RC" = 2 ] && grep -q 'is a boolean' <<<"$OUT" && pass "a boolean threshold is refused: ${k##* }" || fail "bool threshold" "rc=$RC $OUT"
done

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
