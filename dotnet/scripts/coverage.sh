#!/usr/bin/env bash
# The test coverage of each package, with a floor: below it, it fails. The floor is today's measurement,
# rounded down; if it really went up, raise it here too. It puts the three test projects together (a line one of
# them runs counts for all) and runs only on the minimum .NET: the answer is the same on the other.
#
#   scripts/coverage.sh            # builds, tests and measures
#   scripts/coverage.sh -v         # and shows each line no test runs
#
# What the compiler generates (the GeneratedRegex expressions) is left out. What only runs in a child process (the
# error nobody handles and SIGTERM, which end the app) is tested, but does not count: the tool merges the
# measurements of different processes wrongly.
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
for project in tests/*.Tests; do
	name=$(basename "$project")
	if ! dotnet test --project "$project" -c Release -f net10.0 --results-directory "$dir" \
		--coverage --coverage-output-format cobertura --coverage-output "$dir/$name.xml" >"$dir/log" 2>&1; then
		cat "$dir/log"
		exit 1
	fi
done
python3 -I - "${1:-}" "$PWD/src/" "$dir"/*.xml <<'PY'
import sys
import xml.etree.ElementTree as ET
from collections import defaultdict

FLOORS = {
    "FitaSh": 97,
    "FitaSh.AspNetCore": 95,
    "FitaSh.Extensions.Logging": 92,
    "FitaSh.NLog": 91,
    "FitaSh.Serilog": 90,
    "FitaSh.Tracing": 93,
}
verbose, root, reports = sys.argv[1] == "-v", sys.argv[2], sys.argv[3:]
hits = defaultdict(lambda: defaultdict(int))
for report in reports:
    for cls in ET.parse(report).iter("class"):
        path = cls.get("filename")
        if not path.startswith(root) or "/obj/" in path:
            continue
        for line in cls.iterfind("lines/line"):
            hits[path[len(root):]][int(line.get("number"))] += int(line.get("hits"))
packages = defaultdict(list)
for path, lines in sorted(hits.items()):
    packages[path.split("/")[0]] += lines.values()
    missed = [n for n, count in sorted(lines.items()) if count == 0]
    if verbose and missed:
        print(f"  {path}: {', '.join(map(str, missed))}")
failed = set(FLOORS) ^ set(packages)
if failed:
    print(f"✕ package without a measurement or without a floor: {', '.join(sorted(failed))}")
for package, lines in sorted(packages.items()):
    covered = 100 * sum(count > 0 for count in lines) / len(lines)
    floor = FLOORS.get(package, 100)
    mark = "" if covered >= floor else "✕ "
    print(f"{mark}{package}: {covered:.1f}% of {len(lines)} lines (floor {floor}%)")
    if mark:
        failed.add(package)
sys.exit(1 if failed else 0)
PY
