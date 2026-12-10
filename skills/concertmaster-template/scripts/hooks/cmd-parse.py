#!/usr/bin/env python3
"""cmd-parse.py: read one shell command on stdin and print ONE JSON object saying whether it is READABLE and what it is.

Used by the go-line and ready-gate hooks, so both read a command the same way. It never runs anything. The one rule: a command is
readable only when it is ONE simple command whose first word is exactly `gh` (or the path of cm-post.sh), with no environment prefix,
no wrapper, no comment character, no glob character (* ? [ ~) in an unquoted word, no operator, pipe, redirection, substitution or
here-document, and every flag in a form this reader knows (`--flag value`, `--flag=value`, attached short flags such as -fbody=x).
Anything else is `readable: false`, and a hook that finds a guarded command unreadable denies it.

Output keys:
  readable  true only for a command that meets all of the above
  why       when not readable, the first reason (for the message)
  prog      gh, cm-post or other
  kind      ready (gh pr ready), comment (gh issue|pr comment), api-comment (gh api .../comments), graphql, cm-post-comment,
            cm-post-ready, or none
  undo      the LAST --undo / --undo=<bool> given (true or false)
  host      the host of -R/--repo or a URL ("" when none given); a repository on another host is another repository
  owner, repo  the repository, from -R/--repo, a URL or an API path ("" when none)
  number    the target number as an integer string without leading zeros ("" when unknown); `unknown` is true when the target is a
            variable, a substitution, a branch name or missing
  body      {kind: inline|file|stdin|var|editor|none, text}: inline only when the text is a plain literal (no $ ` \\ and, unquoted, no glob)
  posts     for gh api: true when the call writes
  query     for gh api graphql: inline | file | stdin | none
"""
import json, re, sys

cmd = sys.stdin.read()
out = {"readable": False, "why": "", "prog": "other", "kind": "none", "undo": False, "host": "", "owner": "", "repo": "",
       "number": "", "unknown": False, "body": {"kind": "none", "text": ""}, "posts": False, "query": "none"}

def done(why=""):
    if why and not out["why"]:
        out["why"] = why
    print(json.dumps(out)); sys.exit(0)

def unquoted_has(tok, chars):
    """True when tok holds one of chars outside single and double quotes."""
    q = ""
    for c in tok:
        if q:
            if c == q: q = ""
        elif c in "'\"": q = c
        elif c in chars: return True
    return False

def tokenize(text):
    """Split like a shell for READING only. Quotes are kept inside the word, also when they start mid-word (query="a b"); an operator
    character outside quotes is a token of its own; a backslash outside quotes stays in the word. Raises ValueError for an open quote."""
    toks = []; cur = ""; q = ""; i = 0
    while i < len(text):
        c = text[i]
        if q:
            cur += c
            if c == q: q = ""
            elif q == '"' and c == "\\" and i + 1 < len(text): cur += text[i + 1]; i += 1
        elif c in "'\"": q = c; cur += c
        elif c == "\\" and i + 1 < len(text): cur += c + text[i + 1]; i += 1
        elif c.isspace():
            if cur: toks.append(cur); cur = ""
        elif c in ";&|<>()":
            if cur: toks.append(cur); cur = ""
            toks.append(c)
        else: cur += c
        i += 1
    if q: raise ValueError("open quote")
    if cur: toks.append(cur)
    return toks

try:
    toks = tokenize(cmd)
except ValueError:
    done("an unterminated quote")
if not toks: done("empty")
if any(re.fullmatch(r"[;&|<>()]", t) for t in toks) or unquoted_has(cmd.strip(), "\n"):
    done("an operator, pipe, redirection, here-document or more than one command")
def quote_shape_ok(tok):
    """A quote may open at the start of a word or right after an = (key="value", --flag="value") and must close at the END of the
    word. A quote that opens or closes anywhere else makes the shell's word differ from the text, so it is not guessed at."""
    q = ""; start = -1
    for i, c in enumerate(tok):
        if q:
            if c == "\\" and q == '"': continue
            if c == q:
                if i != len(tok) - 1: return False
                q = ""
        elif c in "'\"":
            if i != 0 and tok[i - 1] != "=": return False
            q = c
    return not q
if not all(quote_shape_ok(t) for t in toks):
    done("a quote that opens or closes in the middle of a word (the shell's word could differ from the text; quote the whole word)")
if any(t.startswith("#") for t in toks):
    done("a comment character")
if any(unquoted_has(t, "*?[~") for t in toks):
    done("a glob character in an unquoted word")
if re.search(r"`|\$\(", cmd):
    pass  # a substitution inside a word makes that value unreadable (below); it does not make the command unreadable by itself

def unquote(t):
    """(text, literal) for one word: single quotes are literal, double quotes are literal when they hold no $ ` \\ or quote, an
    unquoted word is literal when it holds only plain characters."""
    if len(t) >= 2 and t[0] == "'" and t[-1] == "'" and "'" not in t[1:-1]:
        return t[1:-1], True
    if len(t) >= 2 and t[0] == '"' and t[-1] == '"':
        inner = t[1:-1]
        return inner, not re.search(r'["$`\\]', inner)
    return t, bool(re.fullmatch(r"[A-Za-z0-9._,:/@%+=#!^-]+", t))

first = toks[0]
NOTGH = "the first word is not exactly gh or the path of cm-post.sh (an environment prefix, a wrapper, another program or a quoted command word); a commit message that names the command goes in a file: git commit -F <file>"
if first == "gh":
    out["prog"] = "gh"
elif re.fullmatch(r"(\./|/)?([A-Za-z0-9._/-]*/)?cm-post\.sh", first):
    out["prog"] = "cm-post"
else:
    done(NOTGH)

if out["prog"] == "cm-post":
    args = toks[1:]
    if args and args[0] in ("comment", "ready"):
        out["kind"] = "cm-post-" + args[0]
    out["readable"] = True
    done()

# ---- gh ----
def parse_flags(args, spec):
    """spec = {long: {name: bool|val}, short: {char: bool|val}}. Returns (flags [(name, value)], positionals, bad_reason)."""
    flags = []; pos = []; bad = ""
    i = 0
    while i < len(args):
        t = args[i]
        if t.startswith("--"):
            name, eq, val = t[2:].partition("=")
            kind = spec["long"].get(name)
            if kind is None:
                bad = bad or "a flag this reader does not know: " + t; i += 1; continue
            if kind == "bool":
                flags.append((name, val if eq else "true")); i += 1
            elif eq:
                flags.append((name, val)); i += 1
            elif i + 1 < len(args):
                flags.append((name, args[i + 1])); i += 2
            else:
                bad = bad or "a flag with no value: " + t; i += 1
        elif t.startswith("-") and len(t) > 1:
            c = t[1]; kind = spec["short"].get(c)
            if kind is None:
                bad = bad or "a flag this reader does not know: " + t; i += 1; continue
            if kind == "bool":
                if len(t) > 2: bad = bad or "combined short flags: " + t
                flags.append((c, "true")); i += 1
            elif len(t) > 2:
                v = t[2:]
                flags.append((c, v[1:] if v.startswith("=") else v)); i += 1   # -b=go and -bgo both mean go
            elif i + 1 < len(args):
                flags.append((c, args[i + 1])); i += 2
            else:
                bad = bad or "a flag with no value: " + t; i += 1
        else:
            pos.append(t); i += 1
    return flags, pos, bad

REPO_SPEC = {"long": {"repo": "val"}, "short": {"R": "val"}}
READY_SPEC = {"long": {"repo": "val", "undo": "bool"}, "short": {"R": "val"}}
COMMENT_SPEC = {"long": {"repo": "val", "body": "val", "body-file": "val", "editor": "bool", "web": "bool", "edit-last": "bool",
                         "create-if-none": "bool"}, "short": {"R": "val", "b": "val", "F": "val", "e": "bool", "w": "bool"}}
API_SPEC = {"long": {"method": "val", "field": "val", "raw-field": "val", "input": "val", "jq": "val", "header": "val", "paginate": "bool",
                     "silent": "bool", "include": "bool", "hostname": "val", "cache": "val", "slurp": "bool", "template": "val",
                     "verbose": "bool"}, "short": {"X": "val", "f": "val", "F": "val", "q": "val", "H": "val", "i": "bool", "t": "val"}}

def norm_host(h):
    """github.com and every *.github.com host (www.github.com, api.github.com) are the default host; any other host is another one."""
    h = h.lower()
    return "" if (h == "github.com" or h.endswith(".github.com")) else h

def parse_repo(v):
    """(host, owner, repo) from [HOST/]OWNER/REPO or a URL; None when it is not readable."""
    lit, ok = unquote(v)
    if not ok: return None
    lit = re.sub(r"^https://", "", lit).rstrip("/")
    lit = re.sub(r"\.git$", "", lit)
    parts = lit.split("/")
    if len(parts) == 2 and all(re.fullmatch(r"[A-Za-z0-9._-]+", p) for p in parts): return "", parts[0], parts[1]
    if len(parts) == 3 and re.fullmatch(r"[A-Za-z0-9.-]+", parts[0]) and all(re.fullmatch(r"[A-Za-z0-9._-]+", p) for p in parts[1:]):
        return norm_host(parts[0]), parts[1], parts[2]
    return None

def set_repo(v):
    r = parse_repo(v)
    if r is None:
        out["unknown"] = True; return False
    out["host"], out["owner"], out["repo"] = r
    return True

def int_str(d): return str(int(d))

def target(word):
    """Set number (and repo, from a URL) from a target word: a number or an issue / pull request URL; else unknown."""
    lit, ok = unquote(word)
    if ok and re.fullmatch(r"[0-9]+", lit):
        out["number"] = int_str(lit); return
    m = re.fullmatch(r"https://([A-Za-z0-9.-]+)/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)/(?:issues|pull)/([0-9]+)(?:#.*)?", lit) if ok else None
    if m:
        out["host"] = norm_host(m.group(1))
        out["owner"], out["repo"], out["number"] = m.group(2), m.group(3), int_str(m.group(4)); return
    out["unknown"] = True

args = toks[1:]
# the subcommand words, with -R allowed in between (gh -R o/r pr ready 5, gh pr -R o/r ready 5)
words = []; i = 0; pre_repo = None
while i < len(args) and len(words) < 2:
    t = args[i]
    if t in ("-R", "--repo") and i + 1 < len(args):
        pre_repo = args[i + 1]; i += 2; continue
    if t.startswith("--repo="):
        pre_repo = t.split("=", 1)[1]; i += 1; continue
    if t.startswith("-"):
        done("a flag before the subcommand that this reader does not know: " + t)
    if not re.fullmatch(r"[a-z]+", t):
        done("a subcommand word that is quoted or not a plain word: " + t)
    words.append(t); i += 1
    if words[0] == "api": break
rest = args[i:]
sub = " ".join(words)
if pre_repo is not None and not set_repo(pre_repo):
    done("the -R value is not [HOST/]OWNER/REPO")

if sub == "pr ready":
    out["kind"] = "ready"
    flags, pos, bad = parse_flags(rest, READY_SPEC)
    if bad: done(bad)
    undo = False
    for n, v in flags:
        if n in ("R", "repo"):
            if not set_repo(v): done("the -R value is not [HOST/]OWNER/REPO")
        elif n == "undo":
            if v not in ("true", "false"): done("--undo takes true or false")
            undo = (v == "true")
    out["undo"] = undo
    if len(pos) > 1: done("more than one target")
    if pos: target(pos[0])
    else: out["unknown"] = True
    out["readable"] = True; done()
elif sub in ("issue comment", "pr comment"):
    out["kind"] = "comment"
    flags, pos, bad = parse_flags(rest, COMMENT_SPEC)
    if bad: done(bad)
    body = {"kind": "none", "text": ""}; sources = 0
    for n, v in flags:
        if n in ("R", "repo"):
            if not set_repo(v): done("the -R value is not [HOST/]OWNER/REPO")
        elif n in ("b", "body"):
            lit, ok = unquote(v); sources += 1
            body = {"kind": "inline", "text": lit} if ok else {"kind": "var", "text": ""}
        elif n in ("F", "body-file"):
            sources += 1; lit, ok = unquote(v)
            body = {"kind": "stdin" if (ok and lit == "-") else "file", "text": ""}
        elif n in ("e", "editor", "w", "web", "edit-last", "create-if-none") and v == "true":
            sources += 1; body = {"kind": "editor", "text": ""}
    if sources > 1: done("more than one body source")
    out["body"] = body
    if len(pos) > 1: done("more than one target")
    if pos: target(pos[0])
    else: out["unknown"] = True
    out["readable"] = True; done()
elif words and words[0] == "api":
    flags, pos, bad = parse_flags(rest, API_SPEC)
    if bad: done(bad)
    path_tok = words[1] if len(words) > 1 else (pos.pop(0) if pos else "")
    if pos: done("more than one path")
    path = unquote(path_tok)[0] if path_tok else ""
    posts = False; body = {"kind": "none", "text": ""}; query = "none"; has_input = False; input_val = ""
    for n, v in flags:
        if n in ("X", "method"):
            if unquote(v)[0].upper() in ("POST", "PUT", "PATCH", "DELETE"): posts = True
        elif n == "input":
            has_input = True; input_val = unquote(v)[0]
            posts = True; body = {"kind": "stdin" if unquote(v)[0] == "-" else "file", "text": ""}
            query = "stdin" if unquote(v)[0] == "-" else "file"
        elif n in ("f", "raw-field", "F", "field"):
            posts = True
            m = re.match(r"^(['\"]?)([A-Za-z_][A-Za-z0-9_]*)=(.*)$", v, re.S)
            if not m:
                body = {"kind": "var", "text": ""} if "$" in v else body
                continue
            key = m.group(2); raw = m.group(3)
            if m.group(1):
                raw = raw[:-1] if raw.endswith(m.group(1)) else raw
                lit, ok = raw, not re.search(r'[$`\\]', raw) if m.group(1) == '"' else True
            else:
                lit, ok = unquote(raw) if raw[:1] in "'\"" else (raw, bool(re.fullmatch(r"[A-Za-z0-9._,:/@%+=#!^-]*", raw)))
                if raw[:1] in "'\"" and not ok: pass
            special = n in ("F", "field") and lit.startswith("@")
            kind_here = ("stdin" if lit == "@-" else "file") if special else ("inline" if ok else "var")
            if key == "body": body = {"kind": kind_here, "text": lit if kind_here == "inline" else ""}
            if key == "query":
                # a query that starts with @ is read from a file (@-: stdin) whichever flag carried it: refuse to guess
                query = ("stdin" if lit == "@-" else "file") if lit.startswith("@") else kind_here
    if has_input:
        # --input carries the real body: fields beside it only become query parameters, so they must not decide what the body is
        body = {"kind": "stdin" if input_val == "-" else "file", "text": ""}
        if path == "graphql": query = body["kind"]
    out["posts"] = posts; out["body"] = body
    if path == "graphql":
        out["kind"] = "graphql"; out["query"] = query
        out["posts"] = query != "inline" or bool(re.search(r"addComment|mutation", cmd))   # a GraphQL read is a POST too: only the query decides
    else:
        m = re.fullmatch(r"/?repos/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)/(?:issues|pulls)/([0-9]+)/comments", path)
        if m:
            out["kind"] = "api-comment"; out["owner"], out["repo"], out["number"] = m.group(1), m.group(2), int_str(m.group(3))
        elif re.search(r"(^|/)comments?(/|$|\?)", path) or re.search(r"[$`]", path):
            out["kind"] = "api-comment"; out["unknown"] = True
    out["readable"] = True; done()
else:
    out["readable"] = True; done()
