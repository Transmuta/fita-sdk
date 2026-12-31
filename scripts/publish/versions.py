#!/usr/bin/env python3
"""The version of a language is written in more than one place (the package, the constant that goes in the
User-Agent, the CI check), and all of them have to say the same one, the tag's. The packages of one line go
out together, with the same version.

    scripts/publish/versions.py python            # shows the version, and fails if the places disagree
    scripts/publish/versions.py python 0.1.0      # and fails if it is not this one

The install text in the READMEs is one of those places: it pins a range that only takes patches of the version
(docs/versioning.md), so it moves with the bump, and a README left on the old version stops the gate.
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
    "react-native": [*[(f"js/packages/{p}/package.json", JSON) for p in ("react-native", "react-native-replay")], ("js/packages/react-native/src/version.ts", rf"VERSION = '{N}'")],
    "python": [("python/pyproject.toml", KTS), ("python/src/fita/_version.py", rf'^VERSION = "{N}"')],
    "ruby": [("ruby/fita-sh/lib/fita/version.rb", rf'VERSION = "{N}"')],
    "elixir": [(f"elixir/{p}/mix.exs", rf'@version "{N}"') for p in ("fita_sh", "fita_sh_tracing")],
    "dotnet": [("dotnet/Directory.Build.props", rf"<Version>{N}</Version>"), ("dotnet/src/FitaSh/Fita.cs", rf'const string Version = "{N}"')],
    "java": [
        *[(f"java/{p}/build.gradle.kts", KTS) for p in ("fita", "fita-tracing", "fita-logback", "fita-log4j2", "fita-ktor", "fita-spring-boot-starter")],
        ("java/scripts/packages.py", PY),
    ],
    "android": [
        *[(f"android/{p}/build.gradle.kts", KTS) for p in ("fita-android", "fita-android-timber", "fita-android-okhttp", "fita-android-androidx", "fita-android-ndk", "fita-android-replay", "gradle-plugin")],
        ("android/scripts/packages.py", PY),
    ],
    "flutter": [
        *[(f"flutter/{p}/pubspec.yaml", rf"^version: {N}$") for p in ("fita_sh", "fita_sh_logging", "fita_sh_replay")],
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


# (file, the pinned version in the install text, how many times): the count keeps a pin from being dropped
INSTALL = {
    "js": [
        *[(f"js/packages/{p}/README.md", rf"@fita-sh/[a-z-]+@~{N}", 1) for p in ("node", "browser", "edge")],
        *[(f"js/packages/{p}/README.md", rf"@fita-sh/[a-z-]+@~{N}", 2) for p in ("node-tracing", "browser-replay")],
    ],
    "react-native": [("js/packages/react-native/README.md", rf"@fita-sh/react-native@~{N}", 1), ("js/packages/react-native-replay/README.md", rf"@fita-sh/[a-z-]+@~{N}", 2)],
    "python": [("python/README.md", rf"~={N}", 2)],
    "ruby": [("ruby/fita-sh/README.md", rf'"~> {N}"', 1), ("ruby/fita-sh-tracing/README.md", rf'"~> {N}"', 2)],
    "elixir": [("elixir/fita_sh/README.md", rf'"~> {N}"', 1), ("elixir/fita_sh_tracing/README.md", rf'"~> {N}"', 2)],
    "php": [(f"php/{p}/README.md", rf"fita-sh/fita(?:-tracing)?:~{N}", 2) for p in ("fita", "fita-tracing")],
    "dotnet": [("dotnet/src/FitaSh/README.md", rf"--version {N}", 5)],
    "java": [
        ("java/README.md", rf"sh\.fita:fita[a-z0-9-]*:{N}|<version>{N}</version>|fita(?:-tracing)?-{N}\.jar", 6),
        ("java/fita-ktor/README.md", rf"sh\.fita:fita[a-z0-9-]*:{N}", 2),
        ("java/fita-log4j2/README.md", rf"sh\.fita:fita[a-z0-9-]*:{N}", 1),
        ("java/fita-logback/README.md", rf"sh\.fita:fita[a-z0-9-]*:{N}", 1),
        ("java/fita-spring-boot-starter/README.md", rf"sh\.fita:fita[a-z0-9-]*:{N}", 2),
    ],
    "android": [("android/README.md", rf'sh\.fita:fita-android[a-z-]*:{N}|id\("sh\.fita\.android"\) version "{N}"', 7)],
    "flutter": [("flutter/fita_sh/README.md", rf"fita_sh:>={N} <", 1), ("flutter/fita_sh_logging/README.md", rf"fita_sh(?:_logging)?:>={N} <", 2), ("flutter/fita_sh_replay/README.md", rf"fita_sh(?:_replay)?:>={N} <", 2)],
    "go": [("go/README.md", rf"fita\.sh/go(?:/tracing)?@v{N}", 2)],
    "swift": [(f, rf'from: \\?"{N}\\?"', 1) for f in ("swift/README.md", "swift/fita-swift-log/README.md")],
}

# (file, the minor version a package asks of the main one of its line): it is a range, and one left on the old minor
# version publishes a package nobody can install beside the new one
RANGES = {
    "php": [("php/fita-tracing/composer.json", r'"fita-sh/fita": "(\d+\.\d+)\.\*"')],
    "elixir": [("elixir/fita_sh_tracing/mix.exs", r'\{:fita_sh, "~> (\d+\.\d+)\.\d+"\}')],
    "js": [("js/packages/node-tracing/package.json", r'"@fita-sh/node": "\^(\d+\.\d+)\.\d+"'), ("js/packages/browser-replay/package.json", r'"@fita-sh/browser": "\^(\d+\.\d+)\.\d+"')],
    "flutter": [(f"flutter/{p}/pubspec.yaml", r"^  fita_sh: \^(\d+\.\d+)\.\d+$") for p in ("fita_sh_logging", "fita_sh_replay")],
}

def files(language):
    """Every file where the language's version is written."""
    return [file for file, _ in PLACES[language]] + [file for file, _ in RANGES.get(language, [])] + [file for file, _, _ in INSTALL.get(language, [])]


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
    for file, pattern in RANGES.get(language, []):
        asked = re.findall(pattern, (pathlib.Path(root) / file).read_text(encoding="utf-8"), re.M)
        if asked != [str(expected).rsplit(".", 1)[0]]:
            wrong.append(f"{file}: asks for {', '.join(asked) or 'no version'} of the main package")
    for file, pattern, count in INSTALL.get(language, []):
        pinned = [next(v for v in m if v) if isinstance(m, tuple) else m
                  for m in re.findall(pattern, (pathlib.Path(root) / file).read_text(encoding="utf-8"))]
        if len(pinned) != count:
            wrong.append(f"{file}: {len(pinned)} pinned install mentions, and {count} expected (a range that takes only patches)")
        wrong += [f"{file}: {v} (the install text)" for v in sorted(set(pinned)) if v != expected]
    if wrong:
        raise SystemExit(f"{language}: the expected version is {expected}, and it is not the one in:\n  " + "\n  ".join(wrong))
    return expected


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        raise SystemExit(__doc__)
    print(check(*sys.argv[1:]))
