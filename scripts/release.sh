#!/usr/bin/env bash
# vendored from the internal harness/release.sh; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@9288734
# vendored-sha256: 7e1e3a8431850ded3fab385f523b13e5f33733ea19b7d248f5e4d07f7e2c272c
# scripts/release.sh: prepare a public release from the current clean commit.
#
# Dry-run by default. It prints what it would do and changes nothing.
#
#   ./scripts/release.sh              # dry run
#   ./scripts/release.sh --prepare    # build the local release artifacts
#
# --prepare writes only into a fresh temporary directory. It creates a one-commit
# public tree, a local throwaway tag in that temporary clone, the PGXN archive,
# and the scan output. It never pushes, uploads, creates a tag in this working
# repository, reads a credential, or writes outside the temporary directory.
#
# Publishing is deliberately not implemented here. The checklist in
# docs/release.md lists the manual commands and the read-only checks before each.
set -euo pipefail

usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
}

mode=dry-run
case "${1:-}" in
    "") ;;
    --prepare) mode=prepare ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'release: unknown argument: %s\n' "$1" >&2; exit 2 ;;
esac

src=$PWD
control=$(find "$src" -maxdepth 1 -name '*.control' -print -quit)
[ -n "$control" ] || { echo 'release: no *.control file in the repository root' >&2; exit 2; }
ext=$(basename "$control" .control)
version=$(sed -n "s/^default_version *= *'\([^']*\)'/\1/p" "$control")
[ -n "$version" ] || { echo "release: $control has no default_version" >&2; exit 2; }
tag="v$version"
short=${ext#pg_}
[ "$short" != "$ext" ] || short=$ext

[ -f "$src/pgxn.toml" ] || { echo 'release: pgxn.toml is missing' >&2; exit 2; }
[ -x "$src/scripts/pgxn-meta.py" ] || { echo 'release: scripts/pgxn-meta.py is missing or not executable' >&2; exit 2; }
[ -x "$src/scripts/check-internal-refs.sh" ] || { echo 'release: scripts/check-internal-refs.sh is missing or not executable' >&2; exit 2; }
[ -x "$src/scripts/check-public-release.sh" ] || { echo 'release: scripts/check-public-release.sh is missing or not executable' >&2; exit 2; }

# The private name list (hosts, tools, private repositories, the AI assistant): the checks below
# read it, and no file that ships spells those names. It lives in the internal CI folder, which never
# reaches the public tree, so the public worktree's checks get it through PRIVATE_NAMES. Without it
# the checks would fall back to their generic rules, so the release refuses instead.
PRIVATE_NAMES=${PRIVATE_NAMES:-$src/.forgejo/private-names.txt}
case "$PRIVATE_NAMES" in /*) ;; *) PRIVATE_NAMES=$src/$PRIVATE_NAMES ;; esac
[ -f "$PRIVATE_NAMES" ] || { echo "release: the private name list $PRIVATE_NAMES is missing; re-sync the template (or re-vendor) so .forgejo/private-names.txt is present" >&2; exit 2; }
export PRIVATE_NAMES

# The release kit in this repository is a copy. A copy older than the canonical one has released with
# rules that were already fixed, so the release refuses until it is re-vendored or re-synced.
# HARNESS_DIR names the canonical harness folder (the internal checkout); it is not reachable from
# here otherwise. A dry run without it warns; --prepare without it refuses.
kit_stale=""
if [ -n "${HARNESS_DIR:-}" ]; then
    [ -d "$HARNESS_DIR" ] || { echo "release: HARNESS_DIR=$HARNESS_DIR is not a folder" >&2; exit 2; }
    for name in release.sh pgxn-meta.py check-internal-refs.sh check-public-release.sh; do
        canon="$HARNESS_DIR/$name"; copy="$src/scripts/$name"
        [ -f "$canon" ] || { echo "release: $canon is missing" >&2; exit 2; }
        [ -f "$copy" ] || continue
        # Compare the bodies: drop the shebang and the copy's own header (vendored-* or template-*).
        if ! cmp -s <(sed '1{/^#!/d}' "$canon") \
                    <(sed -e '1{/^#!/d}' -e '/^# vendored from the /d' -e '/^# Edit the /d' \
                          -e '/^# vendored-from: /d' -e '/^# vendored-sha256: /d' -e '/^# template-sha256: /d' "$copy"); then
            kit_stale="$kit_stale scripts/$name"
        fi
    done
    [ -f "$HARNESS_DIR/private-names.txt" ] || { echo "release: $HARNESS_DIR/private-names.txt is missing" >&2; exit 2; }
    if ! cmp -s "$HARNESS_DIR/private-names.txt" \
                <(sed -e '/^# vendored from the /d' -e '/^# Edit the /d' -e '/^# vendored-from: /d' \
                      -e '/^# vendored-sha256: /d' -e '/^# template-sha256: /d' "$PRIVATE_NAMES"); then
        kit_stale="$kit_stale $PRIVATE_NAMES"
    fi
    if [ -n "$kit_stale" ]; then
        echo "release: these release-kit copies differ from $HARNESS_DIR:$kit_stale" >&2
        echo "release: re-vendor (released repositories) or re-sync the template (the others), then retry" >&2
        exit 2
    fi
elif [ "$mode" = prepare ]; then
    echo 'release: set HARNESS_DIR to the canonical harness folder, so the release kit copies can be' >&2
    echo 'release: checked against it; a stale copy has released with rules that were already fixed' >&2
    exit 2
else
    echo 'release: warning: HARNESS_DIR is not set, so the release kit copies were not compared' >&2
fi

head=$(git -C "$src" rev-parse HEAD)
tree=$(git -C "$src" rev-parse HEAD^{tree})
dirty=$(git -C "$src" status --porcelain)
if [ -n "$dirty" ]; then
    echo 'release: the working tree is not clean' >&2
    printf '%s\n' "$dirty" >&2
    exit 2
fi

have() { command -v "$1" >/dev/null 2>&1; }
have_detect() { python3 -c 'import detect_secrets' >/dev/null 2>&1; }

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

step "release"
say "extension: $ext"
say "version:   $version"
say "tag:       $tag"
say "head:      $head"
say "tree:      $tree"
say "mode:      $mode"

step "prerequisites"
for tool in git unzip python3; do
    have "$tool" && say "ok   $tool" || say "miss $tool"
done
have gitleaks && say 'ok   gitleaks' || say 'warn gitleaks is not installed; the tree scan will be skipped'
have_detect && say 'ok   detect-secrets' || say 'warn detect-secrets is not installed; the tree scan will be skipped'
have validate_pgxn_meta && say 'ok   validate_pgxn_meta' || say 'warn validate_pgxn_meta is not installed; the official META validation will be skipped'
have shellcheck && say 'ok   shellcheck' || say 'warn shellcheck is not installed'

# The public commit and tag carry the identity of whoever runs this. Only the maintainer address
# in pgxn.toml may appear in a public commit, so --prepare refuses any other user.email.
maint_email=$(sed -n 's/^maintainer *= *"[^<]*<\([^>]*\)>".*/\1/p' "$src/pgxn.toml")
id_email=$(git -C "$src" config user.email || true)
[ -n "$maint_email" ] || { echo 'release: pgxn.toml has no maintainer address' >&2; exit 2; }
if [ "$id_email" != "$maint_email" ]; then
    if [ "$mode" = prepare ]; then
        echo "release: git user.email is '$id_email', not the pgxn.toml maintainer address '$maint_email'; set it in this repository before preparing a public commit" >&2
        exit 2
    fi
    say "WARNING: git user.email is '$id_email', not '$maint_email'; --prepare will refuse"
fi

# No empty releases. A version whose update script from the previous release changes nothing, with no
# C source change either, publishes only paperwork: a clean-up waits on main for the next real release
# instead. The only way past is RELEASE_ALLOW_EMPTY set to the recorded reason, with the maintainer's word.
step "release content"
prev=$(git -C "$src" tag --merged "$head" --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | grep -vx "$tag" | head -1 || true)
if [ -z "$prev" ]; then
    say "first release: no earlier release tag on this history"
else
    prev_version=${prev#v}
    update="$src/$ext--$prev_version--$version.sql"
    c_changed=$(git -C "$src" diff --name-only "$prev" "$head" -- '*.c' '*.h' | head -5)
    empty=0
    if [ -f "$update" ]; then
        body=$(sed -e '/^[[:space:]]*\\echo/d' -e 's/--.*$//' "$update" | tr -d '[:space:]')
        if [ -z "$body" ] && [ -z "$c_changed" ]; then empty=1; fi
        say "previous release: $prev; update script $(basename "$update"): $([ -z "$body" ] && echo 'no SQL' || echo 'has SQL')${c_changed:+; C sources changed}"
    else
        say "previous release: $prev; no $(basename "$update") (the release-tag check requires an update path)"
    fi
    if [ "$empty" = 1 ]; then
        if [ -n "${RELEASE_ALLOW_EMPTY:-}" ]; then
            say "WARNING: empty release allowed by RELEASE_ALLOW_EMPTY: $RELEASE_ALLOW_EMPTY"
        elif [ "$mode" = prepare ]; then
            echo "release: $version changes no SQL and no C source over $prev; this would be an empty release. Leave the change on main for the next real release." >&2
            exit 2
        else
            say "WARNING: $version changes no SQL and no C source over $prev; --prepare will refuse (empty release)"
        fi
    fi
fi

if [ "$mode" = dry-run ]; then
    step "plan"
    say "1. make a temporary clone of $head"
    say "2. build a one-commit public tree with no parent: $tree minus pgxn.toml [archive] leave_out"
    say "3. create the local throwaway tag $tag in that temporary clone only"
    say "4. run scripts/check-internal-refs.sh, scripts/check-public-release.sh, gitleaks and detect-secrets on the tree"
    say "5. run scripts/pgxn-meta.py --check --tag $tag"
    say "6. build $ext-$version.zip and validate META.json"
    say "7. list and scan the archive contents (check-public-release.sh --archive), and print the PGXN documentation list"
    say "8. print the artifact paths and the manual publishing checklist"
    say ""
    say "This is a dry run. Re-run with --prepare to write the temporary artifacts."
    say "No push, tag, release, or PGXN upload is implemented by this script."
    exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/${ext}-release.XXXXXX")
keep=0
trap 'if [ "$keep" = 0 ]; then rm -rf "$tmp"; fi' EXIT
clone="$tmp/clone"
worktree="$tmp/tree"
out="$tmp/out"
mkdir -p "$out"

step "temporary clone"
git clone --quiet --no-local "$src" "$clone"
git -C "$clone" cat-file -e "$head^{commit}" || { echo "release: the clone does not contain $head" >&2; exit 1; }
git -C "$clone" checkout --quiet --detach "$head"
say "clone: $clone"

if git -C "$clone" rev-parse --quiet --verify "refs/tags/$tag" >/dev/null 2>&1; then
    inherited_commit=$(git -C "$clone" rev-parse --quiet --verify "refs/tags/$tag^{commit}" 2>/dev/null || true)
    if [ -z "$inherited_commit" ]; then
        echo "release: inherited tag $tag cannot be resolved to a commit; refusing to replace it in the temporary clone" >&2
        exit 1
    fi
    if [ "$inherited_commit" != "$head" ]; then
        echo "release: internal tag $tag points at $inherited_commit, not the commit being released ($head); refusing to replace it in the temporary clone" >&2
        exit 1
    fi
    say "internal tag $tag present at $inherited_commit; packaging tag in the temporary clone replaces it"
    git -C "$clone" tag -d "$tag" >/dev/null
fi

name=$(git -C "$src" config user.name || true)
email=$(git -C "$src" config user.email || true)
[ -n "$name" ] || name='Release Builder'
[ -n "$email" ] || email='release@example.invalid'
export GIT_AUTHOR_NAME="$name" GIT_AUTHOR_EMAIL="$email"
export GIT_COMMITTER_NAME="$name" GIT_COMMITTER_EMAIL="$email"

step "one-commit public tree"
# The public tree is the release commit's tree minus what never ships: the internal CI folder,
# .mailmap and pgxn.toml [archive] leave_out (pgxn-meta.py --print-leave-out, the same list the
# archive uses). Internal records stay on the internal forge.
mapfile -t leave < <(cd "$src" && ./scripts/pgxn-meta.py --print-leave-out)
export GIT_INDEX_FILE="$tmp/public-index"
git -C "$clone" read-tree "$head"
for rule in "${leave[@]}"; do
    [ -n "$rule" ] || continue
    git -C "$clone" rm -r -q --cached --ignore-unmatch -- "${rule%/}" >/dev/null
done
public_tree=$(git -C "$clone" write-tree)
unset GIT_INDEX_FILE
removed=$(git -C "$clone" diff --name-only "$tree" "$public_tree" | wc -l)
say "left out of the public tree: $removed file(s) by ${#leave[@]} rule(s)"
left=$(git -C "$clone" ls-tree -r --name-only "$public_tree" | python3 -c '
import fnmatch, sys
rules = [r for r in sys.argv[1:] if r]
for rel in (l.rstrip("\n") for l in sys.stdin):
    if any(rel == r.rstrip("/") or (r.endswith("/") and rel.startswith(r))
           or ("*" in r and fnmatch.fnmatchcase(rel, r)) for r in rules):
        print(rel)
' "${leave[@]}")
[ -z "$left" ] || { echo "release: left-out paths are still in the public tree: $left" >&2; exit 1; }
tree=$public_tree
fresh=$(printf '%s\n' "$ext $version" | git -C "$clone" commit-tree "$tree")
git -C "$clone" branch "public-$tag" "$fresh"
git -C "$clone" tag -a "$tag" "$fresh" -m "$ext $version"
fresh_tree=$(git -C "$clone" rev-parse "$fresh^{tree}")
[ "$fresh_tree" = "$tree" ] || { echo "release: fresh tree $fresh_tree is not $tree" >&2; exit 1; }
parents=$(git -C "$clone" cat-file -p "$fresh" | sed -n 's/^parent //p')
[ -z "$parents" ] || { echo "release: fresh commit has parents: $parents" >&2; exit 1; }
say "commit: $fresh"
say "tree:   $fresh_tree (matches)"
say "parents: none"
git -C "$clone" worktree add --quiet --detach "$worktree" "$fresh"

step "tree scans"
( cd "$worktree" && ./scripts/check-internal-refs.sh )
say "ok   internal references"
"$worktree/scripts/check-public-release.sh" --require-names --tree "$worktree"
# The README family section: a release must be on the family list and carry the generated block.
# Lint lets an unlisted extension with no block pass while it is being built; this does not.
if [ -f "$worktree/scripts/family-section.py" ]; then
    ( cd "$worktree" && python3 ./scripts/family-section.py --check --release )
    say "ok   README family section"
else
    say "note no scripts/family-section.py in this tree: re-vendor or re-sync the release kit for the family check"
fi

gl_conf=()
[ -f "$worktree/.gitleaks.toml" ] && gl_conf=(--config "$worktree/.gitleaks.toml")
if have gitleaks; then
    ( cd "$worktree" && gitleaks detect --source . --no-git "${gl_conf[@]}" --redact --no-banner )
    ( cd "$clone" && gitleaks detect --source . --log-opts="$fresh" "${gl_conf[@]}" --redact --no-banner )
    say "ok   gitleaks"
else
    say "skip gitleaks"
fi

if have_detect; then
    ( cd "$worktree" && python3 -m detect_secrets scan --all-files > "$out/detect-secrets.json" )
    say "ok   detect-secrets: $out/detect-secrets.json"
else
    say "skip detect-secrets"
fi

step "PGXN metadata"
( cd "$worktree" && ./scripts/pgxn-meta.py --check --tag "$tag" > "$out/META.json" )
say "wrote $out/META.json"
if have validate_pgxn_meta; then
    ( cd "$out" && validate_pgxn_meta )
    say "ok   validate_pgxn_meta"
else
    say "skip validate_pgxn_meta"
fi

step "PGXN archive"
( cd "$worktree" && ./scripts/pgxn-meta.py --tag "$tag" --package "$out/$ext-$version.zip" )
unzip -Z1 "$out/$ext-$version.zip" | awk -F/ '{print $1}' | sort -u > "$out/top-level.txt"
[ "$(wc -l < "$out/top-level.txt")" -eq 1 ] || { echo 'release: archive does not have exactly one top-level directory' >&2; exit 1; }
[ "$(cat "$out/top-level.txt")" = "$ext-$version" ] || { echo 'release: archive top-level directory is not the expected name' >&2; exit 1; }
unzip -q "$out/$ext-$version.zip" -d "$tmp/archive"
say "archive: $out/$ext-$version.zip"
sha256sum "$out/$ext-$version.zip" | tee "$out/SHA256SUMS"

step "archive scans"
"$worktree/scripts/check-public-release.sh" --require-names --archive "$tmp/archive/$ext-$version"
if have gitleaks; then
    ( cd "$tmp/archive/$ext-$version" && gitleaks detect --source . --no-git "${gl_conf[@]}" --redact --no-banner )
    say "ok   gitleaks archive"
fi
if have_detect; then
    ( cd "$tmp/archive/$ext-$version" && python3 -m detect_secrets scan --all-files > "$out/detect-secrets-archive.json" )
    say "ok   detect-secrets archive: $out/detect-secrets-archive.json"
fi

step "archive executable bits"
python3 - "$clone" "$fresh" "$out/$ext-$version.zip" "$ext-$version" <<'PY'
import subprocess, sys, zipfile
clone, commit, archive, prefix = sys.argv[1:]
tree = subprocess.run(["git", "-C", clone, "ls-tree", "-r", commit], check=True,
                      capture_output=True, text=True).stdout.splitlines()
wanted = {}
for line in tree:
    meta, path = line.split("\t", 1)
    mode = meta.split()[0]
    wanted[path] = mode
missing = []
with zipfile.ZipFile(archive) as z:
    infos = {name[len(prefix) + 1:]: info for name, info in
             ((name, z.getinfo(name)) for name in z.namelist()) if name.startswith(prefix + "/")}
    for path, mode in wanted.items():
        if mode == "100755":
            info = infos.get(path)
            if info is None:
                missing.append(f"{path} missing from archive")
            elif (info.external_attr >> 16) & 0o111 == 0:
                missing.append(f"{path} is {oct((info.external_attr >> 16) & 0o777)} in archive, expected executable")
if missing:
    for item in missing:
        print(f"release: archive mode: {item}", file=sys.stderr)
    raise SystemExit(1)
print(f"ok   archive executable bits ({sum(1 for m in wanted.values() if m == '100755')} executable paths)")
PY

step "PGXN documentation list"
# What the PGXN page will list: every markup file in the archive outside no_index. A test, CI or
# generated file there, a missing first-line title, or a left-out file still in the zip fails.
if ! ( cd "$worktree" && ./scripts/pgxn-meta.py --docs "$out/$ext-$version.zip" ) > "$out/pgxn-docs.txt"; then
    cat "$out/pgxn-docs.txt"
    echo 'release: the PGXN documentation list has problems (see above)' >&2
    exit 1
fi
cat "$out/pgxn-docs.txt"

step "artifacts"
say "fresh commit: $fresh"
say "tree:         $fresh_tree"
say "tag:          $tag (temporary clone only)"
say "archive:      $out/$ext-$version.zip"
say "META:         $out/META.json"
say "scans:        $out/"
say ""
keep=1
say "Artifacts kept at: $tmp"
say "Publishing is manual. Follow docs/release.md and run each command yourself."
