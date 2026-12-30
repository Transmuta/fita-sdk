#!/usr/bin/env python3
"""Every published version says what changed, in the language's CHANGELOG.md (Keep a Changelog: `## [0.2.0] -
2026-12-23`, or pub.dev's `## 0.2.0`). The gate refuses a tag whose version has no entry there, and holds the
promise in docs/versioning.md:

  - a version that may break (a major bump, or a minor bump while in 0.x) has a `### Breaking` section, which
    lists what breaks and how to move, or says "None." on purpose;
  - a patch has no `### Breaking` section: a patch never changes what an app relies on.

`## [Unreleased]` is where the next version is written; the bump gives it its number and date.

    scripts/publish/changelog.py js 0.3.0      # fails if the entry is missing or breaks the promise
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]

# one file per line of packages that go out together; pub.dev shows each package's own
FILES = {
    "js": ["js/CHANGELOG.md"],
    "react-native": ["js/packages/react-native/CHANGELOG.md"],
    "python": ["python/CHANGELOG.md"],
    "ruby": ["ruby/CHANGELOG.md"],
    "elixir": ["elixir/CHANGELOG.md"],
    "dotnet": ["dotnet/CHANGELOG.md"],
    "java": ["java/CHANGELOG.md"],
    "android": ["android/CHANGELOG.md"],
    "flutter": ["flutter/fita_sh/CHANGELOG.md", "flutter/fita_sh_logging/CHANGELOG.md", "flutter/fita_sh_replay/CHANGELOG.md"],
    "php": ["php/CHANGELOG.md"],
    "go": ["go/CHANGELOG.md"],
    "swift": ["swift/CHANGELOG.md"],
}

HEADING = re.compile(r"^## \[?(\d+\.\d+\.\d+|Unreleased)\]?.*$", re.M)
BREAKING = re.compile(r"^### Breaking\b", re.M)


def entries(text):
    """[(version, body)], newest first, as written."""
    found = list(HEADING.finditer(text))
    return [(m.group(1), text[m.end():(found[i + 1].start() if i + 1 < len(found) else len(text))]) for i, m in enumerate(found)]


def may_break(version, previous):
    major, minor, _ = map(int, version.split("."))
    p_major, p_minor, _ = map(int, previous.split("."))
    return major != p_major or (major == 0 and minor != p_minor)


def check_file(path, version):
    listed = [(v, body) for v, body in entries(path.read_text(encoding="utf-8")) if v != "Unreleased"]
    versions = [v for v, _ in listed]
    if version not in versions:
        raise SystemExit(f"{path.name} ({path.parent.name}): no entry for {version}. Write what changed under `## [{version}] - <date>`.")
    i = versions.index(version)
    body = listed[i][1]
    if not re.search(r"\S", body):
        raise SystemExit(f"{path.name} ({path.parent.name}): the entry for {version} is empty.")
    previous = versions[i + 1] if i + 1 < len(versions) else None
    if previous and may_break(version, previous) and not BREAKING.search(body):
        raise SystemExit(
            f"{path.name} ({path.parent.name}): {previous} -> {version} may break apps, and the entry has no `### Breaking` section. "
            "List what breaks and how to move, or write `- None.` under it.")
    if previous and not may_break(version, previous) and BREAKING.search(body):
        raise SystemExit(f"{path.name} ({path.parent.name}): {version} is a patch, and a patch never breaks (docs/versioning.md). Make it a minor version.")


def check(language, version, root=ROOT):
    """The version, or SystemExit with what is wrong."""
    if language not in FILES:
        raise SystemExit(f"unknown language: {language} (the ones here: {', '.join(FILES)})")
    for file in FILES[language]:
        path = pathlib.Path(root) / file
        if not path.exists():
            raise SystemExit(f"{file} does not exist: every published line keeps a CHANGELOG.md.")
        check_file(path, version)
    return version


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    print(check(*sys.argv[1:]))
