#!/usr/bin/env python3
"""The package Maven Central receives: a zip with the Maven repository folder, each file with its signature
and its checksums. Central's rules are checked here, in the rehearsal, and not on the day.

    central.py check <m2 folder>                      # what Central would reject
    central.py build <m2 folder> <zip> [--sign]       # the zip; with --sign, through this machine's gpg
    central.py upload <zip> <name>                    # CENTRAL_USERNAME and CENTRAL_TOKEN in the environment

The upload is the kind that waits for a person: Central checks everything, and someone presses "Publish" on
its site.
"""
import base64
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.request
import uuid
import zipfile

API = "https://central.sonatype.com/api/v1/publisher"
REQUIRED = ("name", "description", "url", "licenses", "developers", "scm")


def files(root):
    """Only what belongs to the package: the maven-metadata files are from the local repository, and Central rejects them."""
    root = pathlib.Path(root)
    return sorted(p for p in root.rglob("*") if p.is_file() and p.suffix in (".pom", ".jar", ".aar", ".module"))


def check(root):
    root = pathlib.Path(root)
    failures = []
    poms = [p for p in files(root) if p.suffix == ".pom"]
    if not poms:
        failures.append(f"no POM in {root}")
    for pom in poms:
        text = pom.read_text(encoding="utf-8")
        name = pom.name[: -len(".pom")]
        # the package's own name and description, not the ones inside <licenses> or <dependencies>
        top = re.sub(r"<(parent|licenses|developers|scm|dependencies|dependencyManagement|build)>.*?</\1>", r"<\1/>", text, flags=re.S)
        for field in REQUIRED:
            if not re.search(rf"<{field}(/>|>\s*[^<\s])", top):
                failures.append(f"{name}: the POM has no <{field}>")
        if not pom.relative_to(root).as_posix().startswith("sh/fita/"):
            failures.append(f"{name}: outside the sh.fita group")
        if "SNAPSHOT" in text:
            failures.append(f"{name}: SNAPSHOT version")
        packaging = re.search(r"<packaging>([^<]+)</packaging>", top)
        if packaging and packaging.group(1) == "pom":
            continue
        kind = packaging.group(1) if packaging else "jar"
        for ending in (f".{kind}", "-sources.jar", "-javadoc.jar"):
            if not (pom.parent / f"{name}{ending}").is_file():
                failures.append(f"{name}: {name}{ending} is missing")
    return failures


def sign(content):
    # the key comes from the gpg keyring, and its passphrase through a pipe, never on the command line
    passphrase = os.environ.get("GPG_PASSPHRASE", "")
    reader, writer = os.pipe()
    os.write(writer, passphrase.encode() + b"\n")
    os.close(writer)
    try:
        return subprocess.run(
            ["gpg", "--batch", "--yes", "--pinentry-mode", "loopback", "--passphrase-fd", str(reader), "--armor", "--detach-sign", "--output", "-"],
            input=content, stdout=subprocess.PIPE, check=True, pass_fds=(reader,),
        ).stdout
    finally:
        os.close(reader)


def build(root, target, signed):
    failures = check(root)
    if failures:
        raise SystemExit("\n".join(failures))
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as z:
        for file in files(root):
            name = file.relative_to(root).as_posix()
            content = file.read_bytes()
            z.writestr(name, content)
            z.writestr(f"{name}.md5", hashlib.md5(content).hexdigest())
            z.writestr(f"{name}.sha1", hashlib.sha1(content).hexdigest())
            if signed:
                z.writestr(f"{name}.asc", sign(content))


def call(path, body=None, content_type=None):
    credential = base64.b64encode(f"{os.environ['CENTRAL_USERNAME']}:{os.environ['CENTRAL_TOKEN']}".encode()).decode()
    headers = {"Authorization": f"Bearer {credential}"}
    if content_type:
        headers["Content-Type"] = content_type
    with urllib.request.urlopen(urllib.request.Request(API + path, data=body, headers=headers, method="POST"), timeout=120) as r:
        return r.read().decode()


def upload(zip_, name):
    boundary = uuid.uuid4().hex
    body = (
        f'--{boundary}\r\nContent-Disposition: form-data; name="bundle"; filename="{name}.zip"\r\nContent-Type: application/octet-stream\r\n\r\n'.encode()
        + pathlib.Path(zip_).read_bytes() + f"\r\n--{boundary}--\r\n".encode()
    )
    id_ = call(f"/upload?name={name}&publishingType=USER_MANAGED", body, f"multipart/form-data; boundary={boundary}").strip()
    for _ in range(60):
        status = json.loads(call(f"/status?id={id_}"))
        print(status["deploymentState"], flush=True)
        if status["deploymentState"] == "VALIDATED":
            print("validated. Now press Publish at https://central.sonatype.com/publishing/deployments")
            return
        if status["deploymentState"] == "FAILED":
            raise SystemExit(json.dumps(status.get("errors"), ensure_ascii=False, indent=2))
        time.sleep(10)
    raise SystemExit("Central has not finished validating yet: see https://central.sonatype.com/publishing/deployments")


if __name__ == "__main__":
    command, *rest = sys.argv[1:] or [""]
    if command == "check" and len(rest) == 1:
        failures = check(rest[0])
        print("\n".join(failures) or "Maven Central would accept it")
        raise SystemExit(bool(failures))
    elif command == "build" and (len(rest) == 2 or rest[2:] == ["--sign"]):
        build(rest[0], rest[1], "--sign" in rest)
    elif command == "upload" and len(rest) == 2:
        upload(*rest)
    else:
        raise SystemExit(__doc__)
