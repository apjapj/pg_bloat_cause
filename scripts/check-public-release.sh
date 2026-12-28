#!/usr/bin/env bash
# vendored from the internal harness/check-public-release.sh; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@08a32a7
# vendored-sha256: 7cdd9a1a5d72d02c1e504c4392dd1e61097427be81096f5652e28a80018db332
# check-public-release.sh: fail when something that must never be published is in a release tree or
# a release archive. It runs in lint on every change and in release.sh --prepare on the one-commit
# public tree and on the unpacked PGXN archive, so a problem is found before any tag exists, not by
# the pre-push hook at the public push.
#
#   scripts/check-public-release.sh                 # tracked files of this checkout (lint)
#   scripts/check-public-release.sh --tree DIR      # tracked files of another checkout
#   scripts/check-public-release.sh --archive DIR   # every file under an unpacked archive
#
# Content rules, every mode:
#   private   internal host names, private repository and kit names, RFC1918 addresses
#   email     any address outside the pgxn.toml maintainer's domain and the RFC 2606 example domains
#   ai        any mention of the AI assistant or its vendor, or a co-author trailer
#   hosts     the names of the build and test hosts, the internal tool and image names, the
#             maintainer's first name outside the published maintainer name, and the forge account
#             outside a public repository URL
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
case "${1:-}" in
    "") ;;
    --tree) dir=${2:?--tree needs a directory} ;;
    --archive) mode=archive; dir=${2:?--archive needs a directory} ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "check-public-release: unknown argument: $1" >&2; exit 2 ;;
esac
if [ -z "$dir" ]; then
    dir=$(cd "$(dirname "$0")/.." && pwd)
fi
cd "$dir" 2>/dev/null || { echo "check-public-release: no such directory: $dir" >&2; exit 2; }

# The patterns are built from fragments so this file does not itself publish or match them.
private_host='for'"gejo"
private_repo='[Pp]ro'"be[.-]?[Kk]it"
private_infra='pg-'"dev"'[-.]infra'
lan='la'"n"
rfc_a='192'; rfc_b='168'; rfc_c='10'; rfc_d='172'
private_re="(${private_host}\.${lan}|\b[a-z0-9][a-z0-9.-]*\.${lan}\b|${private_repo}|${private_infra}|${rfc_a}\.${rfc_b}\.|\b${rfc_c}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b|\b${rfc_d}\.(1[6-9]|2[0-9]|3[01])\.)"
ai_name='cla'"ude"; ai_vendor='anth'"ropic"; coauthor='co-'"authored-by:"
# Build and test hosts, internal tools and images, case-insensitive. Fragmented like the rest.
hosts_re="\b(ba""bar|ufo-?""1|tho""th|z8""40|ge""n8)\b"
tools_re="(book""runner|draft""reader|blue""prints|book-""pg|pgext""book|nullit""zer)"
first_name='Pio'"tr"; family_name='Ada'"miak"; account='apj'"apj"
ai_re="(\b${ai_name}\b|\b${ai_vendor}\b|${coauthor})"
email_re='[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+\.)+[A-Za-z]{2,}'

maint_domain=
if [ -f pgxn.toml ]; then
    maint_domain=$(sed -n 's/^maintainer *= *"[^<]*<[^@>]*@\([^>]*\)>".*/\1/p' pgxn.toml | head -1)
fi

if [ "$mode" = tree ]; then
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "check-public-release: $dir is not a git checkout; use --archive" >&2; exit 2; }
    # What release.sh leaves out of the public commit is not checked here: the internal CI folder,
    # .mailmap and pgxn.toml [archive] leave_out. The same list is read by pgxn-meta.py.
    mapfile -t files < <(git ls-files | python3 -c '
import sys, tomllib
rules = [".""for""gejo/", ".mailmap"]
try:
    rules += list((tomllib.load(open("pgxn.toml", "rb")).get("archive") or {}).get("leave_out") or [])
except FileNotFoundError:
    pass
for line in sys.stdin:
    rel = line.rstrip("\n")
    if not any(rel == r.rstrip("/") or (r.endswith("/") and rel.startswith(r)) for r in rules):
        print(rel)
')
else
    mapfile -t files < <(find . -type f -printf '%P\n' | sort)
fi

findings=0
report() { printf '  FAIL  %s\n' "$1"; findings=$((findings + 1)); }

for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    base=${f##*/}
    case "/$f" in
        */.${ai_name}/*|*/"${ai_name^^}".md|*/"${ai_name^^}".local.md)
            report "$f: an assistant instruction file is in the release" ;;
    esac
    if [ "$mode" = archive ]; then
        case "$f" in
            .${private_host}/*) report "$f: the internal CI folder must not ship in the archive" ;;
        esac
        [ "$base" = .mailmap ] && report "$f: .mailmap must not ship in the archive"
    fi
    # The gitleaks config lists private ranges as secret keywords on purpose.
    [ "$base" = .gitleaks.toml ] && continue
    grep -Iq . "$f" 2>/dev/null || continue   # binary or empty

    while IFS= read -r hit; do
        report "$f:${hit%%:*}: private host, address or repository name"
    done < <(grep -nE "$private_re" "$f" 2>/dev/null | cut -c1-200)

    while IFS= read -r hit; do
        report "$f:${hit%%:*}: mentions the AI assistant, its vendor or a co-author trailer"
    done < <(grep -niE "$ai_re" "$f" 2>/dev/null | cut -c1-200)

    while IFS= read -r hit; do
        report "$f:${hit%%:*}: build or test host, or internal tool or image name"
    done < <(grep -niE "$hosts_re|$tools_re" "$f" 2>/dev/null | cut -c1-200)

    while IFS= read -r hit; do
        report "$f:${hit%%:*}: maintainer's first name outside the published maintainer name"
    done < <(grep -nw "$first_name" "$f" 2>/dev/null | grep -v "$first_name $family_name" | cut -c1-200)

    while IFS= read -r hit; do
        report "$f:${hit%%:*}: forge account name outside a public repository URL"
    done < <(grep -niw "$account" "$f" 2>/dev/null | grep -viE "github\.com/$account/" | cut -c1-200)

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

# A required check named after a PostgreSQL 19 pre-release never reports once CI tests 19.0, and a
# matrix still on the pre-release tests the wrong server. Comments are allowed to name them.
for wf in .github/workflows/*.yml .github/workflows/*.yaml .${private_host}/workflows/*.yml .${private_host}/workflows/*.yaml; do
    [ -f "$wf" ] || continue
    while IFS= read -r hit; do
        report "$wf:${hit%%:*}: PostgreSQL 19 pre-release in CI; 19.0 is released"
    done < <(sed 's/#.*$//' "$wf" | grep -nE '19(rc|beta)[0-9]')
done

if [ "$findings" -eq 0 ]; then
    echo "  ok    public release check ($mode, ${#files[@]} files)"
    exit 0
fi
echo "public release check failed: $findings finding(s) in $mode $dir" >&2
exit 1
