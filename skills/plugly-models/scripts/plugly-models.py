#!/usr/bin/env python3
"""plugly-models: list every Claude session across Plugly hosts with its current model. Read-only.

Plugly does not report a session's model, but Claude Code prints it in the status line
("opus-5.5 · eff high"). This reads the last lines of each Claude terminal's screen
(`plugly terminal read --screen`) and parses that line, in parallel, on this machine and
on every saved environment (`plugly host list`).

  plugly-models.py                      table, opus first, with counts
  plugly-models.py --model opus         only one family: opus | sonnet | haiku | fable
  plugly-models.py --host claude-gcp    only these hosts (repeatable; "local" = this machine)
  plugly-models.py --worktree 'sport*'  glob on the worktree name
  plugly-models.py --state idle         idle | busy | dialog
  plugly-models.py --counts             only the per-model counts
  plugly-models.py --json               machine-readable
  plugly-models.py --all                also list panes with no model line (shells, menus)

Exit code: 0 always, unless plugly is missing (2). A host that cannot be read is listed, never skipped silently.
"""
import argparse, concurrent.futures as cf, fnmatch, json, os, re, shutil, subprocess, sys

os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/Applications/Plugly.app/Contents/Resources/bin:" + os.environ.get("PATH", "")
MODEL_RE = re.compile(r"((?:opus|sonnet|haiku|fable)[-0-9.a-z]*(?:\[[0-9a-z]+\])?) · eff ([a-z]+)")
OTHER_AGENTS = {"codex", "copilot", "antigravity", "gemini", "opencode", "devin", "cursor"}
ORDER = {"opus": 0, "fable": 1, "sonnet": 2, "haiku": 3, "none": 9}


def plugly(args, timeout):
    try:
        r = subprocess.run(["plugly", *args, "--json"], capture_output=True, timeout=timeout)
        # json.loads accepts a lone surrogate escape (a title cut mid-emoji) that strict parsers reject
        return json.loads(r.stdout.decode("utf-8", "replace"))
    except Exception:
        return None


def env_args(env):
    return [] if env == "local" else ["--environment", env]


def probe(env, t):
    """-> dict for one terminal; model 'none' when no status line is visible"""
    d = plugly(["terminal", "read", *env_args(env), "--terminal", t["handle"], "--screen"], 30) or {}
    tail = (d.get("result") or {}).get("terminal", {}).get("tail") or []
    screen = "\n".join(tail[-14:]) if isinstance(tail, list) else str(tail)
    m = MODEL_RE.findall(screen)
    model, eff = (m[-1] if m else ("none", ""))
    state = "idle"
    if "esc to interrupt" in screen:
        state = "busy"
    if re.search(r"weekly limit|What do you want to do|Enter to confirm|Switch model\?|Enter to select", screen):
        state = "dialog"
    wt = (t.get("worktreePath") or t.get("worktreeId") or "").rstrip("/").split("/")[-1]
    return dict(host=env, worktree=wt, title=(t.get("title") or "")[:60], model=model, family=model.split("-")[0] if model != "none" else "none",
                effort=eff, state=state, handle=t["handle"])


def main():
    ap = argparse.ArgumentParser(description="List Claude sessions and their current model across Plugly hosts (read-only).")
    ap.add_argument("--model", choices=["opus", "sonnet", "haiku", "fable"])
    ap.add_argument("--host", action="append", help="host name (repeatable); local = this machine")
    ap.add_argument("--worktree", help="glob on the worktree name, e.g. 'sporthead-*'")
    ap.add_argument("--state", choices=["idle", "busy", "dialog"])
    ap.add_argument("--counts", action="store_true", help="only the per-model counts")
    ap.add_argument("--all", action="store_true", help="also list panes with no model line")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--jobs", type=int, default=10, help="parallel screen reads (default 10)")
    a = ap.parse_args()
    if not shutil.which("plugly"):
        print("plugly CLI not found", file=sys.stderr); sys.exit(2)

    hosts_json = plugly(["host", "list"], 60) or {}
    envs = ["local"] + [h["name"] for h in (hosts_json.get("result") or {}).get("hosts", []) if h.get("kind") == "environment"]
    if a.host:
        envs = [e for e in envs if e in a.host]
    unreachable, work = [], []
    for e in envs:
        d = plugly(["terminal", "list", *env_args(e)], 120)
        if not d or not d.get("ok"):
            unreachable.append(e); continue
        for t in d["result"]["terminals"]:
            if (t.get("agentIdentity") or "claude") in OTHER_AGENTS:
                continue   # a Codex, Copilot or other agent pane has no Claude status line
            work.append((e, t))
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        rows = list(ex.map(lambda x: probe(*x), work))

    if a.model:
        rows = [r for r in rows if r["family"] == a.model]
    elif not a.all:
        pass
    if a.worktree:
        rows = [r for r in rows if fnmatch.fnmatch(r["worktree"], a.worktree)]
    if a.state:
        rows = [r for r in rows if r["state"] == a.state]
    counts = {}
    for r in rows:
        counts[r["family"]] = counts.get(r["family"], 0) + 1
    shown = [r for r in rows if a.all or r["family"] != "none"]
    shown.sort(key=lambda r: (ORDER.get(r["family"], 5), r["host"], r["worktree"]))

    if a.json:
        print(json.dumps({"unreachable": unreachable, "counts": counts, "sessions": shown}, indent=1)); return
    print("sessions by model: " + (", ".join(f"{k} {v}" for k, v in sorted(counts.items(), key=lambda kv: ORDER.get(kv[0], 5))) or "none")
          + (f" | not read: {', '.join(unreachable)}" if unreachable else ""))
    if a.counts:
        return
    print("(none = a shell, another agent or a pane showing a menu in place of the status line; add --all to list them)")
    for r in shown:
        print(f'{r["family"]:7s} {r["host"]:15s} {r["worktree"][:34]:34s} {r["model"][:22]:22s} {r["effort"]:6s} {r["state"]:7s} {r["title"][:40]}')


main()
