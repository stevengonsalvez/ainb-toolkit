#!/usr/bin/env bash
# cm-test: rm-cleanup (its EXIT trap rm -rf-s its own mktemp dir; CM_TEST_KEEP_TMP=1 keeps it)
# Guard: no non-test script under scripts/ may run `plugly` / `plugly-dev` / `plugly-ide` directly. Every CLI call
# goes through cm_cli (scripts/lib.sh). The scan reads code, not prose: comments, quoted text (an echo, printf, fail or die message), here-
# document bodies, case labels and the cm_cli definition in lib.sh are ignored. It flags a command word that is
# plugly (also behind env, timeout, cm_timeout, command, exec, sudo, nohup, a VAR=x prefix, `$(`, a backtick or a pipe),
# a plain `PLUGLY=plugly` assignment, and it as the payload of `sh -c '...'` / `bash -lc "..."`. Not seen:
# a call on another host through ssh (it runs there, with that host's PATH) and an indirect name such as
# `$(command -v plugly) ...`. Proof it bites: a temp copy of scripts/ gets seeded violations and each one must be found.
# Touches nothing outside a mktemp dir. No network.
#
#   scripts/test/no-bare-plugly.sh       # exit 0 when the tree is clean and the seeded copy is caught
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cm-no-bare-plugly.XXXXXX")" || { echo "cannot create a temp dir" >&2; exit 1; }
[ -n "$ROOT" ] && [ -d "$ROOT" ] || { echo "temp dir missing" >&2; exit 1; }
trap '[ "${CM_TEST_KEEP_TMP:-}" = 1 ] && echo "cm-test: CM_TEST_KEEP_TMP set, kept $ROOT" >&2 || rm -rf -- "${ROOT:?}"' EXIT

PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n%s\n' "$1" "${2:-}"; }

SCAN="$ROOT/scan.py"
cat > "$SCAN" <<'PY'
import os, re, sys

PLUGLY_WORDS = {"plugly", "plugly-dev", "plugly-ide"}
WRAPPERS = {"env", "command", "exec", "sudo", "nohup", "time", "builtin", "xargs", "nice", "ionice", "stdbuf", "!", "then", "do", "else", "elif", "if", "while", "until", "{"}
TIMEOUTS = {"timeout", "gtimeout", "cm_timeout"}
FLAG_VALUE = {"-u", "-g", "-n", "-s", "-k", "-C"}   # option letters that take a separate value
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
SHC_RAW = re.compile(r"""\b(?:ba|z)?sh\s+-[A-Za-z]*c\s+(?:['"])\s*(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*(?:timeout\s+\S+\s+|cm_timeout\s+\S+\s+)?(plugly-ide|plugly-dev|plugly)\b""")
DEFAULT_RAW = re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*:?-(plugly-ide|plugly-dev|plugly)\}")
ASSIGN_RAW = re.compile(r"^\s*(?:export\s+)?PLUGLY=[\"']?(plugly-ide|plugly-dev|plugly)[\"']?\s*(?:#.*)?$")
HEREDOC = re.compile(r"(?<!<)<<(?!<)-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")


def code_only(line, carry=None):
    """Return (code, carry): the line with comments and quoted text blanked, and the quote ("'" or '"')
    still open at the end of the line, which blanks the start of the next one. $( ) and backticks
    inside double quotes are kept."""
    out = []
    i, n = 0, len(line)
    mode = []  # stack: 'd' inside double quotes, 'c' inside $( ), 'b' inside backticks
    sq_open = False
    if carry:
        j = i
        while j < n:
            if line[j] == "\\" and carry == '"':
                j += 2; continue
            if line[j] == carry:
                break
            j += 1
        if j >= n:
            return "", carry
        i = j + 1
    while i < n:
        ch = line[i]
        top = mode[-1] if mode else None
        if top == "d":
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                mode.pop(); out.append(" "); i += 1; continue
            if line.startswith("$(", i):
                mode.append("c"); out.append(" $( "); i += 2; continue
            if ch == "`":
                mode.append("b"); out.append(" ` "); i += 1; continue
            i += 1; continue
        if top == "b" and ch == "`":
            mode.pop(); out.append(" ` "); i += 1; continue
        # code context (top level, inside $( ), inside backticks)
        if ch == "\\":
            out.append("  "); i += 2; continue
        if ch == "'":
            j = line.find("'", i + 1)
            if j < 0:
                sq_open = True
            i = n if j < 0 else j + 1
            out.append(" "); continue
        if ch == '"':
            mode.append("d"); out.append(" "); i += 1; continue
        if ch == "#" and (not out or out[-1] in " \t;|&("):
            break
        if line.startswith("$(", i):
            mode.append("c"); out.append(" $( "); i += 2; continue
        if ch == "`":
            mode.append("b"); out.append(" ` "); i += 1; continue
        if ch == ")" and top == "c":
            mode.pop(); out.append(" ) "); i += 1; continue
        out.append(ch); i += 1
    left = None
    if mode and mode[0] == "d":
        left = '"'
    elif sq_open:
        left = "'"
    return "".join(out), left


def segments(code):
    """Split code into command segments. A ) with no open ( ends a case pattern: its segment is dropped."""
    segs, cur, depth = [], [], 0
    i, n = 0, len(code)
    while i < n:
        two = code[i:i + 2]
        ch = code[i]
        if two in ("&&", "||", ";;"):
            segs.append("".join(cur)); cur = []; i += 2; continue
        if ch in ";|&\n`{":
            if ch == "{" and not (i + 1 >= n or code[i + 1] in " \t"):
                cur.append(ch); i += 1; continue
            segs.append("".join(cur)); cur = []; i += 1; continue
        if code.startswith("$(", i):
            segs.append("".join(cur)); cur = []; depth += 1; i += 2; continue
        if ch == "(":
            segs.append("".join(cur)); cur = []; depth += 1; i += 1; continue
        if ch == ")":
            if depth > 0:
                depth -= 1; segs.append("".join(cur)); cur = []
            else:
                cur = []  # case pattern terminator: what came before is a pattern, not a command
            i += 1; continue
        cur.append(ch); i += 1
    segs.append("".join(cur))
    return segs


def is_plugly(word):
    return os.path.basename(word.strip("\\")) in PLUGLY_WORDS


def verdict(seg):
    words = seg.split()
    k = 0
    while k < len(words):
        w = words[k]
        if ASSIGN.match(w):
            k += 1; continue
        if w in WRAPPERS:
            if w == "command" and k + 1 < len(words) and words[k + 1] in ("-v", "-V"):
                return None   # `command -v plugly` looks the name up, it does not run it
            k += 1
            while k < len(words) and words[k].startswith("-"):
                k += 2 if words[k] in FLAG_VALUE and k + 1 < len(words) else 1
            continue
        if w in TIMEOUTS:
            k += 1
            while k < len(words) and (words[k].startswith("-") or re.match(r"^[0-9.]+[smhd]?$", words[k])):
                k += 2 if words[k] in FLAG_VALUE and k + 1 < len(words) else 1
            continue
        break
    if k < len(words) and is_plugly(words[k]):
        return words[k]
    for q, w in enumerate(words[:-1]):   # find ... -exec plugly ...
        if w in ("-exec", "-execdir", "-ok") and is_plugly(words[q + 1]):
            return words[q + 1]
    return None


def scan_file(path, rel):
    hits = []
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = fh.read().split("\n")
    except OSError:
        return hits
    if not rel.endswith(".sh") and not (lines and re.match(r"#!.*\b(ba)?sh\b", lines[0])):
        return hits
    heredoc = None
    carry = None
    in_def = False
    for no, raw in enumerate(lines, 1):
        if heredoc:
            if raw.strip() == heredoc:
                heredoc = None
            continue
        if rel == "lib.sh":
            if raw.startswith("cm_cli() {"):
                in_def = True
            if in_def:
                if raw.startswith("}"):
                    in_def = False
                continue
        am = ASSIGN_RAW.match(raw)
        if am:
            hits.append((rel, no, "PLUGLY=" + am.group(1), raw.strip()[:120]))
        dm = DEFAULT_RAW.search(raw)
        if dm and not raw.lstrip().startswith("#"):
            hits.append((rel, no, dm.group(1), raw.strip()[:120]))
        sm = SHC_RAW.search(raw)
        if sm and not raw.lstrip().startswith("#"):
            hits.append((rel, no, sm.group(1), raw.strip()[:120]))
        code, carry = code_only(raw, carry)
        # a here-document opens only when << sits in code (not in a quoted string or a comment); the
        # delimiter itself is read from the raw line, because code_only blanks a quoted delimiter
        m = None
        if "<<" in code and "((" not in raw:
            m = HEREDOC.search(raw)
        for seg in segments(code):
            v = verdict(seg)
            if v:
                hits.append((rel, no, v, raw.strip()[:120]))
        if m:
            heredoc = m.group(2)
    return hits


def main(root):
    found = []
    for dirpath, dirnames, filenames in os.walk(root):
        if dirpath == root:
            dirnames[:] = [d for d in dirnames if d != "test"]   # only the top-level test dir is exempt
        for f in sorted(filenames):
            full = os.path.join(dirpath, f)
            rel = os.path.relpath(full, root)
            found.extend(scan_file(full, rel))
    for rel, no, v, text in found:
        print("%s:%d: bare %s: %s" % (rel, no, v, text))
    return 1 if found else 0


sys.exit(main(sys.argv[1]))
PY

command -v python3 >/dev/null 2>&1 || { echo "python3 is required" >&2; exit 1; }

# 1. the real tree is clean
out="$(python3 -I "$SCAN" "$SCRIPTS" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "no non-test script under scripts/ runs plugly / plugly-ide directly" || bad "bare plugly in the tree" "$out"
n="$(find "$SCRIPTS" -path "$SCRIPTS/test" -prune -o -type f -name '*.sh' -print | wc -l | tr -d ' ')"
[ "$n" -ge 30 ] && ok "scanned $n shell scripts" || bad "script count" "only $n"

# 2. a seeded copy is caught, violation by violation
SEED="$ROOT/seed"; mkdir -p "$SEED/hooks"
cat > "$SEED/seeded.sh" <<'E'
#!/usr/bin/env bash
# comment: plugly worktree list is fine here
echo "run plugly worktree list by hand"
printf 'plugly %s\n' x
fail "plugly terminal close failed"
case "$via" in
  plugly) via=plugly ;;
esac
PLUGLY="$(cm_cli)"
cm_timeout 30 "$PLUGLY" worktree list --json
command -v plugly-ide >/dev/null
cat <<'DOC'
plugly worktree list
DOC
plugly worktree list --json
timeout 30 plugly-ide terminal list
x="$(plugly host list --json)"
y=`plugly terminal list`
env FOO=1 plugly repo list
[ -n "$z" ] && plugly worktree set --comment x
PLUGLY=plugly
PLUGLY="plugly-ide"
read -r a <<< "here-string"
cat <<"EOF"
plugly documented in a quoted heredoc
EOF
x=$(( 1 << n ))
plugly worktree set --comment after-shift
xargs plugly terminal close
bash -lc "plugly worktree list"
sh -c 'cm_timeout 5 plugly-ide host list'
ssh host-a plugly worktree list
echo "usage: cmd <<EOF"
sudo -u deploy plugly worktree list
nice -n 5 plugly-ide host list
timeout --signal=KILL 5 plugly terminal list
env -i plugly repo list
PLUGLY="${PLUGLY_CLI_COMMAND:-plugly}"
find . -name x -exec plugly worktree list \;
msg='first line of help
plugly documented across a quoted line'
die "usage:
  plugly worktree list"
plugly worktree set --comment after-multiline
plugly-dev worktree list --json
timeout 5 plugly-dev host list
PLUGLY="plugly-dev"
y="${CLI:-plugly-ide}"
E
printf 'plugly worktree list\n' > "$SEED/hooks/noshebang.sh"
mkdir -p "$SEED/hooks/test"; printf '#!/usr/bin/env bash\nplugly host list\n' > "$SEED/hooks/test/deep.sh"
expected=(
  "seeded.sh:15: bare plugly"
  "seeded.sh:16: bare plugly-ide"
  "seeded.sh:17: bare plugly"
  "seeded.sh:18: bare plugly"
  "seeded.sh:19: bare plugly"
  "seeded.sh:20: bare plugly"
  "seeded.sh:21: bare PLUGLY=plugly"
  "seeded.sh:22: bare PLUGLY=plugly-ide"
  "seeded.sh:28: bare plugly"
  "seeded.sh:29: bare plugly"
  "seeded.sh:30: bare plugly"
  "seeded.sh:31: bare plugly-ide"
  "seeded.sh:34: bare plugly"
  "seeded.sh:35: bare plugly-ide"
  "seeded.sh:36: bare plugly"
  "seeded.sh:37: bare plugly"
  "seeded.sh:38: bare plugly"
  "seeded.sh:39: bare plugly"
  "seeded.sh:44: bare plugly"
  "seeded.sh:45: bare plugly-dev"
  "seeded.sh:46: bare plugly-dev"
  "seeded.sh:47: bare PLUGLY=plugly-dev"
  "seeded.sh:48: bare plugly-ide"
  "hooks/noshebang.sh:1: bare plugly"
  "hooks/test/deep.sh:2: bare plugly"
)
out="$(python3 -I "$SCAN" "$SEED" 2>&1)"; rc=$?
[ "$rc" = 1 ] && ok "a seeded copy fails the scan" || bad "seeded copy not flagged" "rc=$rc $out"
for e in "${expected[@]}"; do
  case "$out" in *"$e"*) ok "seeded violation found: $e" ;; *) bad "seeded violation missed: $e" "$out" ;; esac
done
cnt="$(printf '%s\n' "$out" | grep -c 'bare ')"
[ "$cnt" = "${#expected[@]}" ] && ok "and nothing else in it is flagged (comment, strings, case label, here-doc, command -v)" || bad "false positives" "$cnt hits: $out"

# 3. a seeded violation inside a copy of the real tree is caught too (the real scripts stay untouched)
COPY="$ROOT/copy"; mkdir -p "$COPY"
cp -R "$SCRIPTS"/. "$COPY"/
printf '\nplugly worktree list --json\n' >> "$COPY/spawn-verify.sh"
out="$(python3 -I "$SCAN" "$COPY" 2>&1)"; rc=$?
[ "$rc" = 1 ] && case "$out" in *"spawn-verify.sh:"*"bare plugly"*) true ;; *) false ;; esac \
  && ok "a bare plugly call appended to a copy of spawn-verify.sh is flagged" || bad "copy not flagged (plugly)" "rc=$rc $out"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
