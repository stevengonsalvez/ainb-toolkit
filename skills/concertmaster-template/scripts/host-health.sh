#!/usr/bin/env bash
# host-health.sh: disk, load and memory on every fleet host, against thresholds, every tick (#247 P-T5). A host disk filled to
# 100 percent from per-head review clones and was found only when a lane failed; load 40 on 8 cores from emulators slowed
# every lane on the host; reviewers running whole test suites in parallel inside one terminal hit the per-terminal memory
# limit and the merging lane was killed twice in one night.
#
#   scripts/host-health.sh [--host <name>]...      # default: this host plus every host in hosts.per_host
#
# Per host it reads the free space of /, the 1 minute load per core and MemAvailable as a share of MemTotal: this host
# directly, any other over ssh (cm_ssh_target, BatchMode, a 20 s bound). A host marked hosts.per_host.<h>.cli_only is never
# reached over ssh: it is listed as not read. Thresholds (config `health`, env CM_HEALTH_<KEY> wins):
#   min_free_disk_gb     hosts.min_free_disk_gb (8): under it, spawn nothing there (SKILL.md § Edge cases)
#   max_load_per_core    health.max_load_per_core (2.0)
#   min_mem_available_pct  health.min_mem_available_pct (15)
# Output, one line per host:
#   HOST <host> disk_free=<n>G load_per_core=<x> mem_available=<p>% ok
#   HOST <host> ... WARN <disk|load|memory>[,...]       act: stop spawning there, find the heavy run, clean by the rule
#   HOST <host> UNREAD <why>                             not read this tick: unknown, never ok
# Exit: 0 every host read and ok; 1 a host over a threshold; 3 none over but a host not read; 2 usage.
# Test hooks: CM_PROC_ROOT (default /proc) and CM_DF_ROOT (the path df reads, default /) for the local host.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"
HOSTS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --host) [ -n "${2:-}" ] || { cm_warn "host-health.sh: --host needs a name"; exit 2; }; HOSTS+=("$2"); shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) cm_warn "host-health.sh: unknown arg: $1"; exit 2 ;;
  esac
  shift
done
num() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }
# a boolean threshold would read as unset and fall back to its default: refuse it (config-check.sh also wants a number)
for k in hosts.min_free_disk_gb health.max_load_per_core health.min_mem_available_pct; do
  [ "$(cm_cfg_json ".$k | type" '"null"')" != '"boolean"' ] || { cm_warn "host-health.sh: $k is a boolean, not a number"; exit 2; }
done
DISK_MIN="${CM_HEALTH_MIN_FREE_DISK_GB:-$(cm_cfg .hosts.min_free_disk_gb 8)}"
LOAD_MAX="${CM_HEALTH_MAX_LOAD_PER_CORE:-$(cm_cfg .health.max_load_per_core 2.0)}"
MEM_MIN="${CM_HEALTH_MIN_MEM_AVAILABLE_PCT:-$(cm_cfg .health.min_mem_available_pct 15)}"
for v in "$DISK_MIN" "$LOAD_MAX" "$MEM_MIN"; do num "$v" || { cm_warn "host-health.sh: a threshold is not a number: $v"; exit 2; }; done
if [ "${#HOSTS[@]}" -eq 0 ]; then
  HOSTS=(local)
  while IFS= read -r h; do [ -n "$h" ] && [ "$h" != local ] && HOSTS+=("$h"); done \
    < <(cm_cfg_json '.hosts.per_host | objects | keys' '[]' | jq -r '.[]' 2>/dev/null)
fi
CLI_ONLY=" $(cm_cli_only_hosts | tr '\n' ' ') "

# The probe prints three numbers: free GB of the root, load per core, MemAvailable percent. Self-contained (shipped over ssh).
probe() {
  local proc="${1:-/proc}" root="${2:-/}" free load cores ma mt
  free="$(df -Pk -- "$root" 2>/dev/null | awk 'NR == 2 { printf "%.1f", int($4 / 104857.6) / 10 }')"
  load="$(awk '{ print $1 }' "$proc/loadavg" 2>/dev/null)"
  cores="$(grep -c '^processor' "$proc/cpuinfo" 2>/dev/null)"; [ "${cores:-0}" -gt 0 ] || cores=1
  ma="$(awk '$1 == "MemAvailable:" { print $2 }' "$proc/meminfo" 2>/dev/null)"; mt="$(awk '$1 == "MemTotal:" { print $2 }' "$proc/meminfo" 2>/dev/null)"
  [ -n "$free" ] && [ -n "$load" ] && [ -n "$ma" ] && [ -n "${mt:-}" ] && [ "$mt" -gt 0 ] || { echo "unreadable"; return 1; }
  awk -v f="$free" -v l="$load" -v c="$cores" -v a="$ma" -v t="$mt" 'BEGIN { printf "%s %.2f %d\n", f, l / c, (a * 100) / t }'
}

bad=0; unread=0
for h in "${HOSTS[@]}"; do
  if [ "$h" = local ]; then out="$(probe "${CM_PROC_ROOT:-/proc}" "${CM_DF_ROOT:-/}")" || out=""
  elif [[ "$CLI_ONLY" == *" $h "* ]]; then echo "HOST $h UNREAD cli_only (no ssh): read its disk, load and memory on the host itself"; unread=1; continue
  else
    target="$(cm_ssh_target "$h")"
    case "$target" in -*|*[[:space:]]*|'') echo "HOST $h UNREAD invalid ssh target"; unread=1; continue ;; esac
    out="$( { declare -f probe; echo probe; } | cm_timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=8 -- "$target" bash -s 2>/dev/null)" || out=""
  fi
  read -r free lpc mem _ <<<"$out"
  if ! num "${free:-}" || ! num "${lpc:-}" || ! num "${mem:-}"; then echo "HOST $h UNREAD ${out:-no answer}"; unread=1; continue; fi
  w=""
  awk -v a="$free" -v b="$DISK_MIN" 'BEGIN { exit !(a < b) }' && w="${w:+$w,}disk"
  awk -v a="$lpc" -v b="$LOAD_MAX" 'BEGIN { exit !(a > b) }' && w="${w:+$w,}load"
  awk -v a="$mem" -v b="$MEM_MIN" 'BEGIN { exit !(a < b) }' && w="${w:+$w,}memory"
  line="HOST $h disk_free=${free}G load_per_core=$lpc mem_available=${mem}%"
  if [ -n "$w" ]; then echo "$line WARN $w"; bad=1; else echo "$line ok"; fi
done
[ "$bad" = 0 ] || exit 1
[ "$unread" = 0 ] || exit 3
exit 0
