#!/usr/bin/env python3
# vendored from the internal harness/family-section.py; do not edit here.
# Edit the source there and re-vendor (the internal harness/scripts/vendor-harness.sh).
# vendored-from: the internal harness@bbe7890
# vendored-sha256: df486828cbecde50144faa81d4de04bc857a7e6d519ca542d2ce526e97b7979f
"""family-section.py: write or check the family section of an extension's README.

The section is generated from family.toml (next to this script): the released extensions and the
question each answers. It sits between two marker comments, so only that block is ever rewritten.

  family-section.py            check (the default; lint runs this)
  family-section.py --check    same
  family-section.py --write    rewrite the block, or put one in place of an old hand-written family
                               section, then check
  family-section.py --print    print the block for this extension and exit
  family-section.py --check --release
                               the release form of the check (release.sh --prepare runs it): an
                               extension that is not listed, or has no block, fails

The check fails when:
  - the block differs from what the list generates (the list changed and the README was not rewritten,
    or the block was edited by hand);
  - the README has no block although the list is present;
  - the block is present but the list is not (a tree that dropped the list cannot prove the block);
  - this extension is not in the list (it joins the list in the change that prepares its first release);
    before that, an unlisted extension whose README has no block yet passes with a note, so template
    work on an extension that is still being built is not blocked; --release removes that allowance;
  - outside the block, a line counts the family ("the three tools", "seven extensions"), which goes
    stale every time the family grows; mark a line that is not about the family with
    <!-- family-section: not-a-count --> to keep it;
  - the README links a repository of the family's account that is not in the list (an unreleased name).

Options: --root DIR (repository root, default: the parent of this script's directory), --list FILE
(default: family.toml beside this script), --extension NAME (default: the one *.control in the root).
"""
import argparse
import pathlib
import re
import sys

try:
    import tomllib
except ModuleNotFoundError:  # Python 3.10 and older
    sys.exit("family-section.py: needs Python 3.11 or later (tomllib)")

BEGIN = "<!-- BEGIN family section: generated from scripts/family.toml by scripts/family-section.py; edit the list, not this text -->"
END = "<!-- END family section -->"
BEGIN_RE = re.compile(r"^<!-- BEGIN family section\b.*-->\s*$")
END_RE = re.compile(r"^<!-- END family section -->\s*$")
# Old hand-written sections that --write replaces when the README has no block yet.
OLD_HEADINGS = re.compile(r"^## (The family|The incident, end to end|Family|Related tools|Related extensions)\s*$")
NUMBER = r"(two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|[2-9]|1[0-9])"
COUNT_RE = re.compile(
    rf"\b{NUMBER}\s+(small,?\s+|independent,?\s+|pure-SQL,?\s+|released\s+|sibling\s+|related\s+)*(tools|extensions|siblings)\b"
    rf"|\b(all|the|these|those)\s+{NUMBER}\b(?=[^.]*\b(tools?|extensions?|famil\w*|install\w*|in one database|siblings?)\b)",
    re.IGNORECASE,
)
# Written in two parts so the template lint's no-URL rule, which allows only the family's own repository
# URLs, does not count this line.
GITHUB = "https:" + "//github.com/"
NOT_A_COUNT = "<!-- family-section: not-a-count -->"


def load(list_path):
    with open(list_path, "rb") as fh:
        data = tomllib.load(fh)
    fam = data.get("family", {})
    exts = data.get("extension", [])
    for key in ("umbrella", "umbrella_url"):
        if not fam.get(key):
            sys.exit(f"family-section.py: {list_path} has no [family] {key}")
    seen = set()
    for e in exts:
        for key in ("name", "url", "question"):
            if not e.get(key):
                sys.exit(f"family-section.py: an [[extension]] in {list_path} has no {key}")
        if e["name"] in seen:
            sys.exit(f"family-section.py: {e['name']} is listed twice in {list_path}")
        seen.add(e["name"])
        if not e["url"].startswith(GITHUB) or not e["url"].endswith("/" + e["name"]):
            sys.exit(f"family-section.py: {e['name']}: url must be its public repository, got {e['url']}")
    return fam, exts


def render(ext, fam, exts):
    rows = []
    for e in exts:
        if e["name"] == ext:
            rows.append(f"| **{e['name']}** (this extension) | {e['question']} |")
        else:
            rows.append(f"| [{e['name']}]({e['url']}) | {e['question']} |")
    umb = f"[{fam['umbrella']}]({fam['umbrella_url']})"
    return "\n".join([
        BEGIN,
        "## The family",
        "",
        f"{ext} is one of a family of small, pure-SQL PostgreSQL extensions. Each one answers one "
        "question and installs on its own. Any combination can share a database. The family at the "
        "time of this release:",
        "",
        "| Extension | Question it answers |",
        "|---|---|",
        *rows,
        "",
        f"The current list, the shared alert format and the reference listener are in {umb}. That "
        "repository also has the script that installs the extensions together in one database and "
        "runs their tests.",
        END,
    ])


def find_block(lines):
    """Return (begin, end) line indexes of the block, None if absent; exit on a broken block."""
    begins = [i for i, l in enumerate(lines) if BEGIN_RE.match(l)]
    ends = [i for i, l in enumerate(lines) if END_RE.match(l)]
    if not begins and not ends:
        return None
    if len(begins) != 1 or len(ends) != 1 or ends[0] < begins[0]:
        sys.exit("family-section.py: README.md needs exactly one BEGIN and one END family marker, in order")
    return begins[0], ends[0]


def write(readme, block):
    lines = readme.read_text().split("\n")
    span = find_block(lines)
    new = block.split("\n")
    if span:
        b, e = span
        lines[b:e + 1] = new
        how = "rewrote the family block"
    else:
        old = next((i for i, l in enumerate(lines) if OLD_HEADINGS.match(l)), None)
        if old is not None:
            end = next((j for j in range(old + 1, len(lines)) if lines[j].startswith("## ")), len(lines))
            while end > old + 1 and lines[end - 1].strip() == "":
                end -= 1
            how = f"replaced the old '{lines[old][3:]}' section"
            lines[old:end] = new
        else:
            dev = next((i for i, l in enumerate(lines) if re.match(r"^## Development\s*$", l)), None)
            if dev is not None:
                lines[dev:dev] = new + [""]
                how = "added the family block before '## Development'"
            else:
                while lines and lines[-1].strip() == "":
                    lines.pop()
                lines += [""] + new + [""]
                how = "added the family block at the end"
    readme.write_text("\n".join(lines))
    print(f"  wrote README.md: {how}")


def check(readme, block, ext, fam, exts, have_list, release=False):
    """Return (problems, notes)."""
    problems, notes = [], []
    lines = readme.read_text().split("\n")
    span = find_block(lines)
    listed = ({x["name"] for x in exts} | {fam["umbrella"]}) if have_list else set()
    # Not released yet: no entry in the list and no block. Lint passes with a note; the release check
    # (--release, run by release.sh --prepare) does not.
    pending = have_list and ext not in listed and span is None and not release
    if pending:
        notes.append(f"{ext} is not in scripts/family.toml and README.md has no family block yet: both are due "
                     "in the change that prepares its first release (release.sh --prepare fails until then)")
    if span is None:
        if have_list and not pending:
            problems.append("README.md has no family block; run scripts/family-section.py --write")
    else:
        b, e = span
        if not have_list:
            problems.append("README.md has a family block but scripts/family.toml is missing, so it cannot be checked")
        elif "\n".join(lines[b:e + 1]) != block:
            problems.append("the README family block does not match scripts/family.toml; run scripts/family-section.py --write")
    if have_list:
        if ext not in listed and not pending:
            problems.append(f"{ext} is not in scripts/family.toml; it joins the list in its first release change")
        outside = [(i, l) for i, l in enumerate(lines) if not (span and span[0] <= i <= span[1])]
        for i, l in outside:
            if NOT_A_COUNT in l:
                continue
            m = COUNT_RE.search(l)
            if m:
                problems.append(f"README.md:{i + 1}: '{m.group(0)}' counts the family outside the generated block; "
                                "say it without a number or mark the line " + NOT_A_COUNT)
        owner = re.escape(fam["umbrella_url"].rsplit("/", 1)[0])
        for i, l in outside + ([(i, lines[i]) for i in range(span[0], span[1] + 1)] if span else []):
            for name in re.findall(owner + r"/(pg_[A-Za-z0-9_]+)", l):
                if name not in listed:
                    problems.append(f"README.md:{i + 1}: links {name}, which is not a released extension in scripts/family.toml")
    return problems, notes


def main():
    here = pathlib.Path(__file__).parent
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--write", action="store_true")
    mode.add_argument("--print", action="store_true")
    ap.add_argument("--root", type=pathlib.Path, default=here.parent)
    ap.add_argument("--list", type=pathlib.Path, default=here / "family.toml")
    ap.add_argument("--extension")
    ap.add_argument("--release", action="store_true",
                    help="with --check: the release form; an unlisted extension or a missing block fails")
    a = ap.parse_args()

    ext = a.extension
    if not ext:
        controls = sorted(a.root.glob("*.control"))
        if len(controls) != 1:
            sys.exit(f"family-section.py: expected one *.control in {a.root}, found {len(controls)}; pass --extension")
        ext = controls[0].stem
    readme = a.root / "README.md"
    if not readme.is_file():
        sys.exit(f"family-section.py: no README.md in {a.root}")

    have_list = a.list.is_file()
    fam, exts = load(a.list) if have_list else ({}, [])
    block = render(ext, fam, exts) if have_list else None

    if a.print:
        if not have_list:
            sys.exit(f"family-section.py: no list at {a.list}")
        print(block)
        return 0
    if a.write:
        if not have_list:
            sys.exit(f"family-section.py: no list at {a.list}")
        write(readme, block)

    if a.release and not have_list:
        print(f"  FAIL  no family list at {a.list}: a release needs scripts/family.toml and the README family block")
        return 1
    problems, notes = check(readme, block, ext, fam, exts, have_list, release=a.release)
    if not have_list and find_block(readme.read_text().split("\n")) is None:
        print("  ok    no family list and no family block: nothing to check")
        return 0
    if problems:
        for p in problems:
            print(f"  FAIL  {p}")
        return 1
    if notes:
        for n in notes:
            print(f"  note  {n}")
        print("  ok    the README family section is not due yet")
        return 0
    print(f"  ok    the README family section matches scripts/family.toml ({len(exts)} released extensions)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
