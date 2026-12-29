# vendored from the internal harness/check-vendored-hashes.sh; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@9288734
# vendored-sha256: f6e66f2d1d5960be3e89fc0e26467cfa0fdfeef4fc4aef81a6c496730de7f47f
# check-vendored-hashes.sh: every vendored harness file in this repository must match the sha256 in
# its own header. The canonical lives in the private internal harness, which this repository's public CI
# cannot reach, so this is the in-repo half of the sync: a hand edit to a vendored file turns this red
# at once. The internal harness's own check catches the other half, a canonical change a repo has not adopted.
# No shebang: this file is vendored and run with `bash`.
set -uo pipefail
cd "$(dirname "$0")/.."

bad=""
for f in scripts/order-rules.sh scripts/check-ci-parity.sh scripts/check-vendored-hashes.sh scripts/docker-guard.sh \
         scripts/release.sh scripts/pgxn-meta.py scripts/check-internal-refs.sh scripts/check-public-release.sh scripts/release-folder.sh \
         scripts/family-section.py scripts/family.toml .forgejo/private-names.txt; do
    [ -e "$f" ] || continue
    declared=$(sed -n 's/^# vendored-sha256: //p' "$f" | head -1)
    if [ -z "$declared" ]; then bad="$bad $f(no hash in header)"; continue; fi
    body=$(mktemp)
    sed '1,/^# vendored-sha256:/d' "$f" > "$body"
    got=$(sha256sum "$body" | cut -d' ' -f1)
    rm -f "$body"
    [ "$declared" = "$got" ] || bad="$bad $f(declared ${declared%${declared#????????????}}, computed ${got%${got#????????????}})"
done
if [ -z "$bad" ]; then
    echo "  ok    every vendored harness file matches its header hash"
else
    echo "  FAIL  a vendored harness file does not match its header hash:$bad"
    echo "        re-vendor from the internal harness/scripts/vendor-harness.sh; do not edit the copy"
    exit 1
fi
