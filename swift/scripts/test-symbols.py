#!/usr/bin/env python3
"""The test of swift/symbols.sh, on Linux or on a Mac: a fake dSYM, the variables Xcode gives the build phase and a
server on the machine itself, which keeps what arrived and answers what each case tells it to.

    swift/scripts/test-symbols.py

It needs bash, curl and python3. Without `zip` (macOS always has it), it uses one made here.
"""

import http.server
import io
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import threading
import unittest
import urllib.parse
import zipfile

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "symbols.sh"
SECRET = "fita_br_sec_test1234567890"
READY = (200, {"id": "up1", "state": "ready", "files": 1})

# the options symbols.sh uses: -qr -X <destination> <folders>
ZIP = """#!/usr/bin/env python3
import pathlib, sys, zipfile
with zipfile.ZipFile(sys.argv[3], "w", zipfile.ZIP_DEFLATED) as out:
    for folder in sys.argv[4:]:
        for path in sorted(pathlib.Path(folder).rglob("*")):
            out.write(path, path.as_posix())
"""


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self):
        body = self.rfile.read(int(self.headers.get("content-length") or 0))
        test = self.server.test
        getattr(test, "on_request", lambda: None)()
        test.got.append((self.command, self.path, self.headers.get("authorization"), body))
        status, answer, *headers = test.replies.pop(0) if len(test.replies) > 1 else test.replies[0]
        data = json.dumps(answer, ensure_ascii=False, separators=(",", ":")).encode()
        self.send_response(status)
        for name, value in (headers[0] if headers else {}).items():
            self.send_header(name, value)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = reply

    def log_message(self, *_):
        pass


class Symbols(unittest.TestCase):
    def setUp(self):
        self.got = []
        self.replies = [READY]
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="fita symbols "))
        self.addCleanup(shutil.rmtree, self.dir)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.test = self
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.host = f"http://127.0.0.1:{self.server.server_port}"
        # the fake sleep writes down the wait
        self.bin = self.dir / "bin"
        self.bin.mkdir()
        self.tool("sleep", f'#!/bin/bash\necho "$1" >>"{self.dir}/waits"\n')
        if not shutil.which("zip"):
            self.tool("zip", ZIP)
        # the folder of the build's products has the app beside the dSYMs
        self.products = self.dir / "Release-iphoneos"
        self.dsym("Shop.app.dSYM", "Shop", b"the shop macho")
        (self.products / "Shop.app").mkdir()
        (self.products / "Shop.app/Shop").write_bytes(b"the app does not go")

    def tool(self, name, text):
        (self.bin / name).write_text(text)
        (self.bin / name).chmod(0o755)

    def dsym(self, name, binary, content):
        folder = self.products / name / "Contents/Resources/DWARF"
        folder.mkdir(parents=True)
        (folder / binary).write_bytes(content)

    def run_script(self, *args, **env):
        base = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.dir),
            "CONFIGURATION": "Release",
            "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
            "DWARF_DSYM_FOLDER_PATH": str(self.products),
            "MARKETING_VERSION": "2.14.1",
            "CURRENT_PROJECT_VERSION": "88",
            "FITA_KEY": SECRET,
            "FITA_HOST": self.host,
        }
        base.update(env)
        done = subprocess.run(
            ["/bin/bash", str(SCRIPT), *args],
            env={k: v for k, v in base.items() if v is not None},
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.said = done.stdout + done.stderr
        self.assertNotIn("test1234567890", self.said, "the key never goes to the log")
        for _, path, _, _ in self.got:
            self.assertNotIn("test1234567890", path, "nor to the address")
        return done.returncode

    def waits(self):
        file = self.dir / "waits"
        return file.read_text().split() if file.exists() else []

    def query(self, i=0):
        return dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.got[i][1]).query))

    def test_sends_the_dsyms_in_one_zip_with_the_app_version(self):
        self.dsym("Payment.framework.dSYM", "Payment", b"the framework macho")
        self.assertEqual(self.run_script(), 0, self.said)
        self.assertEqual(len(self.got), 1)
        method, path, auth, body = self.got[0]
        self.assertEqual((method, auth), ("POST", f"Bearer {SECRET}"))
        self.assertTrue(path.startswith("/v1/symbols?"))
        self.assertEqual(self.query(), {"name": "dSYMs.zip", "release": "2.14.1+88"})
        with zipfile.ZipFile(io.BytesIO(body)) as z:
            files = {n: z.read(n) for n in z.namelist() if not n.endswith("/")}
        self.assertEqual(
            files,
            {
                "Shop.app.dSYM/Contents/Resources/DWARF/Shop": b"the shop macho",
                "Payment.framework.dSYM/Contents/Resources/DWARF/Payment": b"the framework macho",
            },
        )
        self.assertIn("dSYMs.zip: ready (version 2.14.1+88)", self.said)

    def test_the_version(self):
        self.run_script(FITA_RELEASE="9 beta")
        self.run_script(CURRENT_PROJECT_VERSION="2.14.1")
        self.run_script(MARKETING_VERSION=None, CURRENT_PROJECT_VERSION=None)
        self.assertEqual([self.query(i).get("release") for i in range(3)], ["9 beta", "2.14.1", None])

    def test_the_xcarchive_folder_as_an_argument(self):
        self.assertEqual(self.run_script(str(self.products), DWARF_DSYM_FOLDER_PATH=None, DEBUG_INFORMATION_FORMAT=None), 0)
        self.assertEqual(len(self.got), 1)

    def test_above_the_cap_they_go_one_at_a_time(self):
        self.dsym("Payment.framework.dSYM", "Payment", os.urandom(20000))
        self.assertEqual(self.run_script(FITA_SYMBOLS_MAX="30000"), 0, self.said)
        self.assertEqual(len(self.got), 1)
        self.got.clear()
        (self.products / "Shop.app.dSYM/Contents/Resources/DWARF/Shop").write_bytes(os.urandom(20000))
        self.assertEqual(self.run_script(FITA_SYMBOLS_MAX="30000"), 0, self.said)
        self.assertEqual([self.query(i)["name"] for i in range(2)], ["Payment.framework.dSYM.zip", "Shop.app.dSYM.zip"])
        self.got.clear()
        self.assertEqual(self.run_script(FITA_SYMBOLS_MAX="1000"), 1)
        self.assertIn("sentry-cli", self.said)
        self.assertEqual(self.got, [])

    def test_on_a_202_asks_until_it_is_ready(self):
        processing = {"id": "up 1", "state": "processing"}
        self.replies = [(202, processing), (200, processing), READY]
        self.assertEqual(self.run_script(), 0, self.said)
        self.assertEqual(
            [(m, urllib.parse.unquote(p.split("?")[0])) for m, p, _, _ in self.got],
            [("POST", "/v1/symbols"), ("GET", "/v1/symbols/up 1"), ("GET", "/v1/symbols/up 1")],
        )
        self.assertEqual(self.got[2][2], f"Bearer {SECRET}")
        self.assertEqual(self.waits(), ["2", "2"])

    def test_on_a_422_shows_the_message_from_fita_and_fails(self):
        failed = {"error": {"code": "no_debug_id", "message": 'The file "Açaí" does not have the id.'}, "id": "up1", "state": "failed"}
        self.replies = [(422, failed)]
        self.assertEqual(self.run_script(), 1)
        self.assertIn('error: [fita] dSYMs.zip: The file "Açaí" does not have the id.', self.said)
        self.assertEqual(len(self.got), 1)
        self.replies = [(202, {"id": "up1", "state": "processing"}), (200, failed)]
        self.assertEqual(self.run_script(), 1)
        self.assertIn('The file "Açaí" does not have the id.', self.said)

    def test_on_a_503_waits_for_retry_after_up_to_3_times(self):
        busy = (503, {"error": {"code": "unavailable", "message": "Try again in a moment."}}, {"Retry-After": "7"})
        self.replies = [busy, READY]
        self.assertEqual(self.run_script(), 0, self.said)
        self.assertEqual(self.waits(), ["7"])
        self.got.clear()
        self.replies = [busy]
        self.assertEqual(self.run_script(), 1)
        self.assertEqual(len(self.got), 4)
        self.assertIn("Gave up after 4 attempts", self.said)

    def test_without_the_network_tries_again_and_gives_up(self):
        self.assertEqual(self.run_script(FITA_HOST="http://127.0.0.1:1"), 1)
        self.assertEqual(self.waits(), ["2", "4", "8"])
        self.assertIn("no answer from http://127.0.0.1:1", self.said)

    def test_a_rejection_and_a_redirect_are_not_repeated(self):
        for status in (400, 401, 403, 413):
            self.got.clear()
            self.replies = [(status, {"error": {"code": "x", "message": f"rejected {status}"}})]
            self.assertEqual(self.run_script(), 1)
            self.assertEqual(len(self.got), 1)
            self.assertIn(f"rejected {status}", self.said)
        self.got.clear()
        self.replies = [(302, {}, {"Location": f"{self.host}/another"})]
        self.assertEqual(self.run_script(), 1)
        self.assertEqual(len(self.got), 1)

    def test_the_key_and_the_address_rejected_before_sending(self):
        for key, said in [
            ("fita_br_pub_test1234567890", "is the public one"),
            ("fita_br_api_test1234567890", "public API key"),
            ("other_test1234567890", "not in Fita's format"),
            (SECRET + '"\nurl = "http://x', "not in Fita's format"),
        ]:
            self.assertEqual(self.run_script(FITA_KEY=key), 1)
            self.assertIn(said, self.said)
        for host in ("http://collector.example", "http://localhost.example", "https://ana@example.com", "ftp://x"):
            self.assertEqual(self.run_script(FITA_HOST=host), 1)
            self.assertIn("HTTPS", self.said)
        self.assertEqual(self.got, [])

    def test_without_the_key_the_local_build_goes_on_and_the_ci_one_fails(self):
        self.assertEqual(self.run_script(FITA_KEY=None), 0)
        self.assertIn("warning: [fita] without FITA_KEY", self.said)
        self.assertEqual(self.run_script(FITA_KEY=None, CI="true"), 1)
        self.assertEqual(self.got, [])

    def test_debug_sends_nothing_and_a_folder_without_a_dsym_fails(self):
        self.assertEqual(self.run_script(DEBUG_INFORMATION_FORMAT="dwarf", CONFIGURATION="Debug"), 0)
        self.assertEqual(self.got, [])
        shutil.rmtree(self.products / "Shop.app.dSYM")
        self.assertEqual(self.run_script(), 1)
        self.assertIn("Input Files", self.said)

    def test_the_key_does_not_follow_the_redirect(self):
        # another server, at the address the fake Fita sends it to: it cannot receive anything
        other = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        other.test = other
        other.got, other.replies = [], [READY]
        threading.Thread(target=other.serve_forever, daemon=True).start()
        self.addCleanup(other.server_close)
        self.addCleanup(other.shutdown)
        # not even with the curl configuration of whoever runs it asking to follow and show everything
        (self.dir / ".curlrc").write_text("location\nlocation-trusted\nverbose\n")
        target = {"Location": f"http://127.0.0.1:{other.server_port}/v1/symbols"}
        for status in (301, 302, 303, 307, 308):
            for replies in ([(status, {}, target)], [(202, {"id": "up1", "state": "processing"}), (status, {}, target)]):
                self.replies = replies
                self.assertEqual(self.run_script(), 1)
                self.assertIn("redirect", self.said)
        self.assertEqual(other.got, [])

    def test_the_key_is_not_in_the_log_even_given_back_by_the_answer_or_with_bash_x(self):
        self.replies = [(422, {"id": "up1", "state": "failed", "error": {"code": "x", "message": f"got Bearer {SECRET}"}})]
        self.assertEqual(self.run_script(), 1)
        self.assertIn("got Bearer [redacted]", self.said)
        self.replies = [READY]
        self.assertEqual(self.run_script(SHELLOPTS="xtrace"), 0, self.said)

    def test_http_to_the_machine_itself_does_not_go_through_the_environment_proxy(self):
        proxy = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        proxy.test = proxy
        proxy.got, proxy.replies = [], [READY]
        threading.Thread(target=proxy.serve_forever, daemon=True).start()
        self.addCleanup(proxy.server_close)
        self.addCleanup(proxy.shutdown)
        self.assertEqual(self.run_script(http_proxy=f"http://127.0.0.1:{proxy.server_port}"), 0, self.said)
        self.assertEqual(proxy.got, [], "the key would go in clear text to the proxy")
        self.assertEqual(len(self.got), 1)

    def test_the_key_does_not_show_up_in_ps(self):
        seen = []
        self.on_request = lambda: seen.append(subprocess.run(["ps", "-axww", "-o", "args"], capture_output=True, text=True).stdout)
        self.replies = [(202, {"id": "up1", "state": "processing"}), READY]
        # random: the test one may be in the command of whoever runs the suite
        own = "fita_br_sec_" + os.urandom(12).hex()
        self.assertEqual(self.run_script(FITA_KEY=own), 0, self.said)
        self.assertEqual(self.got[0][2], f"Bearer {own}")
        self.assertNotIn(own, self.said)
        self.assertEqual(len(seen), 2)
        for args in seen:
            self.assertIn("/v1/symbols", args, "curl was running")
            self.assertNotIn(own, args)

    def test_the_key_does_not_show_up_in_curl_arguments(self):
        curl = shutil.which("curl")
        self.tool("curl", f'#!/bin/bash\nprintf "%s\\n" "$@" >>"{self.dir}/args"\nexec "{curl}" "$@"\n')
        self.assertEqual(self.run_script(), 0, self.said)
        self.assertNotIn("test1234567890", (self.dir / "args").read_text())


if __name__ == "__main__":
    unittest.main()
