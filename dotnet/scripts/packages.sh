#!/usr/bin/env bash
# What goes in each package (the .nupkg files of a folder): only the dll, the XML documentation, the license, the
# README and the metadata; no MSBuild target (build/, buildTransitive/), tool or script that runs in the project
# of whoever installs it. And the dependencies of each .nuspec: FitaSh with none; the others only FitaSh and
# the peer dependency, which belongs to the app (OpenTelemetry, Serilog and NLog with a minimum and a limit, the
# abstractions of ILogger and of the host with a minimum, and the shared framework of ASP.NET Core).
#
#   scripts/packages.sh nupkg-folder
set -euo pipefail
exec python3 -I - "$1" <<'PY'
import glob, os, re, sys, zipfile
import xml.etree.ElementTree as ET

folder = sys.argv[1]
expected = {
    "FitaSh": {"deps": set(), "frameworks": set()},
    "FitaSh.Extensions.Logging": {"deps": {("FitaSh", "0.1.0"), ("Microsoft.Extensions.Logging.Abstractions", "10.0.0")}, "frameworks": set()},
    "FitaSh.AspNetCore": {"deps": {("FitaSh", "0.1.0"), ("FitaSh.Extensions.Logging", "0.1.0")}, "frameworks": {"Microsoft.AspNetCore.App"}},
    "FitaSh.Tracing": {"deps": {("FitaSh", "0.1.0"), ("OpenTelemetry", "[1.15.3, 2.0.0)"), ("Microsoft.Extensions.Hosting.Abstractions", "10.0.0")}, "frameworks": set()},
    "FitaSh.Serilog": {"deps": {("FitaSh", "0.1.0"), ("Serilog", "[3.1.1, 5.0.0)")}, "frameworks": set()},
    "FitaSh.NLog": {"deps": {("FitaSh", "0.1.0"), ("NLog", "[5.0.0, 7.0.0)")}, "frameworks": set()},
}
problems = []
seen = set()
for path in sorted(glob.glob(os.path.join(folder, "*.nupkg"))):
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        nuspec = next(n for n in names if n.endswith(".nuspec") and "/" not in n)
        root = ET.fromstring(z.read(nuspec))
    ns = {"n": root.tag.split("}")[0].strip("{")}
    meta = root.find("n:metadata", ns)
    pid = meta.find("n:id", ns).text
    seen.add(pid)
    print(f"== {pid} {meta.find('n:version', ns).text}")
    allowed = re.compile(
        rf"{re.escape(pid)}\.nuspec|LICENSE|README\.md|\[Content_Types\]\.xml|_rels/\.rels|"
        rf"package/services/metadata/core-properties/[0-9a-z]+\.psmdcp|lib/net10\.0/{re.escape(pid)}\.(dll|xml)"
    )
    for name in names:
        print("  " + name)
        if not allowed.fullmatch(name):
            problems.append(f"{pid}: unexpected file: {name}")
    deps = {(d.get("id"), d.get("version")) for d in meta.iter(f"{{{ns['n']}}}dependency")}
    frameworks = {f.get("name") for f in meta.iter(f"{{{ns['n']}}}frameworkReference")}
    print(f"  dependencies: {sorted(deps)}; frameworks: {sorted(frameworks)}")
    want = expected.get(pid)
    if want is None:
        problems.append(f"unexpected package: {pid}")
        continue
    if deps != want["deps"]:
        problems.append(f"{pid}: dependencies {sorted(deps)}, expected {sorted(want['deps'])}")
    if frameworks != want["frameworks"]:
        problems.append(f"{pid}: frameworks {sorted(frameworks)}, expected {sorted(want['frameworks'])}")
    if meta.find("n:license", ns) is None or meta.find("n:readme", ns) is None:
        problems.append(f"{pid}: without the license or the README")
for missing in sorted(set(expected) - seen):
    problems.append(f"missing package {missing}")
if problems:
    sys.exit("\n".join("✕ " + p for p in problems))
print("the packages carry only what is expected.")
PY
