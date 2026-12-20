#!/usr/bin/env bash
# The quarantine: no dependency (not even test or transitive ones) published less than 7 days ago. It checks
# each package in the packages.lock.json files by the date nuget.org keeps. The locked restore
# (RestoreLockedMode) only downloads what is in the lock files, so checking what is in them is enough.
#
#   scripts/quarantine.sh                      # every packages.lock.json git knows about
#   scripts/quarantine.sh src/FitaSh.Tracing/packages.lock.json
set -euo pipefail
cd "$(dirname "$0")/.."
if [ $# -eq 0 ]; then mapfile -t files < <(git ls-files '*packages.lock.json'); else files=("$@"); fi
[ ${#files[@]} -gt 0 ] || { echo "no packages.lock.json" >&2; exit 1; }
exec python3 -I - "${files[@]}" <<'PY'
import gzip, json, sys, urllib.request
from datetime import datetime, timedelta, timezone

limit = datetime.now(timezone.utc) - timedelta(days=7)
packages = set()
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as f:
        for deps in json.load(f)["dependencies"].values():
            for name, info in deps.items():
                if info.get("type") != "Project":
                    packages.add((name, info["resolved"]))
fail = False
for name, version in sorted(packages):
    url = f"https://api.nuget.org/v3/registration5-gz-semver2/{name.lower()}/{version.lower()}.json"
    req = urllib.request.Request(url, headers={"Accept-Encoding": "gzip", "User-Agent": "fita-sdk-ci"})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = r.read()
        if r.headers.get("Content-Encoding") == "gzip":
            data = gzip.decompress(data)
    published = datetime.fromisoformat(json.loads(data)["published"].replace("Z", "+00:00"))
    if published > limit:
        print(f"✕ {name} {version} was published on {published:%Y-%m-%d}, less than 7 days ago")
        fail = True
if not fail:
    print(f"the {len(packages)} packages in the packages.lock.json files were published at least 7 days ago.")
sys.exit(1 if fail else 0)
PY
