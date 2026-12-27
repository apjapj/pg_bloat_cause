# Release route

This is the repeatable release procedure for this repository. The
script prepares and proves the artifacts; **the maintainer runs every publishing command**. The script has no
credential, no push, no upload, and no code path that publishes.

Run it from a clean checkout of the release base.

## Principles

- Dry-run is the default. `scripts/release.sh` with no arguments changes nothing.
- `--prepare` writes only inside a fresh temporary directory. It builds a one-commit public tree,
  a temporary local tag, the PGXN archive, and the scan output.
- The script never creates a tag in the working repository, pushes anywhere, creates a release, or
  uploads to PGXN.
- Publishing is manual.
- A PGXN version can never be re-uploaded. Treat the archive as final before the upload.
- Record the public tree SHA, not only the commit SHA.

## Prerequisites

- `git`, `python3`, `unzip`
- `gitleaks`
- `detect-secrets` (Python module or command)
- `validate_pgxn_meta` from `PGXN::Meta::Validator`
- the PGXN client for post-release tests
- PostgreSQL 14 through 19 test images or servers for the archive matrix

Missing scanners produce a warning, not a silent pass. Install them before a real release.

## Checklist

### 1. Freeze and verify

- [ ] `main` is the intended release commit and its CI is green.
- [ ] `*.control` has the release version.
- [ ] `CHANGELOG.md` has the matching heading.
- [ ] The version does not already exist on PGXN.
- [ ] The tag does not already exist on the public remotes.
- [ ] The working tree is clean.
- [ ] `git config user.email` is the maintainer address in `pgxn.toml`; `--prepare` refuses any other.

### 2. Dry run

```bash
./scripts/release.sh
```

Read the plan. It must name the same tree that main currently has and must show the scans and the
archive step. Nothing is written.

### 3. Prepare locally

```bash
./scripts/release.sh --prepare
```

The temporary directory holds:

- a fresh public commit with no parent;
- a local throwaway tag for packaging;
- `META.json` and the PGXN archive;
- gitleaks and detect-secrets output.

The temporary directory is kept on success and printed at the end. Remove it yourself after copying
the artifacts. On failure the script removes its temporary directory.

### 4. Inspect what would become public

- [ ] The fresh commit tree equals the merged main tree.
- [ ] The fresh commit has no parent.
- [ ] The commit message and tag message contain no private or reserved names.
- [ ] `scripts/check-internal-refs.sh` passes on the fresh tree.
- [ ] gitleaks reports no leaks on the tree, the commit, and the archive.
- [ ] detect-secrets reports only reviewed fixtures, if any.
- [ ] The archive has exactly one top-level directory, named `EXT-VERSION`.
- [ ] `validate_pgxn_meta` says `META.json is OK`.
- [ ] The PGXN documentation list (`out/pgxn-docs.txt`) holds only user documentation, each with a
      descriptive first-line title. `pgxn.toml` `[no_index]` hides source, test and CI files;
      `[archive] leave_out` keeps internal records out of the zip. `no_index` only hides: it does not
      remove a file from the archive.
- [ ] `META.json` has the right name, version, maintainer, licence, provides, and public resources.
- [ ] File names, commit messages, and tag messages have been checked with the private-name list.

### 5. Test the archive

- [ ] pgTAP on PostgreSQL 14, 15, 16, 17, 18, and 19.
- [ ] Fresh install of the release version.
- [ ] Upgrade from the previous minor and from the previous release.
- [ ] Uninstall leaves no extension objects behind.
- [ ] The README and INSTALL read correctly for a PGXN user.

### 6. Record the pin

Record:

- merged main commit;
- merged main tree;
- fresh public commit;
- fresh public tree;
- archive SHA-256;
- PGXN version.

The public tree SHA identifies the release independently of commit history.

### 7. Publish (manual, maintainer only)

Follow the numbered commands in the release report. Each step has a read-only check first. Do not
continue if the check differs.

- Release tag on the merged main commit in the development repository.
- Public push of the fresh one-commit branch and its tag.
- Public release text.
- PGXN upload.
- Post-release tests.

### 8. After publish

- [ ] Install from PGXN in clean containers on PG 14 to 19.
- [ ] Install from the public tag.
- [ ] Run the demo and scenarios from the installed archive.
- [ ] Record every problem as a candidate for the next patch release.

Post-release test, one clean container per major version. The 19 entry uses the `19.0` image tag
with apt major `19`. Use current minor-version images: an old local `postgres:N` image plus a newer
`postgresql-server-dev-N` from apt fails with undefined symbols in `plpgsql.so`.

```bash
EXT=pg_bloat_cause
VERSION=0.7.1
TAG=v0.7.1
for SPEC in 14:14 15:15 16:16 17:17 18:18 19.0:19; do
    IMAGE_TAG=${SPEC%%:*}
    MAJOR=${SPEC##*:}
    NAME="pg-test-${EXT}-post-${MAJOR}"
    docker pull -q "postgres:${IMAGE_TAG}"
    docker run -d --name "$NAME" -e POSTGRES_PASSWORD=test "postgres:${IMAGE_TAG}"
    until docker exec "$NAME" pg_isready -q -U postgres; do sleep 1; done
    docker exec "$NAME" sh -c \
        'apt-get update -q && apt-get install -y -q make python3-pip postgresql-server-dev-'"$MAJOR"
    docker exec "$NAME" pip3 install -q --break-system-packages pgxnclient
    docker exec "$NAME" pgxn install "${EXT}=${VERSION}" --yes --nosudo
    docker exec "$NAME" psql -U postgres -c "CREATE EXTENSION ${EXT};"
    docker exec "$NAME" psql -U postgres -Atc "SELECT extversion FROM pg_extension WHERE extname = '${EXT}';"
    docker exec "$NAME" psql -U postgres -c 'SELECT * FROM bloat_cause_text();'
    docker exec "$NAME" psql -U postgres -c "DROP EXTENSION ${EXT};"
    docker rm -f -v "$NAME"
done
```

Then repeat from the public tag:

```bash
git clone --branch "$TAG" https://github.com/apjapj/pg_bloat_cause.git
cd pg_bloat_cause
sudo make install
psql -c 'CREATE EXTENSION pg_bloat_cause;'
```

Record every failure with the major version, the command, and the first error line. Those are
candidates for the next patch release.

## What the script does not do

It does not:

- create a tag in the working repository;
- push to any remote;
- create a release;
- upload to PGXN;
- read a token, password, or credential;
- merge, approve, review, or comment on a pull request.

The only write path is `--prepare`, and it is confined to a temporary directory.
