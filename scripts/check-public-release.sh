#!/usr/bin/env bash
# vendored from the internal harness/check-public-release.sh; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@b182608
# vendored-sha256: 25388b408b86fe7165febe4f335ae96fb71d0fd9fe9a869da73746ceef243bed
# check-public-release.sh: fail when something that must never be published is in a release tree or
# a release archive. It runs in lint on every change and in release.sh --prepare on the one-commit
# public tree and on the unpacked PGXN archive, so a problem is found before any tag exists, not by
# the pre-push hook at the public push.
#
#   scripts/check-public-release.sh                 # tracked files of this checkout (lint)
#   scripts/check-public-release.sh --tree DIR      # tracked files of another checkout
#   scripts/check-public-release.sh --archive DIR   # every file under an unpacked archive
#   scripts/check-public-release.sh --require-names --tree DIR   # refuse to run without the name list
#
# The names themselves (hosts, tools, private repositories, the AI assistant, the maintainer's first
# name, the forge account) are read from .forgejo/private-names.txt, or PRIVATE_NAMES. That file
# never ships, so no published file spells them, whole or in fragments. Without it only the generic
# rules run; release.sh passes --require-names, so a release cannot run with the weaker set. Every
# file is scanned with split string fragments joined ('ab'"cd" and "ab" + "cd" read as abcd).
#
# Content rules, every mode:
#   private   any *.lan host name and the private (RFC1918) address ranges
#   names     the listed hosts, tools, private repositories and AI assistant (needs the list)
#   email     any address outside the pgxn.toml maintainer's domain and the RFC 2606 example domains
#   trailer   a co-author trailer
#   person    the maintainer's first name outside the published full name, and the forge account
#             outside a public repository URL (both need the list)
# Path rules:
#   every mode     the assistant's instruction files or folder
#   --tree         paths in pgxn.toml [archive] leave_out (and the internal CI folder and .mailmap)
#                  are skipped: release.sh leaves them out of the public commit as well as the archive
#   --archive      the internal forge's CI folder and .mailmap, which never ship in the PGXN zip
#   tree, archive  a PostgreSQL 19 pre-release (rc or beta) in a CI matrix: 19.0 is released
#
# No network, no credentials. Exit 0 clean, 1 on any finding, 2 on a usage error.
set -uo pipefail

mode=tree
dir=
require_names=0
if [ "${1:-}" = --require-names ]; then require_names=1; shift; fi
case "${1:-}" in
    "") ;;
    --tree) dir=${2:?--tree needs a directory} ;;
    --archive) mode=archive; dir=${2:?--archive needs a directory} ;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "check-public-release: unknown argument: $1" >&2; exit 2 ;;
esac
if [ -z "$dir" ]; then
    dir=$(cd "$(dirname "$0")/.." && pwd)
fi
cd "$dir" 2>/dev/null || { echo "check-public-release: no such directory: $dir" >&2; exit 2; }

# Generic rules: any *.lan host name, the private address ranges, a co-author trailer and personal
# e-mail addresses. They need no list, so they run everywhere, the public tree included.
lan_re='\b[a-z0-9][a-z0-9.-]*\.lan\b'
rfc_re='(\b192\.168\.|\b10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b|\b172\.(1[6-9]|2[0-9]|3[01])\.)'
private_re="($lan_re|$rfc_re)"
coauthor_re='co-authored-by[:]'
email_re='[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+\.)+[A-Za-z]{2,}'

# Named rules: the build hosts, internal tools and repositories, the AI assistant, the maintainer's
# first name and the forge account. The names are in no file that ships: they come from the internal
# list (.forgejo/private-names.txt, which release.sh always leaves out; PRIVATE_NAMES overrides).
# A public tree has no list, so lint there runs the generic rules only and says so. release.sh
# passes --require-names, so a release never runs with the weaker set.
names_file=${PRIVATE_NAMES:-$PWD/.forgejo/private-names.txt}
names_re=""; ai_words=(); first_name=""; family_name=""; account=""
if [ -f "$names_file" ]; then
    while read -r kind pat rest; do
        case "$kind" in ''|'#'*) continue ;; esac
        case "$kind" in
            host|tool|repo) names_re="${names_re:+$names_re|}$pat" ;;
            ai) names_re="${names_re:+$names_re|}$pat"; ai_words+=("$pat") ;;
            person) first_name=$pat; family_name=${rest%% *} ;;
            account) account=$pat ;;
            path) ;;
            *) echo "check-public-release: unknown kind '$kind' in $names_file" >&2; exit 2 ;;
        esac
    done < "$names_file"
    [ -n "$names_re" ] || { echo "check-public-release: $names_file lists no names" >&2; exit 2; }
    names_re="\b($names_re)\b"
elif [ "$require_names" = 1 ]; then
    echo "check-public-release: --require-names: no private name list at $names_file" >&2
    exit 2
fi

# A name split into string fragments ('ab'"cd", "ab" + "cd") is joined before the scan, so the
# trick that hid names from earlier checks cannot hide them now.
joined() { sed -E "s/['\"][[:space:]]*(\+|\|\|)?[[:space:]]*['\"]//g" "$1"; }

maint_domain=
if [ -f pgxn.toml ]; then
    maint_domain=$(sed -n 's/^maintainer *= *"[^<]*<[^@>]*@\([^>]*\)>".*/\1/p' pgxn.toml | head -1)
fi

if [ "$mode" = tree ]; then
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "check-public-release: $dir is not a git checkout; use --archive" >&2; exit 2; }
    # What release.sh leaves out of the public commit is not checked here: the internal CI folder,
    # .mailmap and pgxn.toml [archive] leave_out. The same list is read by pgxn-meta.py.
    mapfile -t files < <(git ls-files | python3 -c '
import fnmatch, sys, tomllib
# The same fixed list as pgxn-meta.py ALWAYS_LEAVE_OUT; the template test checks the two agree.
# The internal-only template paths come from the "path" entries of the private name list.
rules = [".forgejo/", ".mailmap"]
if len(sys.argv) > 1 and sys.argv[1]:
    rules += [l.split()[1] for l in open(sys.argv[1]) if l.split()[:1] == ["path"]]
try:
    rules += list((tomllib.load(open("pgxn.toml", "rb")).get("archive") or {}).get("leave_out") or [])
except FileNotFoundError:
    pass
for line in sys.stdin:
    rel = line.rstrip("\n")
    if not any(rel == r.rstrip("/") or (r.endswith("/") and rel.startswith(r))
               or ("*" in r and fnmatch.fnmatchcase(rel, r)) for r in rules):
        print(rel)
' "$([ -f "$names_file" ] && printf '%s' "$names_file")")
else
    mapfile -t files < <(find . -type f -printf '%P\n' | sort)
fi

findings=0
report() { printf '  FAIL  %s\n' "$1"; findings=$((findings + 1)); }

for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    base=${f##*/}
    for w in "${ai_words[@]}"; do
        case "/${f,,}" in
            */."$w"/*|*/"$w".md|*/"$w".local.md)
                report "$f: an assistant instruction file is in the release" ;;
        esac
    done
    if [ "$mode" = archive ]; then
        case "$f" in
            .forgejo/*) report "$f: the internal CI folder must not ship in the archive" ;;
        esac
        [ "$base" = .mailmap ] && report "$f: .mailmap must not ship in the archive"
    fi
    # The gitleaks config lists private ranges as secret keywords on purpose.
    [ "$base" = .gitleaks.toml ] && continue
    grep -Iq . "$f" 2>/dev/null || continue   # binary or empty

    while IFS= read -r hit; do
        report "$f:${hit%%:*}: private host or address"
    done < <(joined "$f" | grep -niE "$private_re" 2>/dev/null | cut -c1-200)

    while IFS= read -r hit; do
        report "$f:${hit%%:*}: co-author trailer"
    done < <(grep -niE "$coauthor_re" "$f" 2>/dev/null | cut -c1-200)

    while IFS= read -r line; do
        n=${line%%:*}
        for addr in $(printf '%s\n' "${line#*:}" | grep -oE "$email_re"); do
            domain=${addr#*@}; domain=${domain,,}
            case "$domain" in
                example.com|example.org|example.net|*.example.com|*.example.org|*.example.net) continue ;;
                *.example|*.invalid|*.test|*.localhost) continue ;;
            esac
            [ -n "$maint_domain" ] && [ "$domain" = "${maint_domain,,}" ] && continue
            report "$f:$n: email address $addr is outside the maintainer domain${maint_domain:+ ($maint_domain)}"
        done
    done < <(grep -nE "$email_re" "$f" 2>/dev/null)
done

# One pass over every file in Python for the rules a line-by-line grep cannot do well:
#   names     listed names with a letter-only boundary on the right (NAME_ci and NAME2 are hits),
#             after joining string fragments, also across lines ('a' 'b', 'a' + 'b', 'a' || 'b',
#             backslash-newline), after NFKC folding, and inside base64 and hex runs
#   paths     the same names in file and folder names
#   binary    any binary file (a NUL byte or not UTF-8; UTF-16 counts) unless pgxn.toml
#             [archive] allow_binary lists it (globs): a text scan cannot see inside one
#   unicode   zero-width characters, and words that mix Latin with Cyrillic or Greek letters
# The binary and unicode rules need no list; the others do.
read -r -d '' scan_py <<'PY'
import base64, binascii, fnmatch, os, re, sys, tomllib, unicodedata
names_file, files = sys.argv[1], [f for f in sys.stdin.read().split("\0") if f]
words, first, family, account = [], None, None, None
if names_file:
    for line in open(names_file, encoding="utf-8"):
        p = line.split()
        if not p or p[0].startswith("#"):
            continue
        if p[0] in ("host", "tool", "repo", "ai"):
            words.append(p[1])
        elif p[0] == "person":
            first, family = p[1], (p[2] if len(p) > 2 else "")
        elif p[0] == "account":
            account = p[1]
L, R = r"(?<![a-z0-9])", r"(?![a-z])"
names = re.compile(L + "(?:" + "|".join(words) + ")" + R, re.I) if words else None
# Inside decoded bytes the name may run into anything, so no boundaries there.
bare = re.compile("|".join(words), re.I) if words else None
first_re = re.compile(L + re.escape(first) + R + "(?![ \t]+" + re.escape(family) + ")", re.I) if first else None
account_re = re.compile(r"(?<!github\.com/)" + L + re.escape(account) + R, re.I) if account else None
try:
    allow = (tomllib.load(open("pgxn.toml", "rb")).get("archive") or {}).get("allow_binary") or []
except (FileNotFoundError, tomllib.TOMLDecodeError):
    allow = []
JOIN = re.compile(r"""\\\r?\n|['"][ \t]*(?:(?:\+|\|\|)[ \t]*)?(?:\\?\r?\n[ \t]*(?:(?:\+|\|\|)[ \t]*)?)*['"]""")
ZERO = re.compile("[\u200b\u200c\u200d\u2060\u00ad\ufeff]")
B64 = re.compile(r"[A-Za-z0-9+/]{6,}={0,2}")
HEX = re.compile(r"(?:\\x[0-9a-fA-F]{2}){4,}|(?<![0-9a-fA-F])(?:[0-9a-fA-F]{2}){5,}(?![0-9a-fA-F])")
out = []
def report(f, n, what):
    out.append(f"{f}:{n}: {what}")
def joined(t):
    parts, pos, last = [], [], 0
    for m in JOIN.finditer(t):
        parts.append(t[last:m.start()]); pos.extend(range(last, m.start())); last = m.end()
    parts.append(t[last:]); pos.extend(range(last, len(t)))
    return "".join(parts), pos
def decoded(t):
    for m in B64.finditer(t):
        s = m.group(0)
        try:
            yield m.start(), base64.b64decode(s + "=" * (-len(s) % 4)).decode("utf-8")
        except (binascii.Error, UnicodeDecodeError, ValueError):
            pass
    for m in HEX.finditer(t):
        try:
            yield m.start(), bytes.fromhex(m.group(0).replace("\\x", "")).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            pass
def script_of(ch):
    n = unicodedata.name(ch, "")
    return "latin" if "LATIN" in n else "cyrillic" if "CYRILLIC" in n else "greek" if "GREEK" in n else None
for f in files:
    if names and names.search(unicodedata.normalize("NFKC", f)):
        report(f, 0, "a file or folder name is a build or test host, internal tool, private repository or AI assistant name")
    if not os.path.isfile(f):
        continue
    raw = open(f, "rb").read()
    try:
        if b"\0" in raw:
            raise UnicodeDecodeError("utf-8", b"", 0, 1, "NUL")
        t = raw.decode("utf-8")
    except UnicodeDecodeError:
        if not any(fnmatch.fnmatchcase(f, g) for g in allow):
            report(f, 0, "binary file not listed in pgxn.toml [archive] allow_binary")
        continue
    if os.path.basename(f) == ".gitleaks.toml":
        continue
    line = lambda i: t.count("\n", 0, i) + 1
    for m in ZERO.finditer(t):
        if not (m.group(0) == "\ufeff" and m.start() == 0):
            report(f, line(m.start()), f"invisible character U+{ord(m.group(0)):04X}")
    for m in re.finditer(r"\w+", t):
        if len({script_of(c) for c in m.group(0)} - {None}) > 1:
            report(f, line(m.start()), "a word mixes Latin with Cyrillic or Greek letters")
    if not names:
        continue
    j, pos = joined(unicodedata.normalize("NFKC", t)) if unicodedata.is_normalized("NFKC", t) else joined(t)
    seen = set()
    for rx, what in ((names, "build or test host, internal tool, private repository or AI assistant name"),
                     (first_re, "maintainer's first name outside the published maintainer name"),
                     (account_re, "forge account name outside a public repository URL")):
        if rx is None:
            continue
        for m in rx.finditer(j):
            n = line(pos[m.start()]) if m.start() < len(pos) else line(len(t))
            if (n, what) not in seen:
                seen.add((n, what)); report(f, n, what)
    if not unicodedata.is_normalized("NFKC", t):
        for m in names.finditer(unicodedata.normalize("NFKC", t)):
            report(f, 0, "a listed name in compatibility characters (NFKC)"); break
    for at, d in decoded(t):
        if bare.search(d):
            report(f, line(at), "a listed name inside a base64 or hex run")
print("\n".join(out))
PY
while IFS= read -r hit; do
    [ -n "$hit" ] && report "$hit"
done < <(printf '%s\0' "${files[@]}" | python3 -c "$scan_py" "$([ -n "$names_re" ] && printf '%s' "$names_file")")

# A required check named after a PostgreSQL 19 pre-release never reports once CI tests 19.0, and a
# matrix still on the pre-release tests the wrong server. Comments are allowed to name them.
for wf in .github/workflows/*.yml .github/workflows/*.yaml .forgejo/workflows/*.yml .forgejo/workflows/*.yaml; do
    [ -f "$wf" ] || continue
    while IFS= read -r hit; do
        report "$wf:${hit%%:*}: PostgreSQL 19 pre-release in CI; 19.0 is released"
    done < <(sed 's/#.*$//' "$wf" | grep -nE '19(rc|beta)[0-9]')
done

if [ "$findings" -eq 0 ]; then
    if [ -n "$names_re" ]; then
        echo "  ok    public release check ($mode, ${#files[@]} files)"
    else
        echo "  ok    public release check ($mode, ${#files[@]} files; generic rules only: no private name list here)"
    fi
    exit 0
fi
echo "public release check failed: $findings finding(s) in $mode $dir" >&2
exit 1
