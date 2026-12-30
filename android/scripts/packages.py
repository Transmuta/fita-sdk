#!/usr/bin/env python3
"""What goes in each package, as it would go out to Maven Central (publishToMavenLocal).

sh.fita:fita-android has no dependencies (not kotlin-stdlib, not AndroidX); -timber only the main package and
Timber, and -okhttp the main package and OkHttp, both with a minimum and a cap; -androidx the main package and, both optional,
Fragment and Navigation, also in a range; the three without Gradle's .module (it would hide the POM's range). -ndk only the main package, with one .so per architecture, and
-replay only the main package (it compiles against RecyclerView and Compose, and asks for neither). The AARs carry only the package's
classes, the manifest (the main one only asks for INTERNET), the R8 rules and the license. The Gradle plugin
has no dependencies, and its jar carries only its classes.

    scripts/packages.py <m2 folder>/sh/fita
"""
import io
import pathlib
import re
import struct
import sys
import zipfile

root = pathlib.Path(sys.argv[1])
V = "0.1.0"


def pom(name):
    return (root / f"{name}/{V}/{name}-{V}.pom").read_text()


def deps(text):
    return re.findall(
        r"<dependency>\s*<groupId>([^<]+)</groupId>\s*<artifactId>([^<]+)</artifactId>\s*<version>([^<]+)</version>", text)


def optional(text):
    """What the app only gets if it already has it."""
    return [deps(d)[0][:2] for d in re.findall(r"<dependency>.*?</dependency>", text, re.S) if "<optional>true</optional>" in d]


if "<dependencies>" in pom("fita-android"):
    sys.exit("the POM of sh.fita:fita-android has a dependency")
if '"dependencies"' in (root / f"fita-android/{V}/fita-android-{V}.module").read_text():
    sys.exit("the .module of sh.fita:fita-android has a dependency")
expected = {
    "fita-android-timber": lambda g, a, v: (g, a, v) == ("sh.fita", "fita-android", V)
    or (g, a) == ("com.jakewharton.timber", "timber") and v == "[4.7.1,6.0.0)",
    "fita-android-okhttp": lambda g, a, v: (g, a, v) == ("sh.fita", "fita-android", V)
    or (g, a) == ("com.squareup.okhttp3", "okhttp") and v == "[4.9.0,6.0.0)",
    "fita-android-androidx": lambda g, a, v: (g, a, v) in (
        ("sh.fita", "fita-android", V), ("androidx.fragment", "fragment", "[1.3.6,2.0.0)"),
        ("androidx.navigation", "navigation-runtime", "[2.4.0,3.0.0)")),
    "fita-android-ndk": lambda g, a, v: (g, a, v) == ("sh.fita", "fita-android", V),
    "fita-android-replay": lambda g, a, v: (g, a, v) == ("sh.fita", "fita-android", V),
}
for name, ok in expected.items():
    found = deps(pom(name))
    if not found:
        sys.exit(f"the POM of {name} does not have the expected dependency")
    for g, a, v in found:
        if not ok(g, a, v):
            sys.exit(f"unexpected dependency in {name}: {g}:{a}:{v}")
        print(name, "->", g, a, v)
    if name not in ("fita-android-ndk", "fita-android-replay") and (root / f"{name}/{V}/{name}-{V}.module").exists():
        sys.exit(f"{name} must not carry the .module (it would hide the POM's range)")
# an app with only one of the two is not given the other
if optional(pom("fita-android-androidx")) != [("androidx.fragment", "fragment"), ("androidx.navigation", "navigation-runtime")]:
    sys.exit("fita-android-androidx must ask for Fragment and Navigation as optional")



def alignments(elf):
    """The alignment of each loaded segment (PT_LOAD) of an ELF."""
    wide = elf[4] == 2
    phoff = struct.unpack_from("<Q" if wide else "<I", elf, 32 if wide else 28)[0]
    size, count = struct.unpack_from("<HH", elf, 54 if wide else 42)
    out = []
    for i in range(count):
        at = phoff + i * size
        if struct.unpack_from("<I", elf, at)[0] == 1:
            out.append(struct.unpack_from("<Q" if wide else "<I", elf, at + (48 if wide else 28))[0])
    return out


classes = {
    "fita-android": r"sh/fita/android/[A-Za-z0-9$]+\.class",
    "fita-android-timber": r"sh/fita/android/timber/[A-Za-z0-9$]+\.class",
    "fita-android-okhttp": r"sh/fita/android/okhttp/[A-Za-z0-9$]+\.class",
    "fita-android-androidx": r"sh/fita/android/androidx/[A-Za-z0-9$]+\.class",
    "fita-android-ndk": r"sh/fita/android/ndk/[A-Za-z0-9$]+\.class",
    "fita-android-replay": r"sh/fita/android/replay/[A-Za-z0-9$]+\.class",
}
ABIS = ("arm64-v8a", "armeabi-v7a", "x86", "x86_64")
for name, pattern in classes.items():
    aar = zipfile.ZipFile(root / f"{name}/{V}/{name}-{V}.aar")
    names = aar.namelist()
    if "LICENSE" not in names:
        sys.exit(f"{name} does not carry the license")
    if name == "fita-android" and "baseline-prof.txt" not in names:
        sys.exit(f"{name} does not carry the baseline profile")
    libs = sorted(n for n in names if n.endswith(".so"))
    if libs != ([f"jni/{abi}/libfita-ndk.so" for abi in ABIS] if name == "fita-android-ndk" else []):
        sys.exit(f"the .so files of {name} are not the expected ones: {libs}")
    for lib in libs:
        # without symbols, small, and aligned to the 16 KB pages Google Play asks for
        raw = aar.read(lib)
        if len(raw) > 40_000 or b".symtab" in raw:
            sys.exit(f"{lib} is large or has symbols: {len(raw)} bytes")
        if min(alignments(raw)) < 16384:
            sys.exit(f"{lib} is not aligned to 16 KB")
        print(name, lib, len(raw), "bytes")
        names.remove(lib)
    extra = [n for n in names if not n.endswith("/") and not re.fullmatch(
        r"AndroidManifest\.xml|classes\.jar|R\.txt|proguard\.txt|baseline-prof\.txt|LICENSE|META-INF/com/android/build/gradle/aar-metadata\.properties", n)]
    if extra:
        sys.exit(f"not expected in the AAR {name}: {extra}")
    # without this, the app would have to compile against the SDK's own API (37), and one with compileSdk 36 would
    # not build
    metadata = aar.read("META-INF/com/android/build/gradle/aar-metadata.properties").decode()
    if "minCompileSdk=21" not in metadata.split():
        sys.exit(f"{name} asks the app for an API newer than 21: {metadata}")
    manifest = aar.read("AndroidManifest.xml").decode()
    permissions = re.findall(r'uses-permission[^>]*android:name="([^"]+)"', manifest)
    if permissions != (["android.permission.INTERNET"] if name == "fita-android" else []):
        sys.exit(f"unexpected permissions in {name}: {permissions}")
    jar = zipfile.ZipFile(io.BytesIO(aar.read("classes.jar")))
    odd = [n for n in jar.namelist() if not n.endswith("/") and not re.fullmatch(pattern, n)]
    if odd:
        sys.exit(f"not expected in the classes.jar of {name}: {odd}")
    for kind in ("sources", "javadoc"):
        extra_jar = zipfile.ZipFile(root / f"{name}/{V}/{name}-{V}-{kind}.jar")
        if "META-INF/LICENSE" not in extra_jar.namelist():
            sys.exit(f"the {kind} jar of {name} does not carry the license")
    print(name, len(jar.namelist()), "files in classes.jar,", len(names), "in the AAR")
plugin = "fita-android-gradle-plugin"
if "<dependencies>" in pom(plugin):
    sys.exit(f"the POM of {plugin} has a dependency")
marker = (root / f"android/sh.fita.android.gradle.plugin/{V}/sh.fita.android.gradle.plugin-{V}.pom").read_text()
if deps(marker) != [("sh.fita", plugin, V)]:
    sys.exit("the sh.fita.android plugin does not point to its own package")
jar = zipfile.ZipFile(root / f"{plugin}/{V}/{plugin}-{V}.jar")
odd = [n for n in jar.namelist() if not n.endswith("/") and not re.fullmatch(
    r"sh/fita/android/gradle/[A-Za-z0-9$]+\.class|META-INF/(MANIFEST\.MF|LICENSE|gradle-plugins/sh\.fita\.android\.properties)", n)]
if odd or "META-INF/LICENSE" not in jar.namelist():
    sys.exit(f"the jar of {plugin} has something extra, or is missing the license: {odd}")
print(plugin, len(jar.namelist()), "files in the jar")
print("the packages carry only what they should.")
