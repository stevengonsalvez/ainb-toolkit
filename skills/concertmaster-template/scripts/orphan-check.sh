#!/usr/bin/env bash
# orphan-check.sh: every fleet session must sit under the concertmaster tree (D-tree).
# Prints ORPHAN-WT (fleet worktree with no valid parent chain to the configured root),
# UNKNOWN-WT (worktree show failed or returned ok:false), ROOT-TERM (live-PTY terminal
# in a fleet repo main checkout, which cannot be parented), UNREACHABLE (failed,
# truncated, or hostScope-omitted host read, or budget exceeded), and ROOT-UNRESOLVED
# (configured root missing/unverified).
# Exit 0 if clean, 1 if any ORPHAN-WT/UNKNOWN-WT/ROOT-TERM found, 2 on usage/config
# error, 3 on failed/truncated/omitted host read, budget exceeded, or unresolved root (fail closed).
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

TIMEOUT_S="${CM_HOST_TIMEOUT:-30}"
case "$TIMEOUT_S" in ''|*[!0-9]*|0) TIMEOUT_S=30 ;; esac
BUDGET_S="${CM_ORPHAN_BUDGET:-90}"
case "$BUDGET_S" in ''|*[!0-9]*|0) BUDGET_S=90 ;; esac
START_TS="$(date +%s)"

rem_budget() {
  local now rem
  now="$(date +%s)"
  rem=$(( BUDGET_S - (now - START_TS) ))
  printf '%d\n' "$rem"
}

call_timeout() {
  local rem
  rem="$(rem_budget)"
  if [ "$rem" -le 0 ]; then
    printf '0\n'
    return 1
  fi
  if [ "$rem" -lt "$TIMEOUT_S" ]; then
    printf '%d\n' "$rem"
  else
    printf '%d\n' "$TIMEOUT_S"
  fi
  return 0
}

if [ "${CM_ORPHAN_REPOS+x}" = x ]; then
  RAW_REPOS="$CM_ORPHAN_REPOS"
else
  if declare -F cm_plugly_repo >/dev/null 2>&1; then
    _OC_PREPO="$(cm_plugly_repo "")"
  else
    _OC_PREPO="${CM_PLUGLY_REPO:-$(cm_cfg .worktrees.plugly_repo)}"
  fi
  RAW_REPOS="${CM_ONLY_REPOS:-} $(cm_cfg .github.only_repos) ${CM_REPO:-} $(cm_cfg .github.main_repo) $(cm_cfg .github.repos_on_request) $_OC_PREPO"
fi
PATH_MATCH="${CM_PATH_MATCH:-$(cm_cfg .worktrees.path_match)}"
if [ -n "$PATH_MATCH" ]; then
  python3 - "$PATH_MATCH" <<'PY' || { cm_warn "orphan-check.sh: invalid worktrees.path_match regex: $PATH_MATCH"; exit 2; }
import re, sys
try:
    re.compile(sys.argv[1])
except re.error:
    sys.exit(1)
PY
fi

SELF_NAME="${CM_SELF_WORKTREE:-$(cm_cfg .worktrees.self_name)}"
SELF_HOST="${CM_SELF_HOST:-$(cm_cfg .worktrees.self_host "$(cm_cfg .hosts.home local)")}"
# The box running this check is always `local` in the host list. A self_host given by its fleet name (e.g.
# claude-hetzner) means `local` when this machine answers as that name: `hostname -s`, hosts.per_host.<h>.hostname
# or a health.host_aliases name. Without this the root never resolves on its own host and every tick exits 3.
if [ "$SELF_HOST" != local ]; then
  _oc_hn="$(hostname -s 2>/dev/null || hostname 2>/dev/null)"; _oc_hn="$(printf '%s' "${_oc_hn%%.*}" | tr '[:upper:]' '[:lower:]')"
  if [ -n "$_oc_hn" ] && printf '%s' "$CM_CFG_JSON" | jq -e --arg h "$SELF_HOST" --arg n "$_oc_hn" '
       ([$h, (.hosts.per_host[$h].hostname // empty | tostring)] + ((.health.host_aliases[$h] // []) | if type == "array" then . else [] end))
       | map(tostring | ascii_downcase | split(".")[0]) | index($n) != null' >/dev/null 2>&1; then
    SELF_HOST=local
  fi
fi
if [ "${CM_SELF_PATH+x}" = x ]; then
  SELF_PATH="$CM_SELF_PATH"
else
  SELF_PATH="$(cm_cfg .worktrees.self_path "")"
fi
if [ -n "${CM_NEVER_TOUCH+x}" ]; then
  NEVER_TOUCH="$CM_NEVER_TOUCH"
else
  NEVER_TOUCH="$(cm_cfg .worktrees.never_touch)"
fi
IGNORE_HOSTS_JSON="$(cm_cfg_json .health.ignore_hosts '[]')"

# Verify at least one repo or path_match is configured.
if ! python3 - "$RAW_REPOS" "$PATH_MATCH" <<'PY'
import re, sys
repos = [p for p in re.split(r"[\s,|]+", sys.argv[1].strip()) if p]
sys.exit(0 if repos or sys.argv[2].strip() else 1)
PY
then
  cm_warn "orphan-check.sh: no repos configured (set github.only_repos, github.main_repo, or worktrees.path_match)"
  exit 2
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/cm-orphan-check-run.XXXXXX")" || exit 2
trap 'rm -rf -- "${TMP:?}"' EXIT

# Host discovery: CM_ENVS, else `<cli> host list --json`. Failed/truncated host list exits 3.
# Only `local` and `environment` entries are queried; `ssh` targets are reached through `local`
# (their reachability appears in hostScope.omittedHostIds). Names are newline-separated so spaces stay intact.
CM_ENVS_SET=0
printf '[]\n' > "$TMP/known_envs.json"
if [ -n "${CM_ENVS:-}" ]; then
  CM_ENVS_SET=1
  python3 - "$CM_ENVS" <<'PY' > "$TMP/envs.txt"
import sys
raw = sys.argv[1]
items = [line.strip() for line in raw.splitlines() if line.strip()] if "\n" in raw else raw.split()
seen = set()
for x in items:
    if x not in seen:
        seen.add(x)
        print(x)
PY
else
  tmo="$(call_timeout)" || { printf 'UNREACHABLE host-list budget-exceeded\n'; exit 3; }
  hl_rc=0
  hl_raw="$(cm_timeout "$tmo" "$CLI" host list --json </dev/null 2>/dev/null)" || hl_rc=$?
  HL="$(printf '%s' "$hl_raw" | jsan)"
  if [ "$hl_rc" -ne 0 ]; then
    printf 'UNREACHABLE host-list cli-failed(rc=%d)\n' "$hl_rc"
    exit 3
  fi
  if ! python3 - "$HL" "$IGNORE_HOSTS_JSON" "$TMP/known_envs.json" <<'PY' > "$TMP/envs.txt"
import json, sys
try:
    ig_raw = json.loads(sys.argv[2])
    ignore = {str(x) for x in ig_raw if isinstance(x, str) and x} if isinstance(ig_raw, list) else set()
except Exception:
    ignore = set()
ignore_low = {x.lower() for x in ignore}
try:
    d = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
if d.get("ok") is not True:
    sys.exit(1)
res = d.get("result") or {}
hosts = res.get("hosts")
if not isinstance(hosts, list):
    sys.exit(1)
if res.get("truncated") is True:
    sys.exit(2)
tc = res.get("totalCount")
if isinstance(tc, (int, float)) and not isinstance(tc, bool) and tc > len(hosts):
    sys.exit(2)
known_envs = []
out = []
for h in hosts:
    if not isinstance(h, dict):
        continue
    kind = h.get("kind")
    if kind == "ssh":
        continue
    if kind == "environment":
        for k in ("id", "name"):
            v = h.get(k)
            if isinstance(v, str) and v:
                known_envs.append(v)
    if kind == "local":
        name = "local"
    else:
        name = h.get("name") or h.get("id") or ""
    hid = h.get("id") or ""
    if not name:
        continue
    if name in ignore or name.lower() in ignore_low or (hid and (hid in ignore or hid.lower() in ignore_low)):
        continue
    if name not in out:
        out.append(name)
with open(sys.argv[3], "w") as fh:
    json.dump(known_envs, fh)
for x in out:
    print(x)
PY
  then
    printf 'UNREACHABLE host-list invalid-or-truncated\n'
    exit 3
  fi
fi

# Phase 1: collect repo list, worktree ps (with installationId + instanceId + hostScope), and terminal list per host.
host_idx=0
printf '' > "$TMP/hosts.tsv"
while IFS= read -r env <&3; do
  [ -n "$env" ] || continue
  host_idx=$((host_idx + 1))
  hdir="$TMP/h$host_idx"
  mkdir -p "$hdir"
  printf '%s\t%s\n' "$env" "$hdir" >> "$TMP/hosts.tsv"
  hs=()
  if ! cm_cli_host_into hs "$env" 2>/dev/null; then
    printf 'bad-host-selector\n' > "$hdir/selector.err"
    continue
  fi

  if ! tmo="$(call_timeout)"; then
    printf 'budget-exceeded\n' > "$hdir/budget.err"
    continue
  fi
  rl_rc=0
  rl_raw="$(cm_timeout "$tmo" "$CLI" repo list ${hs[@]+"${hs[@]}"} --json </dev/null 2>/dev/null)" || rl_rc=$?
  printf '%d\n' "$rl_rc" > "$hdir/rl.rc"
  printf '%s' "$rl_raw" | jsan > "$hdir/rl.json"

  if ! tmo="$(call_timeout)"; then
    printf 'budget-exceeded\n' > "$hdir/budget.err"
    continue
  fi
  ps_rc=0
  ps_raw="$(cm_timeout "$tmo" "$CLI" worktree ps ${hs[@]+"${hs[@]}"} --json --limit 10000 </dev/null 2>/dev/null)" || ps_rc=$?
  printf '%d\n' "$ps_rc" > "$hdir/ps.rc"
  printf '%s' "$ps_raw" | jsan > "$hdir/ps.json"

  if ! tmo="$(call_timeout)"; then
    printf 'budget-exceeded\n' > "$hdir/budget.err"
    continue
  fi
  tl_rc=0
  tl_raw="$(cm_timeout "$tmo" "$CLI" terminal list ${hs[@]+"${hs[@]}"} --limit 10000 --json </dev/null 2>/dev/null)" || tl_rc=$?
  printf '%d\n' "$tl_rc" > "$hdir/tl.rc"
  printf '%s' "$tl_raw" | jsan > "$hdir/tl.json"
done 3< "$TMP/envs.txt"

# Phase 2: parse host inventories, validate completeness, emit ROOT-TERM and UNREACHABLE,
# and list every worktree (in-scope candidates + ancestors) that needs `worktree show`.
# shellcheck disable=SC2153  # CM_ORG, CM_EXCLUDE_REPOS, CM_SELF_* are assigned in lib.sh
export OC_TMP="$TMP" OC_ORG="$CM_ORG" OC_REPOS="$RAW_REPOS" OC_EXCLUDE_REPOS="$CM_EXCLUDE_REPOS" \
       OC_PATH_MATCH="$PATH_MATCH" OC_SELF_NAME="$SELF_NAME" OC_SELF_HOST="$SELF_HOST" \
       OC_SELF_PATH="$SELF_PATH" OC_NEVER_TOUCH="$NEVER_TOUCH" \
       OC_IGNORE_HOSTS_JSON="$IGNORE_HOSTS_JSON" OC_CM_ENVS_SET="$CM_ENVS_SET"

python3 - <<'PY' > "$TMP/phase2.out"
import fnmatch, json, os, re, sys, urllib.parse

tmp = os.environ["OC_TMP"]
org = os.environ["OC_ORG"].strip().lower()
raw_repos = [p.lower() for p in re.split(r"[\s,|]+", os.environ["OC_REPOS"].strip()) if p]
canonical_targets = set()
for item in raw_repos:
    item = item.lstrip("/")
    if "/" in item:
        canonical_targets.add(item)
    elif org:
        canonical_targets.add(f"{org}/{item}")
    else:
        canonical_targets.add(item)
exclude_globs = [p.lower() for p in os.environ["OC_EXCLUDE_REPOS"].split() if p]
path_match_raw = os.environ["OC_PATH_MATCH"].strip()
path_match_re = re.compile(path_match_raw) if path_match_raw else None
self_name = os.environ["OC_SELF_NAME"].strip().lower()
self_host = os.environ["OC_SELF_HOST"].strip()
self_path = os.environ["OC_SELF_PATH"].strip().rstrip("/")
never_touch_set = {p.lower() for p in re.split(r"[\s,]+", os.environ["OC_NEVER_TOUCH"].strip()) if p}
cm_envs_set = os.environ["OC_CM_ENVS_SET"] == "1"
try:
    ig_raw = json.loads(os.environ["OC_IGNORE_HOSTS_JSON"])
    ignore_hosts_low = {str(x).lower() for x in ig_raw if isinstance(x, str) and x} if isinstance(ig_raw, list) else set()
except Exception:
    ignore_hosts_low = set()
try:
    known_envs = set(json.load(open(os.path.join(tmp, "known_envs.json"))))
except Exception:
    known_envs = set()

def norm(p):
    return p.rstrip("/") if isinstance(p, str) else ""

def read_rc(path):
    try:
        return int(open(path).read().strip())
    except Exception:
        return 1

def check_omitted_hosts(scope):
    if not isinstance(scope, dict):
        return []
    omitted = scope.get("omittedHostIds")
    if not isinstance(omitted, list):
        return []
    bad_hosts = []
    for hid in omitted:
        if not isinstance(hid, str) or not hid:
            bad_hosts.append(repr(hid))
            continue
        if hid.startswith("runtime:"):
            eid = urllib.parse.unquote(hid[len("runtime:"):])
            if cm_envs_set or eid in known_envs or eid.lower() in ignore_hosts_low:
                continue
            bad_hosts.append(hid)
        else:
            bare = hid[len("ssh:"):] if hid.startswith("ssh:") else hid
            if hid.lower() in ignore_hosts_low or bare.lower() in ignore_hosts_low:
                continue
            bad_hosts.append(hid)
    return bad_hosts

def load_list(hdir, stem, key):
    rc = read_rc(os.path.join(hdir, f"{stem}.rc"))
    if rc != 0:
        return None, None, f"{stem}-failed(rc={rc})", False, []
    try:
        with open(os.path.join(hdir, f"{stem}.json")) as fh:
            d = json.load(fh)
    except Exception:
        return None, None, f"{stem}-invalid-json", False, []
    if not isinstance(d, dict) or d.get("ok") is not True:
        return None, None, f"{stem}-not-ok", False, []
    res = d.get("result")
    if not isinstance(res, dict) or not isinstance(res.get(key), list):
        return None, None, f"{stem}-bad-shape", False, []
    rows = res[key]
    trunc = res.get("truncated") is True
    tc = res.get("totalCount")
    if isinstance(tc, (int, float)) and not isinstance(tc, bool) and tc > len(rows):
        trunc = True
    omitted = check_omitted_hosts(res.get("hostScope"))
    return rows, res, None, trunc, omitted

def extract_owner_repo(gri):
    if not isinstance(gri, dict):
        return ""
    ck = gri.get("canonicalKey") or ""
    if isinstance(ck, str) and ck.strip():
        parts = [x for x in ck.strip().strip("/").split("/") if x]
        if len(parts) >= 3 and ("." in parts[0] or ":" in parts[0] or parts[0].lower() == "localhost"):
            return "/".join(parts[1:]).lower()
        if len(parts) >= 2:
            return "/".join(parts).lower()
    ru = gri.get("remoteUrl") or ""
    if isinstance(ru, str) and ru.strip():
        s = ru.strip().rstrip("/")
        if s.endswith(".git"):
            s = s[:-4]
        path = ""
        if "://" in s:
            try:
                parsed = urllib.parse.urlparse(s)
                path = (parsed.path or "").strip("/")
            except Exception:
                path = ""
        elif ":" in s:
            path = s.split(":", 1)[1].strip("/")
        if "/" in path:
            return path.lower()
    return ""

def is_excluded_repo(owner_repo, *bare_names):
    if not exclude_globs:
        return False
    candidates_ex = []
    if owner_repo:
        candidates_ex.append(owner_repo)
        candidates_ex.append(owner_repo.split("/")[-1])
    for bn in bare_names:
        if bn:
            candidates_ex.append(bn)
    for cand in candidates_ex:
        for pat in exclude_globs:
            if fnmatch.fnmatchcase(cand, pat):
                return True
    return False

def repo_in_scope(owner_repo, bare_name, rpath, is_folder):
    if is_folder:
        return False
    if is_excluded_repo(owner_repo, bare_name):
        return False
    if canonical_targets:
        if owner_repo:
            return owner_repo in canonical_targets
        if org:
            return False
        return bool(bare_name and bare_name in canonical_targets)
    if org and owner_repo and owner_repo.split("/")[0] != org:
        return False
    return bool(path_match_re and rpath and path_match_re.search(rpath))

def is_live_pty(t):
    if t.get("exitCause") is not None:
        return False
    v = t.get("verdict")
    if v is not None:
        return v == "live"
    pty_id = t.get("ptyId")
    if isinstance(pty_id, str) and len(pty_id) > 0:
        if t.get("connected") is False or t.get("writable") is False:
            return False
        return True
    if t.get("connected") is True and t.get("writable") is True:
        if "ptyId" in t and pty_id is None:
            return False
        return True
    return False

unreach = []
root_terms = []
checked_hosts = set()
unreach_wl_hosts = set()
host_inst = {}    # env -> installationId
all_wt = {}       # (env, wid) -> dict
candidates = []   # (env, wid, label)

with open(os.path.join(tmp, "hosts.tsv")) as fh:
    host_rows = [line.rstrip("\n").split("\t") for line in fh if line.strip()]

host_data = {}
for env, hdir in host_rows:
    checked_hosts.add(env)
    if os.path.exists(os.path.join(hdir, "selector.err")):
        unreach.append((env, "bad-host-selector"))
        unreach_wl_hosts.add(env)
        continue
    if os.path.exists(os.path.join(hdir, "budget.err")):
        unreach.append((env, "budget-exceeded"))
        unreach_wl_hosts.add(env)
        continue

    repos, _, rl_err, rl_trunc, _ = load_list(hdir, "rl", "repos")
    if rl_err:
        unreach.append((env, rl_err))
    elif rl_trunc:
        unreach.append((env, "repo-list-truncated"))

    wts, ps_res, ps_err, ps_trunc, ps_omitted = load_list(hdir, "ps", "worktrees")
    if ps_err:
        unreach.append((env, ps_err))
        unreach_wl_hosts.add(env)
    else:
        if ps_trunc:
            unreach.append((env, "worktree-list-truncated"))
            unreach_wl_hosts.add(env)
        for oh in ps_omitted:
            unreach.append((env, f"worktree-omitted-host({oh})"))
            unreach_wl_hosts.add(env)
        inst_val = ps_res.get("installationId") if isinstance(ps_res, dict) else ""
        if isinstance(inst_val, str) and inst_val:
            host_inst[env] = inst_val

    terms, _, tl_err, tl_trunc, tl_omitted = load_list(hdir, "tl", "terminals")
    if tl_err:
        unreach.append((env, tl_err))
    else:
        if tl_trunc:
            unreach.append((env, "terminal-list-truncated"))
        for oh in tl_omitted:
            unreach.append((env, f"terminal-omitted-host({oh})"))

    repo_map = {}
    main_repo_paths = set()
    if repos:
        for r in repos:
            if not isinstance(r, dict):
                continue
            rid = r.get("id") or ""
            is_folder_r = r.get("kind") == "folder"
            owner_repo = extract_owner_repo(r.get("gitRemoteIdentity") or {})
            rpath = norm(r.get("path") or "")
            rdisp = (r.get("displayName") or r.get("name") or (os.path.basename(rpath) if rpath else "")).lower()
            rname = owner_repo.split("/")[-1] if owner_repo else rdisp
            in_scope_r = repo_in_scope(owner_repo, rdisp, rpath, is_folder_r)
            label_r = owner_repo or rdisp or rid
            if rid:
                repo_map[rid] = {
                    "is_folder": is_folder_r,
                    "in_scope": in_scope_r,
                    "owner_repo": owner_repo,
                    "rname": rname,
                    "rdisp": rdisp,
                    "label": label_r,
                    "path": rpath,
                }
            if in_scope_r and rpath:
                rtoks = {x for x in (owner_repo, rname, rdisp) if x} | {s for s in rpath.lower().split("/") if s}
                if not (rtoks & never_touch_set):
                    main_repo_paths.add(rpath)

    host_data[env] = {"repo_map": repo_map, "main_repo_paths": main_repo_paths, "wts": wts or [], "terms": terms or []}

    for w in (wts or []):
        if not isinstance(w, dict) or w.get("isArchived") is True:
            continue
        wid = w.get("worktreeId") or w.get("id") or ""
        wpath = norm(w.get("path") or "")
        if not wid:
            continue
        rid = w.get("repoId") or ""
        rinfo = repo_map.get(rid) if rid else None
        is_folder_w = (
            w.get("workspaceKind") == "folder-workspace"
            or wid.startswith("folder:")
            or (rinfo is not None and rinfo["is_folder"])
            or (w.get("branch") == "" and w.get("head") == "")
        )
        w_owner_repo = extract_owner_repo(w.get("gitRemoteIdentity") or {})
        w_bare = ""
        for k in ("repoName", "repo"):
            rv = w.get(k)
            if isinstance(rv, str) and rv:
                w_bare = rv.lower()
                break
        if is_folder_w:
            in_scope = False
        elif rinfo is not None:
            in_scope = rinfo["in_scope"]
        elif w_owner_repo:
            in_scope = repo_in_scope(w_owner_repo, w_bare, wpath, False)
        elif "/" in w_bare:
            in_scope = repo_in_scope(w_bare, w_bare.split("/")[-1], wpath, False)
        elif canonical_targets:
            if org:
                in_scope = False
            else:
                in_scope = repo_in_scope("", w_bare, wpath, False)
        else:
            in_scope = (not is_excluded_repo("", w_bare)) and bool(path_match_re and wpath and path_match_re.search(wpath))

        toks = set()
        if rinfo is not None:
            for x in (rinfo["owner_repo"], rinfo["rname"], rinfo["rdisp"]):
                if x:
                    toks.add(x)
        elif w_bare:
            toks.add(w_bare)
        if wpath:
            toks.add(os.path.basename(wpath).lower())
            toks |= {s for s in wpath.lower().split("/") if s}
        dn = w.get("displayName")
        if isinstance(dn, str) and dn:
            toks.add(dn.lower())
        toks.add(wid.lower())
        nt = bool(toks & never_touch_set)

        rlabel = (rinfo["label"] if rinfo is not None else (w_owner_repo or w_bare))
        inst_id = w.get("worktreeInstanceId") or w.get("instanceId") or ""
        rec = {
            "env": env,
            "wid": wid,
            "path": wpath,
            "displayName": dn if isinstance(dn, str) else "",
            "instanceId": inst_id,
            "isMain": (w.get("isMainWorktree") is True) and not is_folder_w,
            "isFolder": is_folder_w,
            "parentWorktreeId": w.get("parentWorktreeId") or "",
            "rlabel": rlabel,
            "inScope": in_scope,
            "neverTouch": nt,
        }
        all_wt[(env, wid)] = rec

# Resolve the ONE configured root on self_host.
root_key = None
if self_path:
    for (env, wid), rec in all_wt.items():
        if env == self_host and not rec["isFolder"] and rec["path"] == self_path:
            root_key = (env, wid)
            break
elif self_name:
    matches = [
        (env, wid)
        for (env, wid), rec in all_wt.items()
        if env == self_host
        and rec["inScope"]
        and not rec["isMain"]
        and not rec["isFolder"]
        and not rec["neverTouch"]
        and (
            (rec["path"] and os.path.basename(rec["path"]).lower() == self_name)
            or rec["displayName"].lower() == self_name
        )
    ]
    if len(matches) == 1:
        root_key = matches[0]
    elif len(matches) > 1:
        unreach.append((self_host, "ambiguous-root-worktree"))

# Fail closed if the configured root could not be resolved; never emit ORPHAN-WT lines.
root_unresolved = None
if root_key is None:
    root_unresolved = (self_host or "(unset)", self_path or self_name or "(unset)")
else:
    # Collect main-checkout IDs/paths and ROOT-TERM hits, plus candidate worktrees to verify.
    for env, hd in host_data.items():
        main_ids = set()
        main_paths = set(hd["main_repo_paths"])
        wt_by_id_host = {wid: rec for (e, wid), rec in all_wt.items() if e == env}
        wt_by_path_host = {}
        for (e, wid), rec in all_wt.items():
            if e != env or not rec["path"]:
                continue
            # Prefer non-folder records if a folder workspace shares a path with a git repo.
            prev = wt_by_path_host.get(rec["path"])
            if prev is None or (prev["isFolder"] and not rec["isFolder"]):
                wt_by_path_host[rec["path"]] = rec

        for (e, wid), rec in all_wt.items():
            if e != env or not rec["inScope"] or rec["neverTouch"] or rec["isFolder"]:
                continue
            if rec["isMain"]:
                main_ids.add(wid)
                if rec["path"]:
                    main_paths.add(rec["path"])
            elif (env, wid) != root_key:
                base = os.path.basename(rec["path"]) if rec["path"] else wid
                rlabel = rec["rlabel"]
                label = f"{rlabel}/{base}" if rlabel and "/" not in base else (rec["path"] or wid)
                candidates.append((env, wid, label))

        for t in hd["terms"]:
            if not isinstance(t, dict) or not is_live_pty(t):
                continue
            h = t.get("handle") or ""
            if not h:
                continue
            tid = t.get("worktreeId") or ""
            tpath = norm(t.get("worktreePath") or "")
            # Honour never_touch on terminals too.
            t_toks = {s for s in tpath.lower().split("/") if s} if tpath else set()
            if tid:
                t_toks.add(tid.lower())
            if tid in wt_by_id_host and wt_by_id_host[tid]["neverTouch"]:
                continue
            if tpath in wt_by_path_host and wt_by_path_host[tpath]["neverTouch"]:
                continue
            if t_toks & never_touch_set:
                continue

            # Join terminal to worktree row by ID first, then path.
            matched_rec = wt_by_id_host.get(tid) if tid else None
            if matched_rec is None and tpath:
                matched_rec = wt_by_path_host.get(tpath)

            if matched_rec is not None:
                if matched_rec["inScope"] and not matched_rec["isFolder"] and matched_rec["isMain"]:
                    root_terms.append((env, h, tpath or matched_rec["path"]))
            else:
                if (tid and tid in main_ids) or (tpath and tpath in main_paths):
                    root_terms.append((env, h, tpath))

# Emit state for Phase 3 (show fetching + parent chain resolution).
state = {
    "unreach": unreach,
    "root_terms": root_terms,
    "checked_hosts": sorted(checked_hosts),
    "unreach_wl_hosts": sorted(unreach_wl_hosts),
    "host_inst": host_inst,
    "self_host": self_host,
    "root_key": list(root_key) if root_key else None,
    "root_unresolved": list(root_unresolved) if root_unresolved else None,
    "all_wt": {f"{e}\t{wid}": rec for (e, wid), rec in all_wt.items()},
    "candidates": candidates,
}
with open(os.path.join(tmp, "state.json"), "w") as fh:
    json.dump(state, fh)

for env, wid, _ in candidates:
    print(f"SHOW\t{env}\t{wid}")
PY

# Phase 3: fetch `worktree show` for candidates and on-demand ancestors lacking parentWorktreeId
# under cm_timeout and overall CM_ORPHAN_BUDGET, then resolve parent chains to the configured root.
mkdir -p "$TMP/shows"
show_idx=0
printf '' > "$TMP/shows.tsv"

fetch_show() {
  local env="$1" wid="$2" hs=() rc=0 raw="" tmo
  if [ -f "$TMP/budget.err" ]; then
    return 1
  fi
  if awk -v e="$env" -v w="$wid" -F '\t' '$1 == e && $2 == w { found=1; exit } END { exit !found }' "$TMP/shows.tsv" 2>/dev/null; then
    return 0
  fi
  if ! tmo="$(call_timeout)"; then
    printf '%s\n' "$env" > "$TMP/budget.err"
    return 1
  fi
  show_idx=$((show_idx + 1))
  local out="$TMP/shows/s$show_idx.json"
  if ! cm_cli_host_into hs "$env" 2>/dev/null; then
    printf '%s\t%s\t%d\t%s\n' "$env" "$wid" 2 "$out" >> "$TMP/shows.tsv"
    return 0
  fi
  raw="$(cm_timeout "$tmo" "$CLI" worktree show ${hs[@]+"${hs[@]}"} --worktree "id:$wid" --json </dev/null 2>/dev/null)" || rc=$?
  printf '%s' "$raw" | jsan > "$out"
  printf '%s\t%s\t%d\t%s\n' "$env" "$wid" "$rc" "$out" >> "$TMP/shows.tsv"
  if [ "$rc" -eq 124 ] && ! call_timeout >/dev/null; then
    printf '%s\n' "$env" > "$TMP/budget.err"
    return 1
  fi
  return 0
}

while IFS=$'\t' read -r tag env wid; do
  [ "$tag" = "SHOW" ] || continue
  fetch_show "$env" "$wid" || break
done < "$TMP/phase2.out"

# Iteratively resolve ancestors (walking known local edges first before cross-store lookup)
# without querying unrelated worktrees outside the candidate chains.
hop_pass=0
while [ ! -f "$TMP/budget.err" ] && [ "$hop_pass" -lt 16 ]; do
  hop_pass=$((hop_pass + 1))
  need="$(python3 - "$TMP/state.json" "$TMP/shows.tsv" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
rk = tuple(st["root_key"]) if st["root_key"] else None
host_inst = st.get("host_inst") or {}
inst_to_hosts = {}
for e, iid in host_inst.items():
    if iid:
        inst_to_hosts.setdefault(iid, []).append(e)
all_wt = {(r["env"], r["wid"]): r for r in st["all_wt"].values()}
by_env_inst = {}
for k, r in all_wt.items():
    if r.get("instanceId"):
        by_env_inst.setdefault((r["env"], r["instanceId"]), []).append(k)
shows = {}
with open(sys.argv[2]) as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        env, wid, rc_s, fpath = line.split("\t", 3)
        if int(rc_s) != 0:
            shows[(env, wid)] = None
            continue
        try:
            d = json.load(open(fpath))
            w = (d.get("result") or {}).get("worktree") if d.get("ok") is True else None
            shows[(env, wid)] = w if isinstance(w, dict) else None
        except Exception:
            shows[(env, wid)] = None

missing = set()
for k, w0 in list(shows.items()):
    if not w0:
        continue
    cur = k
    visited = set()
    while cur not in visited:
        visited.add(cur)
        if rk and cur == rk:
            break
        if cur in shows:
            w = shows[cur]
            if not w:
                break
            p_local = w.get("parentWorktreeId") or ""
            if p_local:
                cur = (cur[0], p_local)
                continue
            pc = (w.get("crossStoreLineage") or {}).get("parent")
            if isinstance(pc, dict):
                p_install = pc.get("installationId") or ""
                p_inst = pc.get("instanceId") or ""
                if p_install and p_inst:
                    ih = inst_to_hosts.get(p_install, [])
                    if len(ih) == 1:
                        matches = by_env_inst.get((ih[0], p_inst), [])
                        if len(matches) == 1:
                            cur = matches[0]
                            continue
            break
        elif cur in all_wt:
            p_local = all_wt[cur].get("parentWorktreeId") or ""
            if p_local:
                cur = (cur[0], p_local)
                continue
            missing.add(cur)
            break
        else:
            break

for e, wid in sorted(missing):
    print(f"{e}\t{wid}")
PY
)"
  [ -n "$need" ] || break
  while IFS=$'\t' read -r env wid; do
    if [ -n "$env" ] && [ -n "$wid" ]; then
      fetch_show "$env" "$wid" || break
    fi
  done <<< "$need"
done

python3 - "$TMP/state.json" "$TMP/shows.tsv" "$TMP/budget.err" <<'PY'
import json, os, sys

st = json.load(open(sys.argv[1]))
budget_file = sys.argv[3]
shows = {}
with open(sys.argv[2]) as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        env, wid, rc_s, fpath = line.split("\t", 3)
        rc = int(rc_s)
        if rc != 0:
            shows[(env, wid)] = ("ERR", None)
            continue
        try:
            d = json.load(open(fpath))
        except Exception:
            shows[(env, wid)] = ("ERR", None)
            continue
        if not isinstance(d, dict) or d.get("ok") is not True:
            shows[(env, wid)] = ("ERR", None)
            continue
        w = (d.get("result") or {}).get("worktree")
        if not isinstance(w, dict):
            shows[(env, wid)] = ("ERR", None)
            continue
        shows[(env, wid)] = ("OK", w)

all_wt = {}
by_env_inst = {}
for _, rec in st["all_wt"].items():
    k = (rec["env"], rec["wid"])
    # Enrich instanceId from `worktree show` if `worktree ps` omitted it.
    if not rec.get("instanceId"):
        sh_st, sh_w = shows.get(k, (None, None))
        if sh_st == "OK" and isinstance(sh_w, dict) and isinstance(sh_w.get("instanceId"), str):
            rec["instanceId"] = sh_w["instanceId"]
    all_wt[k] = rec
    if rec.get("instanceId"):
        by_env_inst.setdefault((rec["env"], rec["instanceId"]), []).append(k)

host_inst = st.get("host_inst") or {}
inst_to_hosts = {}
for e, iid in host_inst.items():
    if iid:
        inst_to_hosts.setdefault(iid, []).append(e)

root_key = tuple(st["root_key"]) if st["root_key"] else None
checked_hosts = set(st["checked_hosts"])
unreach_wl_hosts = set(st["unreach_wl_hosts"])
self_host = st["self_host"]

unreach_lines = list(st["unreach"])
if os.path.exists(budget_file):
    try:
        benv = open(budget_file).read().strip() or (self_host or "local")
    except Exception:
        benv = self_host or "local"
    unreach_lines.append((benv, "budget-exceeded"))
found_lines = []

def resolve_cross(p_cross):
    p_install = p_cross.get("installationId") or ""
    p_inst = p_cross.get("instanceId") or ""
    p_env_hint = p_cross.get("environment") or p_cross.get("environmentName") or ""

    if not p_install or not p_inst:
        return None, None

    ih = inst_to_hosts.get(p_install, [])
    if len(ih) > 1:
        # Two hosts reporting the same installationId (copied profile): neither is unique.
        return None, None
    if len(ih) == 1:
        target_env = ih[0]
        matches = by_env_inst.get((target_env, p_inst), [])
        if len(matches) == 1:
            return matches[0], None
        if len(matches) > 1:
            return None, None
        if target_env in unreach_wl_hosts:
            return None, (target_env, "parent-unverified")
        return None, None

    if p_env_hint and (p_env_hint in unreach_wl_hosts or p_env_hint not in checked_hosts):
        return None, (p_env_hint, "parent-unverified")
    if unreach_wl_hosts or (self_host and self_host not in checked_hosts):
        host_tag = self_host if (self_host and self_host not in checked_hosts) else sorted(unreach_wl_hosts)[0]
        return None, (host_tag, "parent-unverified")
    return None, None

def get_parent_edge(cur_env, cur_wid):
    sh_st, sh_w = shows.get((cur_env, cur_wid), (None, None))
    if sh_st == "ERR":
        return "ERR", None
    if sh_st == "OK":
        p_local = sh_w.get("parentWorktreeId") or ""
        p_cross = (sh_w.get("crossStoreLineage") or {}).get("parent")
        if p_local:
            return "LOCAL", p_local
        if isinstance(p_cross, dict) and (p_cross.get("installationId") or p_cross.get("instanceId") or p_cross.get("workspaceKey")):
            return "CROSS", p_cross
        return "NONE", None
    rec = all_wt.get((cur_env, cur_wid))
    if rec and rec.get("parentWorktreeId"):
        return "LOCAL", rec["parentWorktreeId"]
    return "NONE", None

if not os.path.exists(budget_file):
    for env, wid, label in st["candidates"]:
        sh_st, _ = shows.get((env, wid), ("ERR", None))
        if sh_st == "ERR":
            found_lines.append(f"UNKNOWN-WT {env} {label} (ERR)")
            continue

        cur = (env, wid)
        visited = set()
        hop = 0
        while True:
            if root_key and cur == root_key:
                break
            if cur in visited or hop > 64:
                found_lines.append(f"ORPHAN-WT {env} {label} (CYCLE)")
                break
            visited.add(cur)
            kind, val = get_parent_edge(cur[0], cur[1])
            if kind == "ERR":
                found_lines.append(f"UNKNOWN-WT {env} {label} (ERR)")
                break
            if kind == "NONE":
                tag = "NONE" if hop == 0 else "BROKEN-CHAIN"
                found_lines.append(f"ORPHAN-WT {env} {label} ({tag})")
                break
            if kind == "LOCAL":
                nxt = (cur[0], val)
                if root_key and nxt == root_key:
                    break
                if nxt in all_wt:
                    cur = nxt
                    hop += 1
                    continue
                if cur[0] in unreach_wl_hosts:
                    unreach_lines.append((cur[0], "parent-unverified"))
                else:
                    found_lines.append(f"ORPHAN-WT {env} {label} (MISSING-PARENT)")
                break
            if kind == "CROSS":
                nxt, unreach_info = resolve_cross(val)
                if unreach_info:
                    unreach_lines.append(unreach_info)
                    break
                if nxt is None:
                    found_lines.append(f"ORPHAN-WT {env} {label} (MISSING-PARENT)")
                    break
                if root_key and nxt == root_key:
                    break
                cur = nxt
                hop += 1

    for env, h, p in st["root_terms"]:
        found_lines.append(f"ROOT-TERM {env} {h} {p}")

seen_u = set()
for env, reason in unreach_lines:
    key = (env, reason)
    if key in seen_u:
        continue
    seen_u.add(key)
    print(f"UNREACHABLE {env} {reason}")

root_unresolved = st.get("root_unresolved")
if root_unresolved:
    print(f"ROOT-UNRESOLVED {root_unresolved[0]} {root_unresolved[1]}")
    sys.exit(3)

for line in found_lines:
    print(line)

if seen_u:
    sys.exit(3)
if found_lines:
    sys.exit(1)
sys.exit(0)
PY
