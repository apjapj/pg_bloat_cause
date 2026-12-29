#!/usr/bin/env bash
# vendored from the internal harness/release-folder.sh; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@ed2031c
# vendored-sha256: bc97ee711d12a04d77e7fee67e9e6e76637ff552c5440727567ded0e8b7d6d12
# scripts/release-folder.sh: build the release folder that the PGXN upload is made from, with one
# name and one layout for every extension, or check that a folder still has them.
#
#   ./scripts/release-folder.sh                      # run release.sh --prepare, build the folder
#   ./scripts/release-folder.sh --supersede <why>    # the same, after renaming an earlier folder
#   ./scripts/release-folder.sh --name               # print the folder path it would build
#   ./scripts/release-folder.sh --check <folder>     # the folder is complete and ready to upload
#
# The folder is <root>/<ext>-release-<version>-<YYMMDD>-public (the date is today's, local
# time; RELEASE_DATE overrides it). <root> is default_root below, or RELEASE_ROOT. Its contents:
#
#   <ext>-<version>.zip      the file to upload to PGXN
#   SHA1SUMS, SHA256SUMS     checksums of that zip (PGXN shows the SHA-1)
#   META.json                the zip's META.json
#   PUBLISH-<version>.md     what was published where; written as a form, filled in by hand
#   release-prepare.log      the whole release.sh --prepare output
#   public-tree-files.txt    every file in the public commit
#   zip-test-summary.txt     one line per PostgreSQL major from the zip test; replaced by hand
#   public-clone/            a clone holding only the one-commit public tree and its tag
#   out/                     everything release.sh --prepare wrote, unchanged
#   extra/                   (optional) anything else; nothing else may sit at the top level
#
# Only one folder per version ends in -public. A rebuild needs --supersede <why>: every earlier
# <ext>-release-<version>-*-public folder is renamed to ...-superseded-<why> first, so the folder
# that ends in -public is always the current one. Nothing is pushed, tagged or uploaded.
# shellcheck disable=SC2015  # ok and bad always succeed, so A && ok || bad is safe here
set -euo pipefail

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

# The one setting for where release folders go. RELEASE_ROOT overrides it for a single run.
default_root="$HOME/software/pg-extension-releases"
root=${RELEASE_ROOT:-$default_root}
stamp=${RELEASE_DATE:-$(date +%y%m%d)}
suffix=public
layout_files="SHA1SUMS SHA256SUMS META.json release-prepare.log public-tree-files.txt zip-test-summary.txt"
not_run_marker='zip test not run yet'
form_marker='(fill in)'

mode=build; why=""; target=""
case "${1:-}" in
    "") ;;
    --supersede) mode=build; why=${2:-}; [ -n "$why" ] || { echo 'release-folder: --supersede needs a reason, such as pre-readme' >&2; exit 2; } ;;
    --name) mode=name ;;
    --check) mode=check; target=${2:-}; [ -n "$target" ] || { echo 'release-folder: --check needs a folder' >&2; exit 2; } ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'release-folder: unknown argument: %s\n' "$1" >&2; exit 2 ;;
esac
case "$why" in
    *[!a-zA-Z0-9.-]*) echo "release-folder: the reason may hold only letters, digits, dots and dashes: $why" >&2; exit 2 ;;
esac
[[ "$stamp" =~ ^[0-9]{6}$ ]] || { echo "release-folder: RELEASE_DATE must be YYMMDD: $stamp" >&2; exit 2; }

fail=0
bad() { printf '  FAIL  %s\n' "$1"; fail=1; }
ok()  { printf '  ok    %s\n' "$1"; }

check_folder() {
    local dir=${1%/} base ext version
    [ -d "$dir" ] || { echo "release-folder: no such folder: $dir" >&2; return 2; }
    base=$(basename "$dir")
    if [[ "$base" =~ ^([a-z0-9_]+)-release-([0-9]+\.[0-9]+\.[0-9]+)-([0-9]{6})-${suffix}$ ]]; then
        ext=${BASH_REMATCH[1]}; version=${BASH_REMATCH[2]}
        ok "name: $base"
    else
        bad "name: $base is not <ext>-release-<version>-<YYMMDD>-$suffix"
        return 1
    fi
    local zip="$ext-$version.zip" f
    for f in "$zip" $layout_files "PUBLISH-$version.md"; do
        [ -f "$dir/$f" ] && ok "$f" || bad "$f is missing"
    done
    for f in public-clone out; do
        [ -d "$dir/$f" ] && ok "$f/" || bad "$f/ is missing"
    done
    # Anything outside the layout goes in extra/, so every release folder reads the same.
    local entry extras=""
    while IFS= read -r entry; do
        case "$entry" in
            "$zip"|SHA1SUMS|SHA256SUMS|META.json|release-prepare.log|public-tree-files.txt|zip-test-summary.txt|"PUBLISH-$version.md"|public-clone|out|extra) ;;
            *) extras="$extras $entry" ;;
        esac
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)
    [ -z "$extras" ] && ok "nothing outside the layout" || bad "outside the layout (move to extra/):$extras"

    if [ -f "$dir/$zip" ]; then
        if [ -f "$dir/SHA1SUMS" ] && [ -f "$dir/SHA256SUMS" ]; then
            ( cd "$dir" && sha1sum --quiet -c SHA1SUMS && sha256sum --quiet -c SHA256SUMS ) >/dev/null 2>&1 \
                && ok "SHA1SUMS and SHA256SUMS match $zip" || bad "SHA1SUMS or SHA256SUMS does not match $zip"
            grep -q " $zip\$" "$dir/SHA1SUMS" 2>/dev/null && grep -q " $zip\$" "$dir/SHA256SUMS" 2>/dev/null \
                || bad "SHA1SUMS and SHA256SUMS must name $zip"
        fi
        if [ -f "$dir/out/$zip" ]; then
            cmp -s "$dir/$zip" "$dir/out/$zip" && ok "$zip is the one release.sh built (out/$zip)" \
                || bad "$zip differs from out/$zip"
        else
            bad "out/$zip is missing"
        fi
        if [ -f "$dir/META.json" ]; then
            python3 - "$dir/META.json" "$ext" "$version" <<'PY' && ok "META.json names $ext $version" || bad "META.json does not name $ext $version"
import json, sys
m = json.load(open(sys.argv[1]))
raise SystemExit(0 if m.get("name") == sys.argv[2] and m.get("version") == sys.argv[3] else 1)
PY
        fi
    fi
    if [ -f "$dir/zip-test-summary.txt" ]; then
        local s="$dir/zip-test-summary.txt" major missing=""
        if grep -qF "$not_run_marker" "$s"; then
            bad "zip-test-summary.txt still says the zip test has not run"
        else
            for major in 14 15 16 17 18 19; do
                grep -qE "PG $major exit 0\b" "$s" || missing="$missing $major"
            done
            [ -z "$missing" ] && ok "zip test passed on PG 14-19" || bad "zip-test-summary.txt has no 'PG <major> exit 0' line for:$missing"
        fi
    fi
    if [ -f "$dir/PUBLISH-$version.md" ]; then
        grep -qF "$form_marker" "$dir/PUBLISH-$version.md" \
            && bad "PUBLISH-$version.md still has '$form_marker' fields" || ok "PUBLISH-$version.md is filled in"
    fi
    if [ -d "$dir/public-clone" ]; then
        local parents
        parents=$(git -C "$dir/public-clone" rev-list --parents -n1 HEAD 2>/dev/null | wc -w)
        [ "$parents" = 1 ] && ok "public-clone/ holds one parentless commit" || bad "public-clone/ HEAD is not a single parentless commit"
        git -C "$dir/public-clone" rev-parse --quiet --verify "refs/tags/v$version" >/dev/null \
            && ok "public-clone/ has tag v$version" || bad "public-clone/ has no tag v$version"
    fi
    return "$fail"
}

if [ "$mode" = check ]; then
    printf '== release folder %s\n' "$target"
    check_folder "$target" && { echo 'ready to upload'; exit 0; }
    echo 'not ready: fix the lines marked FAIL' >&2
    exit 1
fi

src=$PWD
control=$(find "$src" -maxdepth 1 -name '*.control' -print -quit)
[ -n "$control" ] || { echo 'release-folder: no *.control file in the repository root' >&2; exit 2; }
ext=$(basename "$control" .control)
version=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" "$control")
[ -n "$version" ] || { echo "release-folder: $control has no default_version" >&2; exit 2; }
name="$ext-release-$version-$stamp-$suffix"
dest="$root/$name"

if [ "$mode" = name ]; then
    printf '%s\n' "$dest"
    exit 0
fi

mkdir -p "$root"
release_sh=${RELEASE_SH:-$src/scripts/release.sh}
[ -x "$release_sh" ] || { echo "release-folder: $release_sh is missing or not executable" >&2; exit 2; }

# Earlier folders for this version that still claim to be current.
mapfile -t current < <(find "$root" -mindepth 1 -maxdepth 1 -type d -name "$ext-release-$version-*-$suffix" -printf '%p\n' | sort)
if [ "${#current[@]}" -gt 0 ] && [ -z "$why" ]; then
    echo "release-folder: a folder for $ext $version already ends in -$suffix:" >&2
    printf '  %s\n' "${current[@]}" >&2
    echo "Re-run with --supersede <why> (such as pre-readme) to rename it ...-superseded-<why> and build a new one." >&2
    exit 2
fi
for old in "${current[@]}"; do
    renamed="${old%-"$suffix"}-superseded-$why"
    [ ! -e "$renamed" ] || { echo "release-folder: $renamed already exists; choose another reason" >&2; exit 2; }
done

partial="$root/.$name.partial"
rm -rf "$partial"
mkdir "$partial"
tmp=""
cleanup() { rm -rf "$partial"; if [ -n "$tmp" ]; then rm -rf "$tmp"; fi; }
trap cleanup EXIT

printf '== release.sh --prepare (log: release-prepare.log)\n'
set +e
"$release_sh" --prepare 2>&1 | tee "$partial/release-prepare.log"
rc=${PIPESTATUS[0]}
set -e
[ "$rc" = 0 ] || { echo "release-folder: release.sh --prepare failed (exit $rc); no folder built" >&2; exit "$rc"; }

tmp=$(sed -n 's/^Artifacts kept at: //p' "$partial/release-prepare.log" | tail -1)
fresh=$(sed -n 's/^fresh commit: *//p' "$partial/release-prepare.log" | tail -1)
head=$(sed -n 's/^head: *//p' "$partial/release-prepare.log" | head -1)
[ -n "$tmp" ] && [ -d "$tmp/out" ] && [ -d "$tmp/clone" ] || { echo 'release-folder: release.sh did not report its artifact folder' >&2; exit 1; }
zip="$ext-$version.zip"
[ -f "$tmp/out/$zip" ] || { echo "release-folder: release.sh wrote no $zip" >&2; exit 1; }

printf '\n== release folder\n'
cp -a "$tmp/out" "$partial/out"
cp "$tmp/out/$zip" "$partial/$zip"
cp "$tmp/out/META.json" "$partial/META.json"
( cd "$partial" && sha1sum "$zip" > SHA1SUMS && sha256sum "$zip" > SHA256SUMS )
git clone --quiet --no-local --single-branch --branch "public-v$version" "$tmp/clone" "$partial/public-clone"
git -C "$partial/public-clone" remote remove origin
git -C "$partial/public-clone" ls-tree -r --name-only HEAD > "$partial/public-tree-files.txt"
sha1=$(cut -d' ' -f1 "$partial/SHA1SUMS")
sha256=$(cut -d' ' -f1 "$partial/SHA256SUMS")

printf '# %s %s: %s\n' "$ext" "$version" "$not_run_marker" > "$partial/zip-test-summary.txt"
printf '# Replace this file: a title line, then one line per major, such as\n' >> "$partial/zip-test-summary.txt"
printf '# %s PG 14 exit 0: <postgres --version>; not ok: 0; defects: <runner summary>\n' "$ext-$version" >> "$partial/zip-test-summary.txt"

cat > "$partial/PUBLISH-$version.md" <<EOF
# $ext $version

- Built: $(date -u +%Y-%m-%dT%H:%MZ) from internal commit ${head:-$form_marker}
- Public commit: ${fresh:-$form_marker} (one commit, no parent; public-clone/)
- PGXN zip: $zip
  - SHA-1   $sha1
  - SHA-256 $sha256
- Internal tag: $form_marker
- GitHub: $form_marker
- Zip test: zip-test-summary.txt ($form_marker: host and majors)
- Scans and release.sh output: out/, release-prepare.log
EOF

for old in "${current[@]}"; do
    renamed="${old%-"$suffix"}-superseded-$why"
    mv "$old" "$renamed"
    printf 'superseded: %s\n' "$renamed"
done
mv "$partial" "$dest"
trap - EXIT
rm -rf "$tmp"

printf 'folder:  %s\n' "$dest"
printf 'zip:     %s\n' "$dest/$zip"
printf 'SHA-1:   %s\n' "$sha1"
printf 'SHA-256: %s\n' "$sha256"
printf '\nNext: run the zip test and replace zip-test-summary.txt, fill in PUBLISH-%s.md after\n' "$version"
printf 'publishing, then ./scripts/release-folder.sh --check %s\n' "$dest"
