#!/usr/bin/env python3
"""cmd-parse.py: read one shell command on stdin and print ONE JSON object saying what kind of guarded command it is.

Used by the go-line and ready-gate hooks, so both read a command the same way. It never runs anything. The command is split the way
a shell splits words (quotes kept, so a double quoted `$x` is told from a single quoted one); an operator, a pipe, a redirection or
a here-document anywhere outside quotes makes the command not simple, and a hook denies a guarded command it cannot read.

Output keys:
  simple   true when the command is one plain command (no ; && || | < > ( ) and no unterminated quote)
  prog     the program: gh, cm-post, or other
  kind     ready (gh pr ready), comment (gh issue|pr comment), api-comment (gh api ... comments), graphql (gh api graphql),
           cm-post-comment, cm-post-ready, or none
  undo     true when --undo is one of the command's own arguments
  repo     the repository named by -R/--repo, a URL or an API path, as given ("" when none)
  number   the target number when it is a plain number or part of a URL or API path ("" when unknown)
  unknown  true when the target is a variable, a substitution, a branch name or missing
  body     {kind: inline|file|stdin|var|none, text: <the literal text, only when inline>}
  posts    for gh api: true when the call writes (-X POST/PUT/PATCH, --method, -f/-F/--field/--raw-field, --input)
"""
import json, re, shlex, sys

cmd = sys.stdin.read()
out = {"simple": False, "prog": "other", "kind": "none", "undo": False, "repo": "", "number": "", "unknown": False,
       "body": {"kind": "none", "text": ""}, "posts": False}
try:
    lex = shlex.shlex(cmd, posix=False, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    toks = list(lex)
except ValueError:
    print(json.dumps(out)); sys.exit(0)
punct = re.compile(r"^[;&|<>()]+$")
out["simple"] = bool(toks) and not any(punct.match(t) for t in toks) and "\n" not in cmd.strip()

def unquote(t):
    """(literal text, readable) for one word: single quotes are literal, double quotes are literal when they hold no $ ` or backslash,
    an unquoted word is literal when it holds only plain characters."""
    if len(t) >= 2 and t[0] == "'" and t[-1] == "'" and "'" not in t[1:-1]:
        return t[1:-1], True
    if len(t) >= 2 and t[0] == '"' and t[-1] == '"':
        inner = t[1:-1]
        return inner, not re.search(r'["$`\\]', inner)
    return t, bool(re.fullmatch(r"[A-Za-z0-9._,:/@%+=#!?~^*-]+", t))

if not toks:
    print(json.dumps(out)); sys.exit(0)
prog = toks[0].rsplit("/", 1)[-1]
if prog == "gh":
    out["prog"] = "gh"
elif prog == "cm-post.sh":
    out["prog"] = "cm-post"
else:
    # `cd x && gh ...` and the like are not simple: they were flagged above. A first word that is another program is not guarded.
    print(json.dumps(out)); sys.exit(0)

def num_of(word):
    """(repo, number, unknown) for a target word: a number, an issue or pull request URL, or something else (unknown)."""
    lit, ok = unquote(word)
    if ok and re.fullmatch(r"[0-9]+", lit):
        return "", lit, False
    m = re.fullmatch(r"https://github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/(?:issues|pull)/([0-9]+)(?:#.*)?", lit) if ok else None
    if m:
        return m.group(1), m.group(2), False
    return "", "", True

def flag_value(args, i, names):
    """If args[i] is one of names (-R x, --repo x, --repo=x), return (value, consumed) else None."""
    t = args[i]
    for n in names:
        if t == n and i + 1 < len(args):
            return unquote(args[i + 1])[0], 2
        if t.startswith(n + "=") and n.startswith("--"):
            return unquote(t.split("=", 1)[1])[0], 1
    return None

args = toks[1:]
if out["prog"] == "cm-post":
    # scripts/cm-post.sh comment|ready ...: the helper reads, checks and refuses the body itself
    if args and args[0] in ("comment", "ready"):
        out["kind"] = "cm-post-" + args[0]
    print(json.dumps(out)); sys.exit(0)

# gh: global flags may come before the subcommand; find the subcommand words
i = 0; words = []; rest = []
repo = ""
while i < len(args):
    fv = flag_value(args, i, ["-R", "--repo"])
    if fv:
        repo = fv[0]; i += fv[1]; continue
    if args[i].startswith("-") and not words:
        i += 1; continue
    if len(words) < 2 and not args[i].startswith("-"):
        words.append(args[i]); i += 1
        if len(words) == 2: break
        continue
    break
rest = args[i:]
# the remaining arguments may still hold flags before the subcommand's second word (gh pr -R o/r ready 5)
if len(words) == 1 and words[0] == "pr":
    j = 0
    while j < len(rest):
        fv = flag_value(rest, j, ["-R", "--repo"])
        if fv:
            repo = fv[0]; j += fv[1]; continue
        if not rest[j].startswith("-"):
            words.append(rest[j]); rest = rest[:j] + rest[j + 1:]; break
        j += 1
sub = " ".join(words)
out["repo"] = repo

def scan_flags(rest):
    """Collect the repo flag, the undo flag, positional words and the body from the arguments after the subcommand."""
    pos = []; body = {"kind": "none", "text": ""}; undo = False; repo = ""; posts = False
    k = 0
    while k < len(rest):
        t = rest[k]
        fv = flag_value(rest, k, ["-R", "--repo"])
        if fv:
            repo = fv[0]; k += fv[1]; continue
        if t == "--undo":
            undo = True; k += 1; continue
        fb = flag_value(rest, k, ["--body", "-b"])
        if fb:
            raw = rest[k + 1] if t in ("--body", "-b") else t.split("=", 1)[1]
            lit, ok = unquote(raw)
            body = {"kind": "inline", "text": lit} if ok else {"kind": "var", "text": ""}
            k += fb[1]; continue
        if t in ("--body-file", "-F") and k + 1 < len(rest) and t == "--body-file":
            body = {"kind": "stdin" if unquote(rest[k + 1])[0] == "-" else "file", "text": ""}; k += 2; continue
        if t.startswith("--body-file="):
            body = {"kind": "stdin" if t.split("=", 1)[1] == "-" else "file", "text": ""}; k += 1; continue
        if t in ("-f", "-F", "--field", "--raw-field"):
            posts = True
            if k + 1 < len(rest):
                raw = rest[k + 1]
                m = re.match(r"^body=(.*)$", raw, re.S)
                if m:
                    val = m.group(1)
                    if t in ("-F", "--field") and val.startswith("@"):
                        body = {"kind": "stdin" if val == "@-" else "file", "text": ""}
                    else:
                        lit, ok = unquote(val)
                        body = {"kind": "inline", "text": lit} if ok else {"kind": "var", "text": ""}
                elif raw[:1] in "'\"" and re.match(r"^['\"]body=", raw):
                    # -f 'body=go' : the key is inside the quotes
                    inner, ok = unquote(raw)
                    mm = re.match(r"^body=(.*)$", inner, re.S)
                    if mm:
                        v = mm.group(1)
                        if t in ("-F", "--field") and v.startswith("@"):
                            body = {"kind": "stdin" if v == "@-" else "file", "text": ""}
                        else:
                            body = {"kind": "inline", "text": v} if ok else {"kind": "var", "text": ""}
                k += 2; continue
        if t in ("-X", "--method") and k + 1 < len(rest):
            if unquote(rest[k + 1])[0].upper() in ("POST", "PUT", "PATCH"): posts = True
            k += 2; continue
        if t == "--input":
            posts = True; body = {"kind": "file", "text": ""}; k += 2; continue
        if t.startswith("-"):
            k += 1; continue
        pos.append(t); k += 1
    return pos, body, undo, repo, posts

if sub == "pr ready":
    out["kind"] = "ready"
    pos, body, undo, r, _ = scan_flags(rest)
    out["undo"] = undo; out["repo"] = r or repo
    if pos:
        rr, n, unk = num_of(pos[0]); out["number"] = n; out["unknown"] = unk
        if rr and not out["repo"]: out["repo"] = rr
    else:
        out["unknown"] = True
elif sub in ("issue comment", "pr comment"):
    out["kind"] = "comment"
    pos, body, undo, r, _ = scan_flags(rest)
    out["repo"] = r or repo; out["body"] = body
    if pos:
        rr, n, unk = num_of(pos[0]); out["number"] = n; out["unknown"] = unk
        if rr and not out["repo"]: out["repo"] = rr
    else:
        out["unknown"] = True
elif words and words[0] == "api":
    # gh api <path> ...
    path_tok = rest[0] if rest else (words[1] if len(words) > 1 else "")
    pos, body, undo, r, posts = scan_flags(rest if words[:1] == ["api"] and len(words) == 1 else rest)
    # words holds ["api", <first positional>] when the path came first
    path = unquote(words[1])[0] if len(words) > 1 else (unquote(pos[0])[0] if pos else "")
    out["posts"] = posts
    out["body"] = body
    if path == "graphql":
        out["kind"] = "graphql"
        out["posts"] = bool(re.search(r"addComment|mutation", cmd))
    else:
        m = re.fullmatch(r"repos/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/(?:issues|pulls)/([0-9]+)/comments", path)
        if m:
            out["kind"] = "api-comment"; out["repo"] = m.group(1); out["number"] = m.group(2)
        elif re.search(r"/comments\b", path) or "$" in path or "`" in path:
            out["kind"] = "api-comment"; out["unknown"] = True
print(json.dumps(out))
