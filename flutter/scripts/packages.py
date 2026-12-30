#!/usr/bin/env python3
"""What goes in each package, as pub.dev would receive it: fita_sh without any dependency besides the Flutter SDK,
fita_sh_logging only with fita_sh and the app's logging within a range, fita_sh_replay only with fita_sh, the MIT license inside each one, version
0.1.0, and nothing from outside the package (the test app, the scripts, build files).

    scripts/packages.py      # from inside flutter/, after `flutter pub get` in each package
"""
import re
import subprocess
import sys

failures = []
license_text = open("../LICENSE", encoding="utf-8").read()


def files(package):
    # --dry-run lists the tree of what would be published
    result = subprocess.run(["flutter", "pub", "publish", "--dry-run"], cwd=package, capture_output=True, text=True)
    text = result.stdout + result.stderr
    # each line of the tree, without the drawing and without the size: "├── LICENSE (1 KB)" becomes "LICENSE"
    names = [re.sub(r" \([^)]*\)$", "", re.sub(r"^[│├└─ \u00a0]+", "", line)) for line in text.splitlines() if re.match(r"^[│├└]", line)]
    if "Package has 0 warnings" not in text:
        failures.append(f"{package}: pub publish --dry-run warned:\n{text}")
    return names


def dependencies(package):
    text = open(f"{package}/pubspec.yaml", encoding="utf-8").read()
    block = re.search(r"^dependencies:\n((?:  .*\n)+)", text, re.M).group(1)
    return dict(re.findall(r"^  ([a-z0-9_]+):[ \t]*(.*)$", block, re.M)), text


for package, expected in [("fita_sh", {"flutter": ""}), ("fita_sh_logging", {"fita_sh": "^0.1.0", "flutter": "", "logging": "'>=1.2.0 <2.0.0'"}), ("fita_sh_replay", {"fita_sh": "^0.1.0", "flutter": ""})]:
    deps, pubspec = dependencies(package)
    if deps != expected:
        failures.append(f"{package}: the dependencies are {deps}, and should be {expected}")
    if not re.search(r"^version: 0\.1\.0$", pubspec, re.M):
        failures.append(f"{package}: the version is not 0.1.0")
    if open(f"{package}/LICENSE", encoding="utf-8").read() != license_text:
        failures.append(f"{package}: the LICENSE is not the one at the root")
    names = files(package)
    for name in names:
        if re.search(r"(^|/)(build|coverage|\.dart_tool|e2e|scripts)(/|$)|\.jks$|\.keystore$|local\.properties|pubspec_overrides", name):
            failures.append(f"{package}: {name} should not go in the package")
    if "LICENSE" not in names:
        failures.append(f"{package}: no LICENSE in the package")

if failures:
    print("\n".join(failures))
    sys.exit(1)
print("the packages are as they should be")
