"""What goes in each published package (CI runs it after publishToMavenLocal):

- sh.fita:fita has no dependency at all;
- the others depend only on Fita's packages and on the app's library, in a range with a minimum and a cap, and
  the libraries that only apply when the app has them are marked as optional;
- none carries Gradle's .module (it would hide the POM's range);
- the jars carry only the classes, the resources and the license.

    python3 scripts/packages.py <sh/fita folder of the local Maven repository>
"""
import pathlib
import re
import sys
import zipfile

root = pathlib.Path(sys.argv[1])
V = "0.1.0"
RANGE = {
    "io.opentelemetry": r"\[1\.\d+\.\d+,2\.0\.0\)",
    "ch.qos.logback": r"\[1\.\d+\.\d+,2\.0\.0\)",
    "org.apache.logging.log4j": r"\[2\.\d+\.\d+,3\.0\.0\)",
    "org.springframework.boot": r"\[3\.\d+\.\d+,5\.0\.0\)",
    "org.springframework": r"\[6\.\d+\.\d+,8\.0\.0\)",
    "org.springframework.security": r"\[6\.\d+\.\d+,8\.0\.0\)",
    "io.micrometer": r"\[1\.\d+\.\d+,2\.0\.0\)",
    "io.ktor": r"\[3\.\d+\.\d+,4\.0\.0\)",
}
FILES = {
    "fita": r"sh/fita/[A-Za-z0-9$]+\.class|sh/fita/fita-version\.properties",
    "fita-tracing": r"sh/fita/tracing/[A-Za-z0-9$]+\.class|META-INF/services/io\.opentelemetry\.sdk\.autoconfigure\.spi\.AutoConfigurationCustomizerProvider",
    "fita-logback": r"sh/fita/logback/[A-Za-z0-9$]+\.class",
    "fita-log4j2": r"sh/fita/log4j2/[A-Za-z0-9$]+\.class|META-INF/org/apache/logging/log4j/core/config/plugins/Log4j2Plugins\.dat",
    "fita-spring-boot-starter": r"sh/fita/spring/[A-Za-z0-9$]+\.class|META-INF/(spring\.factories|spring-configuration-metadata\.json"
    r"|spring/org\.springframework\.boot\.autoconfigure\.AutoConfiguration\.imports|services/io\.micrometer\.context\.ThreadLocalAccessor)",
    "fita-ktor": r"sh/fita/ktor/[A-Za-z0-9$]+\.class|META-INF/sh\.fita_fita-ktor\.kotlin_module",
}

DEP = re.compile(r"<dependency>(.*?)</dependency>", re.S)


def field(block, name):
    m = re.search(rf"<{name}>([^<]*)</{name}>", block)
    return m.group(1) if m else None


for name, pattern in FILES.items():
    folder = root / name / V
    pom = (folder / f"{name}-{V}.pom").read_text()
    deps = DEP.findall(pom)
    if name == "fita" and deps:
        sys.exit("the POM of sh.fita:fita has a dependency")
    for d in deps:
        group, artifact, version = field(d, "groupId"), field(d, "artifactId"), field(d, "version")
        if group == "sh.fita":
            ok = version == V
        else:
            ok = group in RANGE and version is not None and re.fullmatch(RANGE[group], version)
        if not ok:
            sys.exit(f"unexpected dependency in {name}: {group}:{artifact}:{version}")
        print(name, group, artifact, version, "(optional)" if field(d, "optional") == "true" else "")
    if (folder / f"{name}-{V}.module").exists():
        sys.exit(f"{name} cannot carry the .module (it would hide the POM's range)")
    jar = zipfile.ZipFile(folder / f"{name}-{V}.jar")
    extra = [n for n in jar.namelist() if not n.endswith("/") and not re.fullmatch(pattern + r"|META-INF/(MANIFEST\.MF|LICENSE)", n)]
    if extra:
        sys.exit(f"unexpected in {name}: {extra}")
    print(name, len(jar.namelist()), "files")
