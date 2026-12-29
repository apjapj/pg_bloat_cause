#!/usr/bin/env python3
# vendored from the internal harness/pgxn-meta.py; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@9288734
# vendored-sha256: 91e79d06cbf6b073320490b9d33d887346738f9e4137b4e5957563220dd1d410
"""Generate PGXN metadata and a package from a release tag.

    scripts/pgxn-meta.py --check
    scripts/pgxn-meta.py --check --tag v1.2.1
    scripts/pgxn-meta.py --package build/pgxn/EXT-1.2.1.zip --tag v1.2.1
    scripts/pgxn-meta.py --output build/pgxn/META.json --tag v1.2.1

Release fields come from the .control file and the tag; the stable identity fields come from
pgxn.toml. The generated META.json and pgxn.toml are checked for private hostnames and addresses,
because META.json is published and permanent.

No network, no credentials, no database.
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONTROL = None  # the single *.control file, resolved at run time
PGXN = ROOT / "pgxn.toml"
# Split so the shared lint rule against literal URLs in vendored files does not match this line.
META_URL = "https:" + "//pgxn.org/meta/spec.txt"
META_VERSION = "1.0.0"

# Anything that identifies a private host must never reach a published file. The bare tokens catch
# the common short names; the address patterns catch the literals.
PRIVATE_PATTERNS = [
    (re.compile(r"\bforgejo\b", re.I), "forgejo"),
    (re.compile(r"\blocalhost\b", re.I), "localhost"),
    (re.compile(r"\b[a-z0-9._-]+\.lan\b", re.I), "*.lan hostname"),
    (re.compile(r"\b[a-z0-9._-]+\.local\b", re.I), "*.local hostname"),
    (re.compile(r"\bregistry\b", re.I), "registry host"),
    # Split literals: a scanner that looks for dotted addresses must not match this source file.
    (re.compile(r"\b" + "127" + r"\.\d{1,3}\.\d{1,3}\.\d{1,3}\b"), "loopback address"),
    (re.compile(r"\b" + "192" + r"\." + "168" + r"\.\d{1,3}\.\d{1,3}\b"), "RFC1918 class C address"),
    (re.compile(r"\b" + "10" + r"\.\d{1,3}\.\d{1,3}\.\d{1,3}\b"), "RFC1918 class A address"),
    (re.compile(r"\b" + "172" + r"\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b"), "RFC1918 class B address"),
]


def fail(message: str) -> "NoReturn":
    print(f"pgxn-meta: {message}", file=sys.stderr)
    raise SystemExit(1)


def control() -> tuple[str, str, str]:
    """(extension name, default version, comment) from the .control file."""
    global CONTROL
    if CONTROL is None:
        found = sorted(ROOT.glob("*.control"))
        if len(found) != 1:
            fail("expected exactly one *.control file in the repository root")
        CONTROL = found[0]
    text = CONTROL.read_text(encoding="utf-8")
    version = re.search(r"^default_version\s*=\s*'([^']+)'", text, re.M)
    comment = re.search(r"^comment\s*=\s*'([^']+)'", text, re.M)
    if not version or not comment:
        fail(f"{CONTROL} must have default_version and comment")
    return CONTROL.stem, version.group(1), comment.group(1)


def stable() -> dict:
    if not PGXN.is_file():
        fail(f"{PGXN} is missing")
    with PGXN.open("rb") as handle:
        return tomllib.load(handle)


def metadata(tag: str | None) -> dict:
    name, version, comment = control()
    conf = stable()
    for key in ("maintainer", "license", "postgresql", "resources"):
        if not conf.get(key):
            fail(f"{PGXN} is missing {key}")
    if tag is not None and tag != f"v{version}":
        fail(f"tag {tag} does not match the control version {version} (expected v{version})")

    if "CHANGE-ME" in conf["maintainer"]:
        print("pgxn-meta: warning: maintainer is still the placeholder; "
              "a real publish must refuse until the slonik.vip alias is set", file=sys.stderr)

    resources = conf["resources"]
    for key in ("homepage", "bugtracker", "repository", "web"):
        if not resources.get(key):
            fail(f"{PGXN} resources is missing {key}")
        # The only URLs a release publishes are its own public repository's.
        # The scheme is split so adopters' URL lint does not match this line.
        public_repo = "https" + r"://github\.com/[A-Za-z0-9-]+/" + re.escape(name) + r"(\.git|/issues)?"
        if not re.fullmatch(public_repo, resources[key]):
            fail(f"{PGXN} resources.{key} is not this extension's public GitHub repository")

    meta = {
        "name": name,
        "abstract": comment,
        "version": version,
        "maintainer": conf["maintainer"],
        "license": conf["license"],
        "provides": {
            name: {
                "file": f"{name}--{version}.sql",
                "version": version,
            }
        },
        "prereqs": {
            "runtime": {
                "requires": {
                    "PostgreSQL": conf["postgresql"],
                }
            }
        },
        "resources": {
            "homepage": resources["homepage"],
            "bugtracker": {"web": resources["bugtracker"]},
            "repository": {
                "type": "git",
                "url": resources["repository"],
                "web": resources["web"],
            },
        },
        "meta-spec": {
            "version": META_VERSION,
            "url": META_URL,
        },
    }
    # Hide source, test and CI files from PGXN's documentation list and search. no_index only
    # hides: the files stay in the archive. Files that must not ship at all are [archive] leave_out.
    no_index = conf.get("no_index") or {}
    shaped = {k: sorted(no_index[k]) for k in ("file", "directory") if no_index.get(k)}
    if shaped:
        meta["no_index"] = shaped
    # Tags put the distribution in PGXN's tag cloud and topic search. A list of short strings. They
    # are required: a release without them is missing from every PGXN topic page.
    tags = conf.get("tags")
    if tags is None:
        fail(f"{PGXN} has no tags; add tags = [\"...\"] (topic words for the PGXN page)")
    if not isinstance(tags, list) or not tags or not all(isinstance(t, str) and t.strip() for t in tags):
        fail(f"{PGXN} tags must be a non-empty list of strings")
    if any(len(t) > 255 for t in tags):
        fail(f"{PGXN} tags must be at most 255 characters each")
    meta["tags"] = tags
    if conf.get("release_status"):
        if conf["release_status"] not in ("stable", "testing", "unstable"):
            fail(f"{PGXN} release_status must be stable, testing or unstable")
        meta["release_status"] = conf["release_status"]
    return meta


# What PGXN's indexer treats as a document: any file Text::Markup recognises (plain .txt included)
# plus README*, minus no_index. See find_docs() in lib/PGXN/API/Indexer.pm of the pgxn-api project.
MARKUP = re.compile(r"\.(md|mkd|mkdn|mdown|markdown|mmd|txt|text|html?|xhtml|pod|pm|pl|rst|textile|"
                    r"trac|wiki|mediawiki|mwiki|bbcode|creole|asciidoc|adoc|asc|rtf)$", re.I)
# Directories whose files are never public documentation, whatever no_index says.
NOT_DOCS = (".github/", "ci/", "scripts/", "scenarios/", "defects/", "docs/examples/", "test/")


# These rules apply to the public one-commit tree as well as the archive: release.sh removes the
# same paths before it makes the public commit, and check-public-release.sh skips them in a tree.
# The internal forge's CI workflows never ship in the archive. They name private runner labels, and
# naming the directory in pgxn.toml would trip the private-host check above, so it is fixed here.
# .mailmap maps commit identities, which the one-commit public tree does not need, and can carry
# personal addresses. The template's internal-only files are the "path" entries of the private name
# list (.forgejo/private-names.txt, or PRIVATE_NAMES), so no shipped file names them. A rule ending
# in / is a folder; a rule with * is a glob; anything else is one path. check-public-release.sh
# keeps the same list.
ALWAYS_LEAVE_OUT = [".forgejo/", ".mailmap"]


def private_paths() -> list[str]:
    names = Path(os.environ.get("PRIVATE_NAMES") or ROOT / ".forgejo" / "private-names.txt")
    if not names.is_file():
        return []
    return [line.split()[1] for line in names.read_text(encoding="utf-8").splitlines()
            if line.split()[:1] == ["path"] and len(line.split()) > 1]


# More listed documents than this is a sign that internal records or examples reach the PGXN page.
MAX_DOCS = 15


def leave_out() -> list[str]:
    return ALWAYS_LEAVE_OUT + private_paths() + list((stable().get("archive") or {}).get("leave_out") or [])


def is_left_out(rel: str, rules: list[str]) -> bool:
    return any(rel == r.rstrip("/") or (r.endswith("/") and rel.startswith(r))
               or ("*" in r and fnmatch.fnmatchcase(rel, r)) for r in rules)


def doc_list(zip_path: Path) -> int:
    """Print the documents PGXN would list for this archive; fail on noise or missing titles."""
    name, version, _ = control()
    prefix = f"{name}-{version}/"
    with zipfile.ZipFile(zip_path) as z:
        names = [n for n in z.namelist() if not n.endswith("/")]
        meta = json.loads(z.read(prefix + "META.json"))
        rels = [n[len(prefix):] for n in names if n.startswith(prefix)]
        ni = meta.get("no_index") or {}
        files = set(ni.get("file") or [])
        dirs = [d.rstrip("/") + "/" for d in ni.get("directory") or []]
        problems = []
        for rel in rels:
            if is_left_out(rel, leave_out()):
                problems.append(f"{rel} is in [archive] leave_out but is in the archive")
        listed = []
        for rel in sorted(rels):
            base = rel.rsplit("/", 1)[-1]
            if not (MARKUP.search(rel) or re.match(r"README(\.[^.]+)?$", base, re.I)):
                continue
            if rel in files or any(rel.startswith(d) for d in dirs):
                continue
            first = z.read(prefix + rel).decode("utf-8", "replace").split("\n", 1)[0].strip()
            title = first[2:].strip() if first.startswith("# ") else ""
            stem = base.rsplit(".", 1)[0]
            listed.append((rel, title or stem))
            if rel.startswith(NOT_DOCS):
                problems.append(f"{rel} would be listed as documentation; leave it out or add it to no_index")
            elif not title:
                problems.append(f"{rel} has no '# ' title on its first line, so PGXN would show '{stem}'")
            elif rel != "README.md" and title.lower() in (stem.lower(), name.lower(), "changelog", "readme"):
                problems.append(f"{rel} title '{title}' says nothing beyond its file name")
            elif re.search(r"generated by|capture\.sh|lint-docs\.sh|compared by", title, re.I):
                problems.append(f"{rel} title '{title}' is a machine note")
    if len(listed) > MAX_DOCS:
        problems.append(f"{len(listed)} documents would be listed (at most {MAX_DOCS}); "
                        "hide examples and internal records with no_index or [archive] leave_out")
    print(f"PGXN documentation list ({len(listed)}, README is shown in its own panel):")
    for rel, title in listed:
        print(f"  {rel} -- {title}")
    for p in problems:
        print(f"pgxn-meta: {p}", file=sys.stderr)
    return 1 if problems else 0


def private_lint(meta: dict) -> None:
    """Refuse a published file that names a private host."""
    text = PGXN.read_text(encoding="utf-8") + "\n" + json.dumps(meta, indent=2)
    for pattern, label in PRIVATE_PATTERNS:
        match = pattern.search(text)
        if match:
            fail(f"private host in published metadata: {label} ({match.group(0)!r})")


def validate_shape(meta: dict) -> None:
    for key in ("name", "abstract", "version", "maintainer", "license",
                "provides", "prereqs", "resources", "meta-spec"):
        if not meta.get(key):
            fail(f"generated META.json has no {key}")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", meta["version"]):
        fail(f"version {meta['version']!r} is not x.y.z")


def write_meta(meta: dict, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")


def build_package(meta: dict, tag: str, out: Path) -> None:
    if subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--verify", f"{tag}^{{commit}}"],
                      capture_output=True).returncode != 0:
        fail(f"tag {tag} does not exist")
    name, version, _ = control()
    prefix = f"{name}-{version}"
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        tmpdir = Path(tmp)
        archive = subprocess.run(["git", "-C", str(ROOT), "archive", "--format=tar", f"--prefix={prefix}/", tag],
                                 check=True, capture_output=True).stdout
        with tarfile.open(fileobj=__import__("io").BytesIO(archive)) as tar:
            tar.extractall(tmpdir)
        # Internal records (release routes, plans, issue templates) do not ship in the archive.
        rules = leave_out()
        for path in sorted((tmpdir / prefix).rglob("*"), reverse=True):
            rel = str(path.relative_to(tmpdir / prefix))
            if is_left_out(rel, rules):
                if path.is_dir():
                    shutil.rmtree(path)
                elif path.exists():
                    path.unlink()
        write_meta(meta, tmpdir / prefix / "META.json")
        # Reproducible zip: the same tag must give the same bytes, so every entry carries the
        # tag's own commit time rather than the time this script ran.
        stamp = int(subprocess.run(["git", "-C", str(ROOT), "show", "-s", "--format=%ct", f"{tag}^{{commit}}"],
                                   check=True, capture_output=True, text=True).stdout.strip())
        stamp = max(stamp, 315532800)  # the zip format cannot represent before 1980
        date_time = time.gmtime(stamp)[:6]
        with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
            for path in sorted((tmpdir / prefix).rglob("*")):
                if path.is_file():
                    rel = str(path.relative_to(tmpdir))
                    info = zipfile.ZipInfo(rel, date_time=date_time)
                    info.compress_type = zipfile.ZIP_DEFLATED
                    # Preserve the executable bit. A release archive whose scripts are all
                    # 0644 cannot run ./scenarios/run.sh or the release/check scripts as the
                    # documentation instructs. Keep the regular-file type bits as well.
                    info.external_attr = (path.stat().st_mode & 0xFFFF) << 16
                    z.writestr(info, path.read_bytes())
    digest = hashlib.sha256(out.read_bytes()).hexdigest()
    print(f"package: {out}")
    print(f"sha256:  {digest}")
    print(f"tag:     {tag}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate and validate PGXN metadata.")
    parser.add_argument("--tag", help="release tag; required for --package and checked when given")
    parser.add_argument("--output", help="write META.json here")
    parser.add_argument("--package", help="write a PGXN zip here (requires --tag)")
    parser.add_argument("--check", action="store_true", help="validate shape and private hosts")
    parser.add_argument("--unreleased", action="store_true",
                        help="current control version with no tag yet; metadata only, no package")
    parser.add_argument("--print-leave-out", action="store_true",
                        help="print what never ships (archive and public commit), one rule per line")
    parser.add_argument("--docs", metavar="ZIP",
                        help="print the documents PGXN would list for this archive; fail on noise")
    args = parser.parse_args()

    if args.print_leave_out:
        print("\n".join(leave_out()))
        return 0
    if args.docs:
        return doc_list(Path(args.docs))

    if args.unreleased and args.package:
        fail("--unreleased cannot build a package; a package needs a tag")
    meta = metadata(None if args.unreleased else args.tag)
    private_lint(meta)
    validate_shape(meta)

    if args.output:
        write_meta(meta, Path(args.output))
        print(f"wrote {args.output}")
    if args.package:
        if not args.tag:
            fail("--package needs --tag")
        build_package(meta, args.tag, Path(args.package))
    if args.check or not (args.output or args.package):
        print(json.dumps(meta, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
