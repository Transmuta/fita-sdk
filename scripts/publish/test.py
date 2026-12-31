#!/usr/bin/env python3
"""The tests of what publishes: the gate rejects, the wrong version does not pass, the mirror goes out as it
should and never replaces a version, Maven Central receives what it asks for, and no workflow publishes
without the approval.

    scripts/publish/test.py
"""
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest
import zipfile

import central
import changelog
import versions

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
WORKFLOWS = sorted((ROOT / ".github/workflows").glob("publish-*.yml"))
# these only build: a person uploads, on the registry's site
BUILD_ONLY = {"publish-dotnet"}


def run(*args, env=None, cwd=None):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, cwd=cwd, env={**os.environ, **(env or {})})


class WithFolder(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)


class Versions(WithFolder):
    def test_the_places_of_each_language_say_the_same_version(self):
        for language in versions.PLACES:
            with self.subTest(language):
                self.assertRegex(versions.check(language), r"^\d+\.\d+\.\d+$")

    def test_a_tag_version_that_is_not_the_one_in_the_code_is_rejected(self):
        with self.assertRaisesRegex(SystemExit, "the expected version is 99.0.0"):
            versions.check("python", "99.0.0")

    def test_a_forgotten_place_is_rejected_and_named(self):
        for file in versions.files("python"):
            (self.folder / file).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / file, self.folder / file)
        forgotten = self.folder / "python/src/fita/_version.py"
        forgotten.write_text('VERSION = "0.0.1"\n')
        with self.assertRaisesRegex(SystemExit, "_version.py: 0.0.1"):
            versions.check("python", root=self.folder)
        forgotten.write_text("")
        with self.assertRaisesRegex(SystemExit, "version not found"):
            versions.check("python", root=self.folder)


    def test_the_install_text_pins_a_patch_range_of_the_version_in_the_code(self):
        for language in versions.INSTALL:
            with self.subTest(language):
                self.assertTrue(versions.INSTALL[language], language)
                versions.check(language)

    def test_a_package_that_asks_for_the_old_main_one_is_rejected_and_named(self):
        for file in versions.files("php"):
            (self.folder / file).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / file, self.folder / file)
        composer = self.folder / "php/fita-tracing/composer.json"
        composer.write_text(re.sub(r'"fita-sh/fita": "[^"]+[*]"', '"fita-sh/fita": "0.0.*"', composer.read_text()))
        with self.assertRaisesRegex(SystemExit, "fita-tracing/composer.json: asks for 0.0 of the main package"):
            versions.check("php", root=self.folder)

    def test_an_install_text_left_on_the_old_version_is_rejected_and_named(self):
        for file in versions.files("elixir"):
            (self.folder / file).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / file, self.folder / file)
        readme = self.folder / "elixir/fita_sh/README.md"
        readme.write_text(readme.read_text().replace(f'"~> {versions.check("elixir")}"', '"~> 0.0.9"'))
        with self.assertRaisesRegex(SystemExit, "fita_sh/README.md: 0.0.9"):
            versions.check("elixir", root=self.folder)
        readme.write_text(readme.read_text().replace('"~> 0.0.9"', '"~> 0.1"'))
        with self.assertRaisesRegex(SystemExit, "fita_sh/README.md: 0 pinned install mentions, and 1 expected"):
            versions.check("elixir", root=self.folder)


class Gate(WithFolder):
    """gate.sh in a fake repository, with a `gh` that answers whatever the test tells it to."""

    def setUp(self):
        super().setUp()
        self.repo = self.folder / "repo"
        shutil.copytree(HERE, self.repo / "scripts/publish", ignore=shutil.ignore_patterns("__pycache__"))
        for file in versions.files("python") + changelog.FILES["python"]:
            (self.repo / file).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / file, self.repo / file)
        for command in (["init", "-qb", "main"], ["add", "-A"], ["commit", "-qm", "a"], ["update-ref", "refs/remotes/origin/main", "HEAD"]):
            self.git(*command)
        (self.folder / "bin").mkdir()
        gh = self.folder / "bin/gh"
        gh.write_text('#!/bin/sh\ncase "$2" in */environments/publish) [ -n "$REVIEWERS" ] && echo "$REVIEWERS" || exit 1 ;; */environments/*) exit 1 ;; *) echo "$VISIBILITY" ;; esac\n')
        gh.chmod(0o755)
        self.version = versions.check("python")

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=self.repo, check=True, capture_output=True)

    def gate(self, version=None, visibility="public", reviewers="1"):
        return run(self.repo / "scripts/publish/gate.sh", "python", version or self.version, env={
            "PATH": f"{self.folder}/bin:{os.environ['PATH']}", "GITHUB_REPOSITORY": "a/b", "VISIBILITY": visibility, "REVIEWERS": reviewers})

    def test_passes_with_everything_in_place(self):
        r = self.gate()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_rejects_a_private_repository(self):
        r = self.gate(visibility="private")
        self.assertEqual(r.returncode, 1)
        self.assertIn("still private", r.stdout)

    def test_rejects_without_the_environment_or_without_an_approver(self):
        for reviewers in ("", "0"):
            r = self.gate(reviewers=reviewers)
            self.assertEqual(r.returncode, 1)
            self.assertIn("a person's approval", r.stdout)

    def test_rejects_a_commit_outside_main(self):
        self.git("commit", "-q", "--allow-empty", "-m", "outside")
        r = self.gate()
        self.assertEqual(r.returncode, 1)
        self.assertIn("is not on main", r.stdout)

    def test_rejects_the_wrong_version(self):
        r = self.gate(version="99.0.0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("is not the one in the code", r.stdout)

    def test_rejects_a_version_without_its_changelog_entry(self):
        for file in changelog.FILES["python"]:
            path = self.repo / file
            path.write_text(re.sub(rf"^## \[?{re.escape(self.version)}\]?.*$", "## [0.0.0]", path.read_text(), flags=re.M))
        self.git("commit", "-qam", "no entry")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        r = self.gate()
        self.assertEqual(r.returncode, 1)
        self.assertIn("CHANGELOG", r.stdout)


class Changelog(WithFolder):
    """The entry of the version being published: there, and saying "Breaking" when the version may break."""

    def write(self, text):
        file = self.folder / changelog.FILES["python"][0]
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text("# Changelog\n\n" + text)

    def check(self, version):
        return changelog.check("python", version, root=self.folder)

    def test_every_language_has_the_entry_of_the_version_in_its_code(self):
        for language in versions.PLACES:
            with self.subTest(language):
                changelog.check(language, versions.check(language))

    def test_a_version_without_an_entry_is_rejected(self):
        self.write("## [0.1.0] - 2026-12-20\n\n### Added\n\n- The first version.\n")
        with self.assertRaisesRegex(SystemExit, "no entry for 0.2.0"):
            self.check("0.2.0")

    def test_the_unreleased_section_is_not_an_entry(self):
        self.write("## [Unreleased]\n\n### Added\n\n- Soon.\n\n## [0.1.0] - 2026-12-20\n\n- First.\n")
        with self.assertRaisesRegex(SystemExit, "no entry for 0.2.0"):
            self.check("0.2.0")

    def test_an_empty_entry_is_rejected(self):
        self.write("## [0.2.0] - 2026-12-23\n\n## [0.1.0] - 2026-12-20\n\n- First.\n")
        with self.assertRaisesRegex(SystemExit, "empty"):
            self.check("0.2.0")

    def test_a_minor_bump_in_0x_needs_a_breaking_section(self):
        self.write("## [0.2.0] - 2026-12-23\n\n### Added\n\n- A thing.\n\n## [0.1.0] - 2026-12-20\n\n- First.\n")
        with self.assertRaisesRegex(SystemExit, "Breaking"):
            self.check("0.2.0")

    def test_a_major_bump_needs_a_breaking_section(self):
        self.write("## [2.0.0] - 2026-12-23\n\n### Added\n\n- A thing.\n\n## [1.4.2] - 2026-12-20\n\n- Before.\n")
        with self.assertRaisesRegex(SystemExit, "Breaking"):
            self.check("2.0.0")

    def test_a_breaking_section_that_says_none_is_a_decision_and_passes(self):
        self.write("## [0.2.0] - 2026-12-23\n\n### Breaking\n\n- None.\n\n### Added\n\n- A thing.\n\n## [0.1.0] - 2026-12-20\n\n- First.\n")
        self.assertEqual(self.check("0.2.0"), "0.2.0")

    def test_a_patch_never_breaks(self):
        self.write("## [0.2.1] - 2026-12-23\n\n### Breaking\n\n- The default changed.\n\n## [0.2.0] - 2026-12-20\n\n### Breaking\n\n- None.\n")
        with self.assertRaisesRegex(SystemExit, "a patch"):
            self.check("0.2.1")

    def test_a_patch_with_fixes_passes(self):
        self.write("## [0.1.1] - 2026-12-23\n\n### Fixed\n\n- A bug.\n\n## [0.1.0] - 2026-12-20\n\n- First.\n")
        self.assertEqual(self.check("0.1.1"), "0.1.1")

    def test_the_first_version_needs_no_breaking_section(self):
        self.write("## [0.1.0] - 2026-12-20\n\n- The first version.\n")
        self.assertEqual(self.check("0.1.0"), "0.1.0")

    def test_pub_dev_headings_without_brackets_count(self):
        self.write("## 0.1.0\n\n- The first version.\n")
        self.assertEqual(self.check("0.1.0"), "0.1.0")


class Mirror(WithFolder):
    def push(self, mirror, version):
        origin = self.folder / "origin.git"
        if not origin.exists():
            subprocess.run(["git", "init", "-q", "--bare", "-b", "main", origin], check=True)
        return origin, run(HERE / "mirror.sh", "push", mirror, version, env={"MIRROR_KEY": "x", "MIRROR_ORIGIN": str(origin)})

    def test_each_mirror_carries_only_what_belongs_to_the_package(self):
        manifests = {"fita-php": "composer.json", "fita-php-tracing": "composer.json", "fita-go": "go.mod", "fita-swift": "Package.swift", "fita-swift-log": "Package.swift"}
        for mirror, file in manifests.items():
            with self.subTest(mirror):
                r = run(HERE / "mirror.sh", "build", mirror, self.folder / mirror)
                self.assertEqual(r.returncode, 0, r.stderr)
                names = {p.name for p in (self.folder / mirror).iterdir()}
                self.assertLessEqual({file, "LICENSE", "README.md"}, names)
                self.assertFalse(names & {"e2e", "scripts", "vendor", ".build", "fita-swift-log"}, names)

    def test_go_gets_a_tag_per_module_and_says_which_commit_it_came_from(self):
        origin, r = self.push("fita-go", "0.1.0")
        self.assertEqual(r.returncode, 0, r.stderr)
        tags = run("git", "tag", "-l", cwd=origin).stdout.split()
        self.assertEqual(sorted(tags), sorted(["v0.1.0", *(f"{m}/v0.1.0" for m in ("tracing", "fitazap", "fitazerolog", "fitagin", "fitaecho"))]))
        commit = run("git", "rev-parse", "HEAD", cwd=ROOT).stdout.strip()
        self.assertIn(commit, run("git", "log", "-1", "--format=%an <%ae>%n%B", "main", cwd=origin).stdout)

    def test_a_published_version_never_changes(self):
        origin, _ = self.push("fita-php", "0.1.0")
        before = run("git", "show-ref", cwd=origin).stdout
        _, r = self.push("fita-php", "0.1.0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("a published version does not change", r.stderr)
        self.assertEqual(run("git", "show-ref", cwd=origin).stdout, before)
        _, r = self.push("fita-php", "0.1.1")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(run("git", "rev-list", "--count", "main", cwd=origin).stdout.strip(), "2")


class MavenCentral(WithFolder):
    POM = """<project><groupId>sh.fita</groupId><artifactId>x</artifactId><version>1.0.0</version>
    <name>x</name><description>x</description><url>https://x</url>
    <licenses><license><name>MIT</name></license></licenses>
    <developers><developer><name>Fita</name></developer></developers><scm><url>https://x</url></scm></project>"""

    def package(self, pom=POM):
        folder = self.folder / "m2/sh/fita/x/1.0.0"
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "x-1.0.0.pom").write_text(pom)
        for ending in (".jar", "-sources.jar", "-javadoc.jar"):
            (folder / f"x-1.0.0{ending}").write_bytes(b"jar")
        (folder.parent / "maven-metadata-local.xml").write_text("local")
        return self.folder / "m2"

    def test_a_complete_package_passes(self):
        self.assertEqual(central.check(self.package()), [])

    def test_what_is_missing_is_named(self):
        # the description left over is the one inside a dependency, not the package's
        pom = self.POM.replace("<description>x</description>", "").replace("</project>", "<dependencies><dependency><description>x</description></dependency></dependencies></project>")
        root = self.package(pom)
        (root / "sh/fita/x/1.0.0/x-1.0.0-javadoc.jar").unlink()
        self.assertEqual(central.check(root), ["x-1.0.0: the POM has no <description>", "x-1.0.0: x-1.0.0-javadoc.jar is missing"])

    def test_the_zip_carries_each_file_signed_and_nothing_from_the_local_repository(self):
        home = self.folder / "gnupg"
        home.mkdir(mode=0o700)
        # with a space and an accent, which the passphrase may have
        env = {"GNUPGHOME": str(home), "GPG_PASSPHRASE": "passphrase with a space and ação"}
        r = run("gpg", "--batch", "--pinentry-mode", "loopback", "--passphrase", env["GPG_PASSPHRASE"], "--quick-generate-key", "test", "ed25519", "sign", "1d", env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.addCleanup(run, "gpgconf", "--kill", "all", env=env)
        target = self.folder / "central.zip"
        r = run(HERE / "central.py", "build", self.package(), target, "--sign", env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        extracted = self.folder / "extracted"
        with zipfile.ZipFile(target) as z:
            names = set(z.namelist())
            z.extractall(extracted)
        originals = {f"sh/fita/x/1.0.0/x-1.0.0{f}" for f in (".pom", ".jar", "-sources.jar", "-javadoc.jar")}
        self.assertEqual(names, {o + f for o in originals for f in ("", ".asc", ".md5", ".sha1")})
        for o in originals:
            r = run("gpg", "--verify", extracted / f"{o}.asc", extracted / o, env=env)
            self.assertEqual(r.returncode, 0, r.stderr)


class Workflows(unittest.TestCase):
    """What no publish-*.yml can be without, read from the text: a job starts on a line with two spaces."""

    def jobs(self, workflow):
        text = workflow.read_text(encoding="utf-8").split("\njobs:\n")[1]
        parts = re.split(r"^  ([a-z-]+):\n", text, flags=re.M)[1:]
        return dict(zip(parts[::2], parts[1::2]))

    def test_there_is_a_workflow_for_each_language(self):
        self.assertEqual([w.stem[len("publish-"):] for w in WORKFLOWS], sorted(["js", "react-native", "python", "ruby", "elixir", "dotnet", "java", "android", "flutter", "mirrors"]))

    def test_only_the_tag_publishes_with_approval_and_after_the_gate_and_the_tests(self):
        for workflow in WORKFLOWS:
            with self.subTest(workflow.name):
                jobs = self.jobs(workflow)
                if workflow.stem in BUILD_ONLY:
                    self.assertNotIn("publish", jobs)
                else:
                    self.assertIn("    environment: publish\n", jobs["publish"])
                    self.assertIn("if: ${{ !cancelled() && github.event_name == 'push' && needs.build.result == 'success' }}", jobs["publish"])
                self.assertIn("scripts/publish/gate.sh", jobs["gate"])
                tests = [n for n in jobs if n.startswith("tests")]
                self.assertTrue(tests)
                for n in tests:
                    self.assertIn("    needs: gate\n", jobs[n])
                    self.assertIn(f"needs.{n}.result == 'success'", jobs["build"])
                self.assertIn("github.event_name != 'push' || ", jobs["build"])

    def test_only_the_last_job_has_secrets_and_identity(self):
        for workflow in WORKFLOWS:
            for name, body in self.jobs(workflow).items():
                with self.subTest(f"{workflow.name}, {name}"):
                    if name != "publish":
                        self.assertNotIn("secrets.", body)
                        self.assertNotIn("id-token", body)

    def test_the_script_commands_the_workflows_call_exist(self):
        known = {"central.py": {"check", "build", "upload"}, "mirror.sh": {"build", "push"}}
        for workflow in WORKFLOWS:
            for script, command in re.findall(r"scripts/publish/(central\.py|mirror\.sh) (\S+)", workflow.read_text(encoding="utf-8")):
                with self.subTest(f"{workflow.name}, {script} {command}"):
                    self.assertIn(command, known[script])


if __name__ == "__main__":
    unittest.main()
