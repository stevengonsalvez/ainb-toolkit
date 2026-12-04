#!/usr/bin/env bash
# orphan-check.sh: every fleet session must sit under the concertmaster tree (D-tree).
# Prints ORPHAN-WT (fleet worktree with no valid parent chain to the configured root),
# UNKNOWN-WT (worktree show failed or returned ok:false), ROOT-TERM (live-PTY terminal
# in a fleet repo main checkout, which cannot be parented), UNREACHABLE (failed or
# truncated host read), and ROOT-UNRESOLVED (configured root missing/unverified).
# Exit 0 if clean, 1 if any ORPHAN-WT/UNKNOWN-WT/ROOT-TERM found, 2 on usage/config
# error, 3 on failed/truncated host read or unresolved root (fail closed).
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

if [ -n "${CM_ORPHAN_REPOS:-}" ]; then
  RAW_REPOS="$CM_ORPHAN_REPOS"
else
  if declare -F cm_plugly_repo >/dev/null 2>&1; then
    _OC_PREPO="$(cm_plugly_repo)"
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
SELF_PATH="${CM_SELF_PATH:-$(cm_cfg .worktrees.self_path "")}"
if [ -n "${CM_NEVER_TOUCH+x}" ]; then
  NEVER_TOUCH="$CM_NEVER_TOUCH"
else
  NEVER_TOUCH="$(cm_cfg .worktrees.never_touch)"
fi
IGNORE_HOSTS=" $(cm_cfg .health.ignore_hosts) "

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
ENV_LIST=""
if [ -n "${CM_ENVS:-}" ]; then
  ENV_LIST="$CM_ENVS"
else
  hl_rc=0
  hl_raw="$(cm_timeout "$TIMEOUT_S" "$CLI" host list --json </dev/null 2>/dev/null)" || hl_rc=$?
  HL="$(printf '%s' "$hl_raw" | jsan)"
  if [ "$hl_rc" -ne 0 ]; then
    printf 'UNREACHABLE host-list cli-failed(rc=%d)\n' "$hl_rc"
    exit 3
  fi
  if ! ENV_LIST="$(python3 - "$HL" "$IGNORE_HOSTS" <<'PY'
import json, sys
ignore = set(sys.argv[2].split())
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
out = []
for h in hosts:
    if not isinstance(h, dict):
        continue
    name = "local" if h.get("kind") == "local" else (h.get("name") or "")
    if name and name not in ignore and name not in out:
        out.append(name)
print(" ".join(out))
PY
  )"; then
    printf 'UNREACHABLE host-list invalid-or-truncated\n'
    exit 3
  fi
fi

# Phase 1: collect repo list, worktree list, and terminal list for every host.
host_idx=0
printf '' > "$TMP/hosts.tsv"
for env in $ENV_LIST; do
  host_idx=$((host_idx + 1))
  hdir="$TMP/h$host_idx"
  mkdir -p "$hdir"
  printf '%s\t%s\n' "$env" "$hdir" >> "$TMP/hosts.tsv"
  hs=()
  if ! cm_cli_host_into hs "$env" 2>/dev/null; then
    printf 'bad-host-selector\n' > "$hdir/selector.err"
    continue
  fi

  rl_rc=0
  rl_raw="$(cm_timeout "$TIMEOUT_S" "$CLI" repo list ${hs[@]+"${hs[@]}"} --json </dev/null 2>/dev/null)" || rl_rc=$?
  printf '%d\n' "$rl_rc" > "$hdir/rl.rc"
  printf '%s' "$rl_raw" | jsan > "$hdir/rl.json"

  wl_rc=0
  wl_raw="$(cm_timeout "$TIMEOUT_S" "$CLI" worktree list ${hs[@]+"${hs[@]}"} --json --limit 10000 </dev/null 2>/dev/null)" || wl_rc=$?
  printf '%d\n' "$wl_rc" > "$hdir/wl.rc"
  printf '%s' "$wl_raw" | jsan > "$hdir/wl.json"

  tl_rc=0
  tl_raw="$(cm_timeout "$TIMEOUT_S" "$CLI" terminal list ${hs[@]+"${hs[@]}"} --limit 10000 --json </dev/null 2>/dev/null)" || tl_rc=$?
  printf '%d\n' "$tl_rc" > "$hdir/tl.rc"
  printf '%s' "$tl_raw" | jsan > "$hdir/tl.json"
done

# Phase 2: parse host inventories, validate completeness, emit ROOT-TERM and UNREACHABLE,
# and list every worktree (in-scope candidates + ancestors) that needs `worktree show`.
export OC_TMP="$TMP" OC_REPOS="$RAW_REPOS" OC_PATH_MATCH="$PATH_MATCH" \
       OC_SELF_NAME="$SELF_NAME" OC_SELF_HOST="$SELF_HOST" OC_SELF_PATH="$SELF_PATH" \
       OC_NEVER_TOUCH="$NEVER_TOUCH"

python3 - <<'PY' > "$TMP/phase2.out"
import json, os, re, sys

tmp = os.environ["OC_TMP"]
repos_set = {p.lower() for p in re.split(r"[\s,|]+", os.environ["OC_REPOS"].strip()) if p}
path_match_raw = os.environ["OC_PATH_MATCH"].strip()
path_match_re = re.compile(path_match_raw) if path_match_raw else None
self_name = os.environ["OC_SELF_NAME"].strip().lower()
self_host = os.environ["OC_SELF_HOST"].strip()
self_path = os.environ["OC_SELF_PATH"].strip().rstrip("/")
never_touch_set = {p.lower() for p in re.split(r"[\s,]+", os.environ["OC_NEVER_TOUCH"].strip()) if p}

def norm(p):
    return p.rstrip("/") if isinstance(p, str) else ""

def read_rc(path):
    try:
        return int(open(path).read().strip())
    except Exception:
        return 1

def load_list(hdir, stem, key):
    rc = read_rc(os.path.join(hdir, f"{stem}.rc"))
    if rc != 0:
        return None, f"{stem}-failed(rc={rc})", False
    try:
        with open(os.path.join(hdir, f"{stem}.json")) as fh:
            d = json.load(fh)
    except Exception:
        return None, f"{stem}-invalid-json", False
    if not isinstance(d, dict) or d.get("ok") is not True:
        return None, f"{stem}-not-ok", False
    res = d.get("result")
    if not isinstance(res, dict) or not isinstance(res.get(key), list):
        return None, f"{stem}-bad-shape", False
    rows = res[key]
    trunc = res.get("truncated") is True
    tc = res.get("totalCount")
    if isinstance(tc, (int, float)) and not isinstance(tc, bool) and tc > len(rows):
        trunc = True
    return rows, None, trunc

def repo_names_from_obj(r):
    out = set()
    for k in ("displayName", "name"):
        v = r.get(k)
        if isinstance(v, str) and v:
            out.add(v.lower())
    rp = norm(r.get("path") or "")
    if rp:
        b = os.path.basename(rp)
        if b:
            out.add(b.lower())
    gri = r.get("gitRemoteIdentity") or {}
    if isinstance(gri, dict):
        ck = gri.get("canonicalKey") or ""
        if isinstance(ck, str) and ck:
            parts = [x for x in ck.split("/") if x]
            if parts:
                out.add(parts[-1].lower())
            if len(parts) >= 2:
                out.add("/".join(parts[-2:]).lower())
        ru = gri.get("remoteUrl") or ""
        if isinstance(ru, str) and ru:
            ru_clean = ru.rstrip("/")
            if ru_clean.endswith(".git"):
                ru_clean = ru_clean[:-4]
            last = ru_clean.rsplit("/", 1)[-1].rsplit(":", 1)[-1]
            if last:
                out.add(last.lower())
    return out

def is_live_pty(t):
    if t.get("exitCause") is not None:
        return False
    v = t.get("verdict")
    if v == "exited":
        return False
    if v == "live":
        return True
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
# Inventory across all hosts for parent-chain resolution and metadata lookups.
all_wt = {}       # (env, wid) -> dict
all_wt_by_id = {} # wid -> list of (env, dict)
all_wt_by_inst = {} # instanceId -> list of (env, dict)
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
    repos, rl_err, rl_trunc = load_list(hdir, "rl", "repos")
    if rl_err:
        unreach.append((env, rl_err))
    elif rl_trunc:
        unreach.append((env, "repo-list-truncated"))

    wts, wl_err, wl_trunc = load_list(hdir, "wl", "worktrees")
    if wl_err:
        unreach.append((env, wl_err))
        unreach_wl_hosts.add(env)
    elif wl_trunc:
        unreach.append((env, "worktree-list-truncated"))
        unreach_wl_hosts.add(env)

    terms, tl_err, tl_trunc = load_list(hdir, "tl", "terminals")
    if tl_err:
        unreach.append((env, tl_err))
    elif tl_trunc:
        unreach.append((env, "terminal-list-truncated"))

    repo_map = {}
    main_repo_paths = set()
    if repos:
        for r in repos:
            if not isinstance(r, dict):
                continue
            rid = r.get("id") or ""
            names = repo_names_from_obj(r)
            rpath = norm(r.get("path") or "")
            if rid:
                repo_map[rid] = {"names": names, "path": rpath}
            in_scope_r = bool(names & repos_set) if (names and repos_set) else bool(path_match_re and rpath and path_match_re.search(rpath))
            if in_scope_r and rpath:
                # Skip repo main path if its name or path segment is in never_touch.
                rtoks = set(names) | {s for s in rpath.lower().split("/") if s}
                if not (rtoks & never_touch_set):
                    main_repo_paths.add(rpath)

    host_data[env] = {"repo_map": repo_map, "main_repo_paths": main_repo_paths, "wts": wts or [], "terms": terms or []}

    for w in (wts or []):
        if not isinstance(w, dict) or w.get("isArchived") is True:
            continue
        wid = w.get("id") or w.get("worktreeId") or ""
        wpath = norm(w.get("path") or "")
        if not wid:
            continue
        wt_rnames = set()
        for k in ("repoName", "repo"):
            rv = w.get(k)
            if isinstance(rv, str) and rv:
                wt_rnames.add(rv.lower())
        rid = w.get("repoId") or ""
        if rid and rid in repo_map:
            wt_rnames |= repo_map[rid]["names"]
        if wt_rnames:
            in_scope = bool(wt_rnames & repos_set) if repos_set else bool(path_match_re and wpath and path_match_re.search(wpath))
        else:
            in_scope = bool(path_match_re and wpath and path_match_re.search(wpath))

        toks = set(wt_rnames)
        if wpath:
            toks.add(os.path.basename(wpath).lower())
            toks |= {s for s in wpath.lower().split("/") if s}
        dn = w.get("displayName")
        if isinstance(dn, str) and dn:
            toks.add(dn.lower())
        toks.add(wid.lower())
        nt = bool(toks & never_touch_set)

        rec = {
            "env": env,
            "wid": wid,
            "path": wpath,
            "displayName": dn if isinstance(dn, str) else "",
            "instanceId": w.get("instanceId") or "",
            "isMain": w.get("isMainWorktree") is True,
            "parentWorktreeId": w.get("parentWorktreeId") or "",
            "repoNames": sorted(wt_rnames),
            "inScope": in_scope,
            "neverTouch": nt,
        }
        all_wt[(env, wid)] = rec
        all_wt_by_id.setdefault(wid, []).append((env, rec))
        if rec["instanceId"]:
            all_wt_by_inst.setdefault(rec["instanceId"], []).append((env, rec))

# Resolve the ONE configured root on self_host.
root_key = None
if self_path:
    for (env, wid), rec in all_wt.items():
        if env == self_host and rec["path"] == self_path:
            root_key = (env, wid)
            break
elif self_name:
    matches = [
        (env, wid)
        for (env, wid), rec in all_wt.items()
        if env == self_host
        and rec["inScope"]
        and not rec["isMain"]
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
        wt_by_path_host = {rec["path"]: rec for (e, wid), rec in all_wt.items() if e == env and rec["path"]}

        for (e, wid), rec in all_wt.items():
            if e != env or not rec["inScope"] or rec["neverTouch"]:
                continue
            if rec["isMain"]:
                main_ids.add(wid)
                if rec["path"]:
                    main_paths.add(rec["path"])
            elif (env, wid) != root_key:
                base = os.path.basename(rec["path"]) if rec["path"] else wid
                rlabel = rec["repoNames"][0] if rec["repoNames"] else ""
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
                if matched_rec["inScope"] and matched_rec["isMain"]:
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
# under cm_timeout, then resolve parent chains to the configured root.
mkdir -p "$TMP/shows"
show_idx=0
printf '' > "$TMP/shows.tsv"

fetch_show() {
  local env="$1" wid="$2" hs=() rc=0 raw=""
  if awk -v e="$env" -v w="$wid" -F '\t' '$1 == e && $2 == w { found=1; exit } END { exit !found }' "$TMP/shows.tsv" 2>/dev/null; then
    return 0
  fi
  show_idx=$((show_idx + 1))
  local out="$TMP/shows/s$show_idx.json"
  if ! cm_cli_host_into hs "$env" 2>/dev/null; then
    printf '%s\t%s\t%d\t%s\n' "$env" "$wid" 2 "$out" >> "$TMP/shows.tsv"
    return 0
  fi
  raw="$(cm_timeout "$TIMEOUT_S" "$CLI" worktree show ${hs[@]+"${hs[@]}"} --worktree "id:$wid" --json </dev/null 2>/dev/null)" || rc=$?
  printf '%s' "$raw" | jsan > "$out"
  printf '%s\t%s\t%d\t%s\n' "$env" "$wid" "$rc" "$out" >> "$TMP/shows.tsv"
}

while IFS=$'\t' read -r tag env wid; do
  [ "$tag" = "SHOW" ] || continue
  fetch_show "$env" "$wid"
done < "$TMP/phase2.out"

# Iteratively resolve cross-store ancestors that lack parentWorktreeId in `worktree list`
# without querying unrelated worktrees outside the candidate chains.
hop_pass=0
while [ "$hop_pass" -lt 16 ]; do
  hop_pass=$((hop_pass + 1))
  need="$(python3 - "$TMP/state.json" "$TMP/shows.tsv" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
rk = tuple(st["root_key"]) if st["root_key"] else None
all_wt = {(r["env"], r["wid"]): r for r in st["all_wt"].values()}
by_wid = {}
by_inst = {}
for k, r in all_wt.items():
    by_wid.setdefault(r["wid"], []).append(k)
    if r.get("instanceId"):
        by_inst.setdefault(r["instanceId"], []).append(k)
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
for k, w in list(shows.items()):
    if not w:
        continue
    cur_env, _ = k
    p_local = w.get("parentWorktreeId") or ""
    if p_local:
        nxt = (cur_env, p_local)
        if nxt != rk and nxt in all_wt and nxt not in shows and not all_wt[nxt].get("parentWorktreeId"):
            missing.add(nxt)
    else:
        pc = (w.get("crossStoreLineage") or {}).get("parent")
        if isinstance(pc, dict):
            pkey = pc.get("workspaceKey") or ""
            p_wid = pkey[len("worktree:"):] if pkey.startswith("worktree:") else pkey
            p_inst = pc.get("instanceId") or ""
            cands = list(by_wid.get(p_wid, [])) or list(by_inst.get(p_inst, []))
            for nxt in cands:
                if nxt != rk and nxt not in shows and not all_wt[nxt].get("parentWorktreeId"):
                    missing.add(nxt)
for e, wid in sorted(missing):
    print(f"{e}\t{wid}")
PY
)"
  [ -n "$need" ] || break
  while IFS=$'\t' read -r env wid; do
    [ -n "$env" ] && [ -n "$wid" ] || continue
    fetch_show "$env" "$wid"
  done <<< "$need"
done

python3 - "$TMP/state.json" "$TMP/shows.tsv" <<'PY'
import json, sys

st = json.load(open(sys.argv[1]))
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
by_wid = {}
by_inst = {}
for _, rec in st["all_wt"].items():
    k = (rec["env"], rec["wid"])
    all_wt[k] = rec
    by_wid.setdefault(rec["wid"], []).append(k)
    if rec.get("instanceId"):
        by_inst.setdefault(rec["instanceId"], []).append(k)

root_key = tuple(st["root_key"]) if st["root_key"] else None
checked_hosts = set(st["checked_hosts"])
unreach_wl_hosts = set(st["unreach_wl_hosts"])
self_host = st["self_host"]

unreach_lines = list(st["unreach"])
found_lines = []

def resolve_cross(cur_env, p_cross):
    pkey = p_cross.get("workspaceKey") or ""
    p_wid = pkey[len("worktree:"):] if pkey.startswith("worktree:") else pkey
    p_inst = p_cross.get("instanceId") or ""
    p_env_hint = p_cross.get("environment") or p_cross.get("environmentName") or ""

    cands = []
    if p_wid and p_wid in by_wid:
        cands.extend(by_wid[p_wid])
    if not cands and p_inst and p_inst in by_inst:
        cands.extend(by_inst[p_inst])
    if p_env_hint:
        exact = [k for k in cands if k[0] == p_env_hint]
        if exact:
            return exact[0], None
        if p_env_hint in unreach_wl_hosts or p_env_hint not in checked_hosts:
            return None, (p_env_hint, "parent-unverified")
        return None, None
    if cands:
        other = [k for k in cands if k[0] != cur_env]
        return (other[0] if other else cands[0]), None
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
        if isinstance(p_cross, dict) and (p_cross.get("workspaceKey") or p_cross.get("instanceId")):
            return "CROSS", p_cross
        return "NONE", None
    rec = all_wt.get((cur_env, cur_wid))
    if rec and rec.get("parentWorktreeId"):
        return "LOCAL", rec["parentWorktreeId"]
    return "NONE", None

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
            nxt, unreach_info = resolve_cross(cur[0], val)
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
