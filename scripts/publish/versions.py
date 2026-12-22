#!/usr/bin/env python3
"""The version of a language is written in more than one place (the package, the constant that goes in the
User-Agent, the CI check), and all of them have to say the same one, the tag's. The packages of one line go
out together, with the same version.

    scripts/publish/versions.py python            # shows the version, and fails if the places disagree
    scripts/publish/versions.py python 0.1.0      # and fails if it is not this one
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
N = r"(\d+\.\d+\.\d+)"
JSON = rf'^\t"version": "{N}"'
KTS = rf'^version = "{N}"'
GO = rf'^const Version = "{N}"'
PY = rf'^V = "{N}"'

PLACES = {
    "js": [
        *[(f"js/packages/{p}/package.json", JSON) for p in ("node", "node-tracing", "browser", "browser-replay", "tag", "edge")],
        *[(f"js/packages/{p}/src/version.ts", rf"VERSION = '{N}'") for p in ("node", "node-tracing", "browser", "edge")],
    ],
    "react-native": [("js/packages/react-native/package.json", JSON), ("js/packages/react-native/src/version.ts", rf"VERSION = '{N}'")],
    "python": [("python/pyproject.toml", KTS), ("python/src/fita/_version.py", rf'^VERSION = "{N}"')],
    "ruby": [("ruby/fita-sh/lib/fita/version.rb", rf'VERSION = "{N}"')],
    "elixir": [(f"elixir/{p}/mix.exs", rf'@version "{N}"') for p in ("fita_sh", "fita_sh_tracing")],
    "dotnet": [("dotnet/Directory.Build.props", rf"<Version>{N}</Version>"), ("dotnet/src/FitaSh/Fita.cs", rf'const string Version = "{N}"')],
    "java": [
        *[(f"java/{p}/build.gradle.kts", KTS) for p in ("fita", "fita-tracing", "fita-logback", "fita-log4j2", "fita-ktor", "fita-spring-boot-starter")],
        ("java/scripts/packages.py", PY),
    ],
    "android": [
        *[(f"android/{p}/build.gradle.kts", KTS) for p in ("fita-android", "fita-android-timber", "fita-android-okhttp", "fita-android-ndk", "gradle-plugin")],
        ("android/scripts/packages.py", PY),
    ],
    "flutter": [
        *[(f"flutter/{p}/pubspec.yaml", rf"^version: {N}$") for p in ("fita_sh", "fita_sh_logging")],
        ("flutter/fita_sh/lib/src/client.dart", rf"^const sdkVersion = '{N}'"),
    ],
    "php": [("php/fita/src/Client.php", rf"const VERSION = '{N}'"), ("php/fita-tracing/src/Tracing.php", rf"const VERSION = '{N}'")],
    "go": [
        ("go/version.go", GO),
        ("go/tracing/tracing.go", GO),
        *[(f"go/{p}/{p}.go", GO) for p in ("fitazap", "fitazerolog", "fitagin", "fitaecho")],
    ],
    "swift": [("swift/Sources/Fita/Client.swift", rf'static let version = "{N}"')],
}


def versions(language, root=ROOT):
    """[(file, version)], with None where the version is not written as expected."""
    found = []
    for file, pattern in PLACES[language]:
        text = (pathlib.Path(root) / file).read_text(encoding="utf-8")
        seen = re.findall(pattern, text, re.M)
        found.append((file, seen[0] if len(seen) == 1 else None))
    return found


def check(language, expected=None, root=ROOT):
    """The version, or SystemExit with what is wrong."""
    if language not in PLACES:
        raise SystemExit(f"unknown language: {language} (the ones here: {', '.join(PLACES)})")
    found = versions(language, root)
    expected = expected or found[0][1]
    wrong = [f"{file}: {version or 'version not found'}" for file, version in found if version != expected or version is None]
    if wrong:
        raise SystemExit(f"{language}: the expected version is {expected}, and it is not the one in:\n  " + "\n  ".join(wrong))
    return expected


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        raise SystemExit(__doc__)
    print(check(*sys.argv[1:]))
