#!/usr/bin/env bash
# orphan-check.sh: every fleet session must sit under the concertmaster tree (D-tree).
# Prints ORPHAN-WT (fleet worktree with no parent) and ROOT-TERM (live terminal in a fleet
# repo main checkout, which cannot be parented). Exit 0 if clean, 1 if any found, 2 on usage/config error.
#
#   scripts/orphan-check.sh        # check every reachable host (env CM_ENVS overrides host discovery)
#   CM_ENVS="local mbp5" scripts/orphan-check.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=SCRIPTDIR/lib.sh
. "$HERE/lib.sh"

case "${1:-}" in
  '') ;;
  -h|--help) sed -n '2,/^set -uo/{/^#/p;}' "$0"; exit 0 ;;
  *) cm_warn "orphan-check.sh: unknown arg: $1"; exit 2 ;;
esac
[ $# -eq 0 ] || { cm_warn "orphan-check.sh: too many arguments"; exit 2; }

command -v python3 >/dev/null 2>&1 || { cm_warn "orphan-check.sh: missing dependency: python3"; exit 2; }
CLI="$(cm_cli)" || exit 2
JSAN="$HERE/jsanitize"
jsan() { if [ -x "$JSAN" ]; then "$JSAN"; else cat; fi; }

# Repo list from config (never hard-coded); CM_ORPHAN_REPOS overrides.
if [ -n "${CM_ORPHAN_REPOS:-}" ]; then
  RAW_REPOS="$CM_ORPHAN_REPOS"
else
  RAW_REPOS="${CM_ONLY_REPOS:-} $(cm_cfg .github.only_repos) ${CM_REPO:-} $(cm_cfg .github.main_repo) $(cm_cfg .github.repos_on_request) $(cm_cfg .worktrees.plugly_repo)"
fi
REPOS_RE="$(python3 - "$RAW_REPOS" <<'PY'
import re, sys
parts = [p for p in re.split(r"[\s,|]+", sys.argv[1].strip()) if p]
seen, uniq = set(), []
for p in parts:
    if p not in seen:
        seen.add(p)
        uniq.append(re.escape(p))
print("|".join(uniq))
PY
)"
[ -n "$REPOS_RE" ] || { cm_warn "orphan-check.sh: no repos configured (set github.only_repos or github.main_repo)"; exit 2; }

ROOT_ID_SUFFIX="${CM_ROOT_ID_SUFFIX:-$CM_SELF_WORKTREE}"
SELF_PATH="${CM_SELF_PATH:-$(cm_cfg .worktrees.self_path)}"
IGNORE_HOSTS=" $(cm_cfg .health.ignore_hosts) "

# Environments: CM_ENVS, else `<cli> host list --json`, else local + hosts.per_host keys.
ENV_LIST=""
if [ -n "${CM_ENVS:-}" ]; then
  ENV_LIST="$CM_ENVS"
else
  HL="$("$CLI" host list --json </dev/null 2>/dev/null | jsan || true)"
  ENV_LIST="$(python3 - "$HL" "$IGNORE_HOSTS" <<'PY'
import json, sys
ignore = set(sys.argv[2].split())
try:
    d = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
if not d.get("ok"):
    sys.exit(1)
out = []
for h in ((d.get("result") or {}).get("hosts") or []):
    name = "local" if h.get("kind") == "local" else (h.get("name") or "")
    if name and name not in ignore and name not in out:
        out.append(name)
print(" ".join(out))
PY
)" || ENV_LIST=""
  if [ -z "$ENV_LIST" ]; then
    ENV_LIST="local"
    for h in $(cm_cfg '.hosts.per_host | keys[]' 2>/dev/null || true); do
      case "$IGNORE_HOSTS" in *" $h "*) continue ;; esac
      case " $ENV_LIST " in *" $h "*) ;; *) ENV_LIST="$ENV_LIST $h" ;; esac
    done
  fi
fi

# shellcheck disable=SC2016  # python snippets passed via -c
PAR_PY='import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR")
    sys.exit(0)
w = (d.get("result") or {}).get("worktree") or {}
p = w.get("parentWorktreeId") or ((w.get("crossStoreLineage") or {}).get("parent") or {}).get("workspaceKey")
print("OK" if p else "NONE")'

IDS_PY='import json, re, sys
repos_re = sys.argv[1]
root_suffix = sys.argv[2]
self_path = sys.argv[3]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
ids = set()
mains = set()
pat = re.compile(r"/workspaces/(" + repos_re + r")/")
main_pat = re.compile(r"/(" + repos_re + r")/?$")
def is_root(wid):
    if self_path and (wid == self_path or wid.endswith("::" + self_path)):
        return True
    if not root_suffix:
        return False
    if root_suffix.startswith(("/", "::")):
        return wid.endswith(root_suffix)
    return wid.endswith("/" + root_suffix) or wid.endswith("::" + root_suffix)
def walk(o):
    if isinstance(o, dict):
        i = o.get("id") or o.get("worktreeId")
        p = o.get("path")
        if o.get("isMainWorktree") is True and isinstance(p, str) and p and "/workspaces/" not in p and main_pat.search(p):
            mains.add(p.rstrip("/"))
        elif isinstance(i, str) and "::" in i and pat.search(i):
            if not is_root(i):
                ids.add(i)
        for v in o.values():
            walk(v)
    elif isinstance(o, list):
        for v in o:
            walk(v)
walk(d)
for i in sorted(ids):
    print("ID\t" + i)
for m in sorted(mains):
    print("MAIN\t" + m)'

TERMS_PY='import json, re, sys
repos_re = sys.argv[1]
mains = set(x for x in sys.argv[2].splitlines() if x)
pat = re.compile(r"(/(?:code|plugly|plugly-sync)|^/(?:home|Users)/[^/]+)/(" + repos_re + r")/?$")
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not d.get("ok"):
    sys.exit(1)
for t in ((d.get("result") or {}).get("terminals") or []):
    h = t.get("handle") or ""
    p = (t.get("worktreePath") or "").rstrip("/")
    if not h or not p:
        continue
    if p in mains or ("/workspaces/" not in p and pat.search(p)):
        print(h + "\t" + p)'

found=0
for env in $ENV_LIST; do
  hs=()
  cm_cli_host_into hs "$env" || continue

  wl_parsed="$("$CLI" worktree list ${hs[@]+"${hs[@]}"} --json --limit 10000 </dev/null 2>/dev/null | jsan | python3 -c "$IDS_PY" "$REPOS_RE" "$ROOT_ID_SUFFIX" "$SELF_PATH" 2>/dev/null || true)"
  main_paths=""
  while IFS=$'\t' read -r kind val; do
    [ -n "$kind" ] || continue
    if [ "$kind" = "MAIN" ]; then
      main_paths="${main_paths}${val}"$'\n'
    elif [ "$kind" = "ID" ]; then
      s="$("$CLI" worktree show ${hs[@]+"${hs[@]}"} --worktree "id:$val" --json </dev/null 2>/dev/null | jsan | python3 -c "$PAR_PY" 2>/dev/null || echo "ERR")"
      if [ "$s" != "OK" ]; then
        printf 'ORPHAN-WT %s %s (%s)\n' "$env" "${val##*/workspaces/}" "$s"
        found=1
      fi
    fi
  done <<< "$wl_parsed"

  tl_json="$("$CLI" terminal list ${hs[@]+"${hs[@]}"} --limit 10000 --json </dev/null 2>/dev/null | jsan || true)"
  if [ -n "$tl_json" ] && terms_out="$(printf '%s' "$tl_json" | python3 -c "$TERMS_PY" "$REPOS_RE" "$main_paths" 2>/dev/null)"; then
    while IFS=$'\t' read -r h p; do
      [ -n "$h" ] || continue
      printf 'ROOT-TERM %s %s %s\n' "$env" "$h" "$p"
      found=1
    done <<< "$terms_out"
  else
    while IFS= read -r line; do
      case "$line" in
        term_*)
          h="${line%% *}"
          p="${line##* }"
          p="${p%/}"
          if printf '%s\n' "$p" | grep -qE "(/(code|plugly|plugly-sync)|^/(home|Users)/[^/]+)/($REPOS_RE)$" && ! printf '%s\n' "$p" | grep -q '/workspaces/'; then
            printf 'ROOT-TERM %s %s %s\n' "$env" "$h" "$p"
            found=1
          fi
          ;;
      esac
    done <<< "$("$CLI" terminal list ${hs[@]+"${hs[@]}"} </dev/null 2>/dev/null || true)"
  fi
done

[ "$found" -eq 0 ]
