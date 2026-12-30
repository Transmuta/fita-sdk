#!/usr/bin/env python3
"""What only the request to Fita shows of `e2e/ios-simulator.sh traces`: the times, the ids and the envelope. Which
traces come out, the test app itself checks (swift/e2e/Sources/Scenario/Traces.swift).

    swift/scripts/check-traces.py <the folder of e2e/fake_fita.py>
"""

import json
import pathlib
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / "e2e"))
import fake_fita  # noqa: E402

folder = pathlib.Path(sys.argv[1])
spans = {s["name"]: s for s in fake_fita.spans(folder) if s["resource"].get("service.name") == "traces"}
problems = 0


def expect(what, ok):
    global problems
    print(("  ok  " if ok else "  NO  ") + what)
    problems += not ok


def took(name, least, most):
    ms = spans[name]["ms"] if name in spans else -1
    expect(f"{name}: {ms:.0f} ms, between {least} and {most}", least <= ms < most)


# GitHub's Mac is slow: the caps only say that nothing else was counted in
took("app.start cold", 1, 60_000)
took("screen /checkout", 300, 5_000)  # 300 ms of them in viewDidLoad
took("screen /profile", 1, 5_000)
took("GET /orders/8123", 0.1, 5_000)
took("GET /photos/7", 0.1, 5_000)

sent = [json.loads(line) for line in (folder / "sent.jsonl").read_text("utf-8").splitlines()]
# by a `dataTask`, where the SDK puts the header, and by `data(for:)`, where the app does, with `Fita.traceparent(for:)`
for path in ["/orders/8123", "/photos/7"]:
    span = spans.get(f"GET {path}", {})
    headers = [{k.lower(): v for k, v in r["headers"].items()}.get("traceparent") for r in sent if r["path"].startswith(path)]
    expect(f"{path}: the traceparent has the ids of its span", headers == [f'00-{span.get("traceId")}-{span.get("spanId")}-01'])
expect("each in a trace of its own, with the device's mark", len({s["traceId"] for s in spans.values()}) == len(spans) and all(s["spanId"].startswith("f17af17a") for s in spans.values()))
expect("as an app, on iOS", all((s["resource"].get("fita.device"), s["resource"].get("os.name")) == ("app", "iOS") for s in spans.values()))
expect("nothing personal in any of them", "must-not-leak" not in json.dumps(spans))
sys.exit(1 if problems or not spans else 0)
