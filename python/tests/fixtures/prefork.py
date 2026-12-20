# A server that turns the SDK on, adds something up and only then forks, like `gunicorn --preload`: the
# children share the socket, and each one serves through `wsgiref`. SIGTERM goes to the children, then the parent.
import os
import signal
import sys
from wsgiref.simple_server import WSGIRequestHandler, make_server

import fita
import fita.tracing

fita._client._metrics_interval = 0.3
fita.init(logging=False)
for _ in range(5):
    fita.metric("from.parent", 1, type="counter")


def app(environ, start_response):
    fita.metric("orders", 1, type="counter")
    body = str(os.getpid()).encode()
    start_response("200 OK", [("content-type", "text/plain")])
    return [body]


class Quiet(WSGIRequestHandler):
    def log_message(self, *args):
        pass


server = make_server("127.0.0.1", 0, fita.tracing.wsgi(app), handler_class=Quiet)
children = []
for _ in range(3):
    pid = os.fork()
    if pid == 0:
        server.serve_forever(poll_interval=0.02)
        os._exit(0)
    children.append(pid)

print(server.server_address[1], flush=True)


def stop(*_):
    for child in children:
        os.kill(child, signal.SIGTERM)
    for child in children:
        os.waitpid(child, 0)
    sys.exit(0)


signal.signal(signal.SIGTERM, stop)
while True:
    signal.pause()
