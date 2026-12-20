#!/usr/bin/env python3
"""A stand-in for Fita, for the mobile scenario (README.md, "On mobile") where a real one is out of reach: GitHub's Mac.

It answers what the apps ask, keeps everything they send and then checks the list Fita would show: the log, the
redaction, both errors, the user, the screen, the event and the exposure. What only Fita knows (the grouping of the
errors, the screens, the symbols) stays for the real test.

    e2e/fake_fita.py serve <port> <folder>          # until it is stopped; with <folder>/offline, it answers 503
    e2e/fake_fita.py check <folder> <release> [crash type, or -] [another error the app had to send...]
"""

import gzip
import http.server
import json
import pathlib
import sys
import threading

KEY = "fita_br_pub_test1234567890"
# `internal-limit` is not marked for mobile: Fita leaves it out of the answer
FLAGS = {"flags": {"new-checkout": {"variant": "on", "value": ""}}}


def serve(port, folder):
    folder = pathlib.Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def answer(self, body):
            data = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            # Fita out of reach, for a step that has to keep what it sends: nothing is kept here
            if (folder / "offline").exists():
                self.send_response(503)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if self.headers.get("Content-Encoding") == "gzip":
                data = gzip.decompress(data)
            sent = {"method": self.command, "path": self.path, "headers": dict(self.headers), "body": data.decode("utf-8")}
            with lock, (folder / "sent.jsonl").open("a", encoding="utf-8") as f:
                f.write(json.dumps(sent) + "\n")
            out = json.dumps(body).encode()
            self.send_response(200 if body else 202)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

        def do_POST(self):
            self.answer(FLAGS if self.path.startswith("/v1/flags") else {})

        def do_GET(self):
            self.answer({})

        def log_message(self, *args):
            pass

    http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


def check(folder, release, crash_type=None, *also):
    sent = [json.loads(line) for line in (pathlib.Path(folder) / "sent.jsonl").read_text("utf-8").splitlines()]
    problems = []

    def expect(what, ok, got=None):
        print(("  ok  " if ok else "  NO  ") + what + ("" if ok or got is None else f": {got}"))
        if not ok:
            problems.append(what)

    def items(path):
        return [item for s in sent if s["path"].startswith(path) for item in json.loads(s["body"])]

    logs, events = items("/v1/logs"), items("/v1/events")
    # an envelope is a header, and then a header and a body per item
    errors = [json.loads(s["body"].split("\n")[2]) for s in sent if "/envelope" in s["path"]]

    everything = "\n".join(s["path"] + s["body"] for s in sent)
    expect("no secret left the app", "must-not-leak" not in everything and "529.982.247-25" not in everything)
    keys = {h.get("Authorization") or h.get("authorization") for s in sent for h in [s["headers"]] if "/v1/" in s["path"]}
    expect("every request carries the public key", keys == {f"Bearer {KEY}"}, keys)

    charging = [x for x in logs if x.get("message") == "charging order"]
    expect("the log arrived, once", len(charging) == 1, len(charging))
    log = charging[0] if charging else {}
    expect("with the user", "u_4932" in json.dumps(log), log)
    expect("with the flag", log.get("flag.new-checkout") == "on", log)
    expect("with the password and the CPF redacted", log.get("password") == log.get("cpf") == "[redacted]", log)
    expect("with the release", log.get("release") == release, log.get("release"))
    expect("the app's own log arrived", any(x.get("message") == "order 88231 confirmed" for x in logs))
    expect("the 30 KB text arrived redacted", any("Bearer [redacted]" in str(x.get("message")) for x in logs))

    def error(message):
        found = [e for e in errors if any(message in str(v.get("value")) for v in e.get("exception", {}).get("values", []))]
        expect(f'the error "{message}" arrived, once', len(found) == 1, len(found))
        return found[0] if found else {"exception": {"values": []}}

    handled = error(f"gateway down {release}")
    expect("with its cause", any("database timeout" in str(v.get("value")) for v in handled["exception"]["values"]))
    crash = error(f"unhandled crash {release}")
    if crash_type and crash_type != "-":
        types = [v.get("type") for v in crash["exception"]["values"]]
        expect(f"of type {crash_type}", crash_type in types, types)
    expect("with a stack", any(v.get("stacktrace", {}).get("frames") for v in crash["exception"]["values"]))
    expect("with the release", crash.get("release") == release, crash.get("release"))
    for message in also:
        error(message)

    def event(**want):
        return [e for e in events if all(e.get(k) == v for k, v in want.items())]

    expect("the user was identified", any(e.get("person_id") == "u_4932" for e in event(type="identify")))
    expect("the checkout screen was viewed", any("checkout" in str(e.get("path")).lower() for e in event(type="pageview")))
    bought = event(type="event", name="purchased")
    expect("the event arrived, once", len(bought) == 1 and bought[0]["properties"].get("revenue") == 129.9, bought)
    exposed = event(type="exposure")
    expect("only new-checkout was exposed", {(e["flag"], e["variant"]) for e in exposed} == {("new-checkout", "on")}, exposed)
    opened = event(type="event", name="app.open")
    expect("the launch carries its time", any("start_ms" in e["properties"] for e in opened), opened)

    print(f"{len(sent)} requests; " + (f"{len(problems)} problems" if problems else "everything as expected"))
    return 1 if problems else 0


if __name__ == "__main__":
    command, *rest = sys.argv[1:] or [""]
    if command == "serve" and len(rest) == 2:
        serve(int(rest[0]), rest[1])
    elif command == "check" and len(rest) >= 2:
        sys.exit(check(*rest))
    else:
        sys.exit(__doc__)
