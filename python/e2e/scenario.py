"""The end-to-end test scenario (``e2e/README.md``), with the package installed and traces on, as a customer's
app would run. Everything comes from the environment: FITA_KEY, FITA_HOST, FITA_SERVICE and FITA_RELEASE (the
code of this run)."""

from __future__ import annotations

import json
import logging
import os
import re
import sys
import threading
import urllib.error
import urllib.request
from typing import Any
from wsgiref.simple_server import WSGIRequestHandler, make_server

from opentelemetry import trace

import fita
import fita.tracing

run = os.environ.get("FITA_RELEASE", "")
problems: list[str] = []


def expect(what: str, got: Any, want: Any) -> None:
    if got != want:
        problems.append(f"{what}: got {got!r}, expected {want!r}")


# the app's log, the way an app configures it
logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s %(message)s")
log = logging.getLogger("scenario")

# traces turn on before the SDK, like Node's --import: whatever starts before init waits for it
fita.tracing.start()
# a name that looks like a credential's and isn't one: the app lets it through (contract/redact.json, version 2)
fita.init(redact={"allow": ["token_count"]})

expect("flag before the rules", fita.flag("new-checkout", False), False)
expect("ready", fita.ready(5), True)


class GatewayError(Exception):
    pass


def charge() -> None:
    try:
        raise TimeoutError("database timeout")
    except TimeoutError as cause:
        raise GatewayError(f"gateway down {run}") from cause


# the user's work happens inside a request that the app itself receives
def app(environ: dict[str, Any], start_response: Any) -> list[bytes]:
    # the health probe, failing: even with an error, the routine does not become a trace (contract/routine.json)
    if environ["PATH_INFO"] == "/healthz":
        fita.info("health probed")
        start_response("503 Service Unavailable", [("content-type", "text/plain")])
        return [b""]
    # the request without an error: with a fraction of 0, it does not become a trace
    if environ["PATH_INFO"] == "/v1/stock":
        fita.info("stock checked")
        start_response("200 OK", [("content-type", "text/plain")])
        return [b""]
    with fita.with_user("u_4932"):
        expect("new-checkout", fita.flag("new-checkout", False), True)
        expect("internal-limit", fita.flag("internal-limit", False), True)
        fita.identify("u_4932", email="ana@example.com", company="Shop X")
        fita.track("purchased", {"revenue": 129.9, "order": 88231})
        fita.info(
            "charging order",
            {
                "order": 88231,
                "password": "must-not-leak",
                "cpf": "529.982.247-25",
                "prompt_tokens": 812,
                "hasPassword": True,
                "token_count": 3,
                "reset_token": 482913,
            },
        )
        log.info("order %d confirmed", 88231)
        # a structured logger's line: its own message, level and fields (contract/log-lines.json)
        log.info(json.dumps({"message": "payment queued", "severity": "warning", "gateway": "pix"}))
        # a span without an error inside the request with an error: it has to arrive with it, at a fraction of 0
        with trace.get_tracer("scenario").start_as_current_span("check stock"):
            pass
        try:
            charge()
        except GatewayError as err:
            ident = fita.capture_error(err, {"order": 88231})
            expect("error id", bool(ident and re.fullmatch(r"[0-9a-f]{32}", ident)), True)
        # two calls become a single point, with the sum
        for _ in range(2):
            fita.metric("orders.paid", 1, {"gateway": "pix", "password": "must-not-leak"}, type="counter")
        fita.metric("queue.emails", 7)
        fita.metric("charge.duration", 0.2, type="histogram", unit="s")
        start_response("502 Bad Gateway", [("content-type", "text/plain")])
        return [b""]


class Quiet(WSGIRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass


server = make_server("127.0.0.1", 0, fita.tracing.wsgi(app), handler_class=Quiet)
threading.Thread(target=server.serve_forever, daemon=True).start()
port = server.server_address[1]
# no proxy: the call goes to the machine itself
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def call(path: str) -> int:
    try:
        with opener.open(f"http://127.0.0.1:{port}{path}", timeout=10) as response:
            return int(response.status)
    except urllib.error.HTTPError as error:
        error.close()
        return int(error.code)


expect("the request answered", call("/v1/checkout?token=must-not-leak"), 502)
expect("the health probe answered", call("/healthz"), 503)
expect("the request without an error answered", call("/v1/stock"), 200)
server.shutdown()
server.server_close()

expect("close", fita.close(10), True)

if problems:
    sys.stderr.write("the scenario failed:\n" + "".join(f"  {p}\n" for p in problems))
    sys.exit(2)
