#!/usr/bin/env python3
"""plugly-models: list every Claude session across Plugly hosts with its current model. Read-only.

`plugly terminal list` carries only the model a session was launched with (`agentModel`). The current
/model shows in Claude Code's footer ("opus-5.5 · eff high"), so this reads each Claude terminal's
screen (`plugly terminal read --screen`) and parses the last footer, in parallel, on this machine and
on every saved environment (`plugly host list`).

  plugly-models.py                      table, opus first, with counts
  plugly-models.py --model opus         only one family: opus | sonnet | haiku | fable
  plugly-models.py --host claude-gcp    only these hosts (repeatable; "local" or "this machine" = this machine)
  plugly-models.py --worktree 'sport*'  glob on the worktree name
  plugly-models.py --state idle         idle | busy | dialog
  plugly-models.py --counts             only the per-model counts
  plugly-models.py --json               machine-readable
  plugly-models.py --all                also list panes with no model line (shells, menus)
  plugly-models.py --self-test          run the built-in checks

Exit code: 0, or 2 when plugly is missing or --host names an unknown host. A host or screen that cannot be read
is listed (unreachable / unread), never skipped silently.
"""
import argparse, concurrent.futures as cf, fnmatch, json, os, re, shutil, subprocess, sys

os.environ["PATH"] = os.environ.get("PATH", "") + ":/opt/homebrew/bin:/usr/local/bin:/Applications/Plugly.app/Contents/Resources/bin"
# footer line only: starts the line, effort optional, so a subagent row ("  ⎿ opus-5.5 ...") cannot match
MODEL_RE = re.compile(r"^[ \t]*((?:opus|sonnet|haiku|fable)-[0-9][0-9.]*(?:\[[0-9a-z]+\])?)(?: · (?:eff ([a-z]+))?|[ \t]*$)", re.M)
LOCAL_NAMES = {"local", "this machine"}
OTHER_AGENTS = {"codex", "copilot", "antigravity", "gemini", "opencode", "devin", "cursor"}
ORDER = {"opus": 0, "fable": 1, "sonnet": 2, "haiku": 3, "none": 9, "unread": 8}


def repair(s):
    """a title cut mid-emoji holds a lone surrogate that print() cannot encode"""
    return s.encode("utf-16", "surrogatepass").decode("utf-16", "replace")


def plugly_parse(text):
    d = json.loads(text)
    return d if isinstance(d, dict) else None


def plugly(args, timeout):
    try:
        r = subprocess.run([shutil.which("plugly") or "plugly", *args, "--json"], capture_output=True, timeout=timeout)
        # json.loads accepts a lone surrogate escape (a title cut mid-emoji) that strict parsers reject
        return plugly_parse(r.stdout.decode("utf-8", "replace"))
    except Exception:
        return None


def env_args(env):
    return ["--environment", env]   # "local" pins the read to this machine's own Plugly runtime


def probe(env, t):
    """-> dict for one terminal; model 'none' when no footer is visible, 'unread' when the screen read failed"""
    d = plugly(["terminal", "read", *env_args(env), "--terminal", t.get("handle", ""), "--screen"], 30)
    wt = repair((t.get("worktreePath") or t.get("worktreeId") or "").rstrip("/").split("/")[-1])
    row = dict(host=env, worktree=wt, title=repair(t.get("title") or "")[:60], handle=t.get("handle", ""))
    term = ((d or {}).get("result") or {}).get("terminal") or {}
    tail = term.get("tail")
    if not d or not d.get("ok") or tail is None:
        return dict(row, model="unread", family="unread", effort="", state="unknown")
    lines = tail if isinstance(tail, list) else str(tail).split("\n")
    m = MODEL_RE.findall("\n".join(lines))
    model, eff = m[-1] if m else ("none", "")
    recent = "\n".join(lines[-14:])
    state = "idle"
    if "esc to interrupt" in recent:
        state = "busy"
    if re.search(r"weekly limit|What do you want to do|Enter to confirm|Switch model\?|Enter to select", recent):
        state = "dialog"
    return dict(row, model=model, family=model.split("-")[0] if model != "none" else "none", effort=eff, state=state)


def main():
    ap = argparse.ArgumentParser(description="List Claude sessions and their current model across Plugly hosts (read-only).")
    ap.add_argument("--model", choices=["opus", "sonnet", "haiku", "fable"])
    ap.add_argument("--host", action="append", help="host name (repeatable); local = this machine")
    ap.add_argument("--worktree", help="glob on the worktree name, e.g. 'sporthead-*'")
    ap.add_argument("--state", choices=["idle", "busy", "dialog"])
    ap.add_argument("--counts", action="store_true", help="only the per-model counts")
    ap.add_argument("--all", action="store_true", help="also list panes with no model line")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--jobs", type=int, default=10, help="parallel screen reads (default 10)")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    if not shutil.which("plugly"):
        print("plugly CLI not found", file=sys.stderr); sys.exit(2)

    hosts_json = plugly(["host", "list"], 60)
    hostfail = not hosts_json or not hosts_json.get("ok")
    hosts_json = hosts_json or {}
    envs = ["local"] + [h["name"] for h in (hosts_json.get("result") or {}).get("hosts", []) if h.get("kind") == "environment" and h.get("name")]
    if a.host and hostfail:
        print(f"host list failed, cannot resolve: {', '.join(h for h in a.host if h not in LOCAL_NAMES) or ', '.join(a.host)}", file=sys.stderr)
        sys.exit(2)
    if a.host:
        want = ["local" if h in LOCAL_NAMES else h for h in a.host]
        unknown = [h for h in a.host if h not in LOCAL_NAMES and h not in envs]
        if unknown:
            print(f"unknown host: {', '.join(unknown)}. known: this machine (local), {', '.join(e for e in envs if e != 'local')}", file=sys.stderr)
            sys.exit(2)
        envs = [e for e in envs if e in want]
    unreachable, work = (["saved environments (host list failed)"] if hostfail else []), []
    for e in envs:
        d = plugly(["terminal", "list", *env_args(e)], 120)
        res = (d or {}).get("result") or {}
        if not d or not d.get("ok") or not isinstance(res.get("terminals"), list):
            unreachable.append(e); continue
        if res.get("truncated") or (res.get("hostScope") or {}).get("omittedHostIds"):
            unreachable.append(f"{e} (partial)")
        for t in res["terminals"]:
            if (t.get("agentIdentity") or "claude") in OTHER_AGENTS:
                continue   # a Codex, Copilot or other agent pane has no Claude status line
            work.append((e, t))
    with cf.ThreadPoolExecutor(max(1, a.jobs)) as ex:
        rows = list(ex.map(lambda x: probe(*x), work))

    if a.model:   # unread rows stay: they might be the model asked for
        rows = [r for r in rows if r["family"] in (a.model, "unread")]
    if a.worktree:
        rows = [r for r in rows if fnmatch.fnmatch(r["worktree"], a.worktree)]
    if a.state:
        rows = [r for r in rows if r["state"] == a.state or r["family"] == "unread"]
    counts = {}
    for r in rows:
        counts[r["family"]] = counts.get(r["family"], 0) + 1
    shown = [r for r in rows if a.all or r["family"] != "none"]
    unread = counts.get("unread", 0)
    shown.sort(key=lambda r: (ORDER.get(r["family"], 5), r["host"], r["worktree"]))

    if a.json:
        print(json.dumps({"unreachable": unreachable, "counts": counts, "sessions": shown}, indent=1)); return
    print("sessions by model: " + (", ".join(f"{k} {v}" for k, v in sorted(counts.items(), key=lambda kv: ORDER.get(kv[0], 5))) or "none")
          + (f" | not read: {', '.join(unreachable)}" if unreachable else "")
          + (f" | unread screens: {unread}" if unread else ""))
    if a.counts:
        return
    print("(unread = screen read failed; none = a shell, another agent or a pane showing a menu in place of the status line; add --all to list them)")
    for r in shown:
        print(f'{r["family"]:7s} {r["host"]:15s} {r["worktree"][:34]:34s} {r["model"][:22]:22s} {r["effort"]:6s} {r["state"]:7s} {r["title"][:40]}')


def self_test():
    import tempfile
    found = lambda text: [m for m in MODEL_RE.findall(text)]
    assert found("  opus-5.5[1m] · eff high · ctx 3%") == [("opus-5.5[1m]", "high")]
    assert found("sonnet-5.5 · eff med") == [("sonnet-5.5", "med")]
    assert found("  sonnet-5.5 · 🟢 0/50 · ctx 31%") == [("sonnet-5.5", "")]
    assert found("a\n  haiku-4.5 · eff low\n  fable-1 · eff high\n") == [("haiku-4.5", "low"), ("fable-1", "high")]
    assert not any(found(x) for x in ("sonnet", "haikus", "opus-", "fable-the-story"))
    assert plugly_parse("[]") is None and plugly_parse('{"ok":true}') == {"ok": True}
    assert not found("  ⎿ opus-5.5 · eff high  (subagent)") and not found("use opus-5.5 · eff high here")
    assert repair("lead \ud83d") == "lead \ufffd"
    repair("lead \ud83d").encode("utf-8")
    with tempfile.TemporaryDirectory() as d:
        fake = os.path.join(d, "plugly")
        with open(fake, "w") as f:
            f.write('#!/bin/sh\n[ -n "$FAKE_HOSTFAIL" ] && { echo "$FAKE_HOSTFAIL"; exit 0; }\necho \'{"ok":true,"result":{"hosts":[{"kind":"local","name":"this machine"},{"kind":"environment","name":"box1"}]}}\'\n')
        os.chmod(fake, 0o755)
        env = dict(os.environ, PATH=d + ":" + os.environ.get("PATH", ""))
        r = subprocess.run([sys.executable, "-I", __file__, "--host", "nope"], capture_output=True, text=True, env=env)
        assert r.returncode == 2 and "nope" in r.stderr and "box1" in r.stderr, (r.returncode, r.stderr)
        r = subprocess.run([sys.executable, "-I", __file__, "--counts"], capture_output=True, text=True, env=dict(env, FAKE_HOSTFAIL='{"ok":false}'))
        assert "not read:" in r.stdout and "saved environments (host list failed)" in r.stdout, r.stdout
        for bad in ('{"ok":false}', "[]"):
            r = subprocess.run([sys.executable, "-I", __file__, "--host", "box1"], capture_output=True, text=True, env=dict(env, FAKE_HOSTFAIL=bad))
            assert r.returncode == 2 and "host list failed, cannot resolve: box1" in r.stderr, (bad, r.returncode, r.stderr)
    print("self-test ok")


if __name__ == "__main__":
    main()
