#!/usr/bin/env bash
# The newest version of one of the app's dependencies, within the range of a Fita package ([minimum, limit)),
# that has already passed the 7-day quarantine (only stable and listed ones), by the date nuget.org keeps. CI
# tests each integration on it, besides the minimum that packages.lock.json locks.
#
#   scripts/newest.sh OpenTelemetry 2     # the newest 1.x
#   scripts/newest.sh Serilog 5           # the newest below 5.0
#   scripts/newest.sh NLog 7
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: scripts/newest.sh package major-version-limit" >&2; exit 64; }
exec python3 -I - "$1" "$2" <<'PY'
import gzip, json, re, sys, urllib.request
from datetime import datetime, timedelta, timezone

package, ceiling = sys.argv[1].lower(), int(sys.argv[2])

def get(url):
    req = urllib.request.Request(url, headers={"Accept-Encoding": "gzip", "User-Agent": "fita-sdk-ci"})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = r.read()
        return json.loads(gzip.decompress(data) if r.headers.get("Content-Encoding") == "gzip" else data)

limit = datetime.now(timezone.utc) - timedelta(days=7)
index = get(f"https://api.nuget.org/v3/registration5-gz-semver2/{package}/index.json")
found = []
for page in index["items"]:
    for item in page.get("items") or get(page["@id"])["items"]:
        entry = item["catalogEntry"]
        version = entry["version"]
        if entry.get("listed") is False or not re.fullmatch(r"\d+\.\d+\.\d+", version):
            continue
        parts = tuple(int(p) for p in version.split("."))
        if parts[0] < ceiling and datetime.fromisoformat(entry["published"].replace("Z", "+00:00")) <= limit:
            found.append(parts)
if not found:
    sys.exit("no version has passed the quarantine")
print(".".join(map(str, max(found))))
PY
