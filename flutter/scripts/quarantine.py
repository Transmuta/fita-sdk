#!/usr/bin/env python3
"""The quarantine: no pub.dev package that the packages here use (not even for tests, nor the ones Flutter itself
pins) and no Flutter published less than 7 days ago. Reads the pubspec.lock files after `flutter pub get` and asks
pub.dev for the date of each version.

    scripts/quarantine.py fita_sh/pubspec.lock fita_sh_logging/pubspec.lock fita_sh_replay/pubspec.lock e2e/pubspec.lock
"""
import datetime
import json
import re
import sys
import urllib.request

DAYS = 7
now = datetime.datetime.now(datetime.timezone.utc)
failures = []
seen = {}


def published(name):
    if name not in seen:
        with urllib.request.urlopen(f"https://pub.dev/api/packages/{name}", timeout=30) as r:
            data = json.load(r)
        seen[name] = {v["version"]: v["published"] for v in data["versions"]}
    return seen[name]


for lock in sys.argv[1:]:
    text = open(lock, encoding="utf-8").read()
    # each package in the lock: name, source and version (the format is simple YAML, no library needed)
    for name, body in re.findall(r"^  ([a-z0-9_]+):\n((?:    .*\n)+)", text, re.M):
        if 'source: hosted' not in body:
            continue
        version = re.search(r'version: "([^"]+)"', body).group(1)
        when = published(name).get(version)
        if when is None:
            failures.append(f"{lock}: {name} {version} is not on pub.dev")
            continue
        age = now - datetime.datetime.fromisoformat(when.replace("Z", "+00:00"))
        if age < datetime.timedelta(days=DAYS):
            failures.append(f"{lock}: {name} {version} is {age.days} days old (the minimum is {DAYS})")

# the Flutter in .tool-versions
version = open(".tool-versions", encoding="utf-8").read().split()[1].removesuffix("-stable")
with urllib.request.urlopen("https://storage.googleapis.com/flutter_infra_release/releases/releases_linux.json", timeout=30) as r:
    versions = {v["version"]: v["release_date"] for v in json.load(r)["releases"] if v["channel"] == "stable"}
when = versions.get(version)
if when is None:
    failures.append(f"Flutter {version} is not a stable version")
elif now - datetime.datetime.fromisoformat(when.replace("Z", "+00:00")) < datetime.timedelta(days=DAYS):
    failures.append(f"Flutter {version} is less than {DAYS} days old")

if failures:
    print("\n".join(failures))
    sys.exit(1)
print(f"the quarantine passed: {len(seen)} pub.dev packages and Flutter {version}")
