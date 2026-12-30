#!/usr/bin/env python3
"""The line coverage of each package's tests, with a floor: below it, it fails. With the standard library, on top
of the lcov that `flutter test --coverage` itself writes.

    scripts/coverage.py        # tests and measures
    scripts/coverage.py -v     # and shows each line that no test runs

bin/ is left out: dart run fita_sh:symbols is tested in a separate process, which Flutter does not measure. So is the
plugin's Java and Swift code: what runs it is the end-to-end test, on a device (e2e/flutter.sh).
"""
import pathlib
import re
import subprocess
import sys

# the floor is the last measurement, rounded down: it goes up when the coverage goes up, and never down
FLOORS = {"fita_sh": 99, "fita_sh_logging": 100, "fita_sh_replay": 98}

root = pathlib.Path(__file__).resolve().parent.parent
failed = False
for package, floor in FLOORS.items():
    folder = root / package
    tests = subprocess.run(["flutter", "test", "--coverage", "--reporter", "failures-only"], cwd=folder, capture_output=True, text=True)
    if tests.returncode != 0:
        sys.exit(f"the {package} suite failed:\n{tests.stdout}{tests.stderr}")
    measured = {}
    for file in (folder / "coverage/lcov.info").read_text(encoding="utf-8").split("end_of_record"):
        if name := re.search(r"^SF:(.+)$", file, re.M):
            measured[name[1]] = [(int(n), int(hits)) for n, hits in re.findall(r"^DA:(\d+),(\d+)", file, re.M)]
    # a file that no test loads is not in the lcov, and would pass as covered (one that only exports has no line)
    for path in sorted((folder / "lib").rglob("*.dart")):
        name = str(path.relative_to(folder))
        if name not in measured and re.search(r"^(?!//|library|export|\s|$)", path.read_text(encoding="utf-8"), re.M):
            print(f"✕ {package}/{name}: no test loads this file")
            failed = True
    lines = [hits for file in measured.values() for _, hits in file]
    if "-v" in sys.argv:
        for name, file in sorted(measured.items()):
            missing = [str(n) for n, hits in file if hits == 0]
            if missing:
                print(f"  {package}/{name}: {', '.join(missing)}")
    covered = 100 * sum(hits > 0 for hits in lines) / len(lines)
    below = covered < floor
    failed = failed or below
    print(f"{'✕ ' if below else ''}{package}: {covered:.1f}% of {len(lines)} lines (floor {floor}%)")
sys.exit(1 if failed else 0)
