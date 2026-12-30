#!/usr/bin/env python3
"""A stand-in for Fita, for the mobile scenario (README.md, "On mobile") where a real one is out of reach: GitHub's Mac.

It answers what the apps ask, keeps everything they send and then checks the list Fita would show: the log, the
redaction, both errors, the user, the screen, the event and the exposure. What only Fita knows (the grouping of the
errors, the screens, the symbols) stays for the real test.

    e2e/fake_fita.py serve <port> <folder>          # until it is stopped; with <folder>/offline, it answers 503,
                                                     # and with <folder>/replay, it wants the session recording
    e2e/fake_fita.py traces <folder> [timeout]      # the device traces of `e2e/react-native.sh traces`, with their times
                                                     # (`timeout`: the ones of `e2e/flutter.sh traces`, which knows that kind)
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
            # a phone app asks how much of its traces to send: all of them
            app = {"traces": {"sample_rate": 1}}
            if (folder / "replay").exists():
                app["replay"] = {"enabled": True, "sample_rate": 1, "on_error": 1}
            self.answer(app if self.path.startswith("/v1/app") else {})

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
    keys = {h.get("Authorization") or h.get("authorization") for s in sent for h in [s["headers"]]
            if "/v1/" in s["path"] and not s["path"].startswith("/v1/app")}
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


def spans(folder):
    """The device traces that arrived, in the order they began: name, ms, attributes and resource."""
    found = {}
    for line in (pathlib.Path(folder) / "sent.jsonl").read_text("utf-8").splitlines():
        sent = json.loads(line)
        if not sent["path"].startswith("/v1/traces"):
            continue
        for resource in json.loads(sent["body"])["resourceSpans"]:
            pairs = lambda o: {a["key"]: next(iter(a["value"].values())) for a in o["attributes"]}
            for scope in resource["scopeSpans"]:
                for s in scope["spans"]:
                    start, end = int(s["startTimeUnixNano"]), int(s["endTimeUnixNano"])
                    found[s["spanId"]] = {**s, "start": start, "ms": (end - start) / 1e6, "attributes": pairs(s), "resource": pairs(resource["resource"])}
    return sorted(found.values(), key=lambda s: s["start"])


def traces(folder, late="network"):
    got = spans(folder)
    problems = []

    def expect(what, ok):
        print(("  ok  " if ok else "  NO  ") + what)
        if not ok:
            problems.append(what)

    for s in got:
        a = s["attributes"]
        print(f'        {s["ms"]:8.1f} ms  {s["name"]}  {a.get("http.response.status_code") or a.get("error.type") or ""}')
    screens = [s for s in got if s["attributes"]["fita.action"] == "screen"]
    expect("the three screens, once each, and nothing for other parameters", [s["name"] for s in screens] == ["screen /checkout", "screen /slow", "screen /checkout"])
    slow = [s["ms"] for s in screens if s["name"] == "screen /slow"]
    expect("the screen that takes 300 ms to draw took at least that, and not much more", len(slow) == 1 and 300 <= slow[0] < 700)

    def request(name, ms, status="", failure="", page="/checkout"):
        s = [s for s in got if s["name"] == name]
        a = s[0]["attributes"] if s else {}
        ok = len(s) == 1 and ms[0] <= s[0]["ms"] < ms[1] and a.get("fita.page") == page
        ok = ok and a.get("http.response.status_code", "") == status and a.get("error.type", "") == failure
        expect(f"{name}: once, {status or failure}, between {ms[0]} and {ms[1]} ms", ok)

    request("GET /orders/8123", (0, 300), "200")
    request("POST /pay", (0, 300), "200")
    request("GET /wait/300", (300, 700), "200")
    request("GET /fail/503", (0, 300), "503")
    request("GET /nobody", (0, 1000), failure="network")
    request("GET /wait/5000", (190, 600), failure="abort")
    # React Native for Android reports the timeout of an XMLHttpRequest as any other failure
    request("GET /wait/5001", (300, 800), failure=late)
    expect("nothing personal in any of them", "must-not-leak" not in json.dumps(got))
    expect("each in a trace of its own, with the device's mark", len({s["traceId"] for s in got}) == len(got) and all(s["spanId"].startswith("f17af17a") for s in got))
    expect("as an app", all(s["resource"].get("fita.device") == "app" for s in got))
    return 1 if problems or not got else 0


if __name__ == "__main__":
    command, *rest = sys.argv[1:] or [""]
    if command == "serve" and len(rest) == 2:
        serve(int(rest[0]), rest[1])
    elif command == "traces" and len(rest) in (1, 2):
        sys.exit(traces(*rest))
    elif command == "check" and len(rest) >= 2:
        sys.exit(check(*rest))
    else:
        sys.exit(__doc__)
