# SIGTERM with an app handler: the app decides, and the SDK does not replace the handler.
import os
import signal
import sys
import time


def bye(signum, frame):
    os.write(1, b"the app left its own way\n")
    sys.exit(3)


signal.signal(signal.SIGTERM, bye)

import fita  # noqa: E402 (after the app's handler, which is what is being tested)

fita.init()
fita.info("before the signal")
print("ready", flush=True)
# waits in pieces, as a server does: Python only runs the handler between one and the next
for _ in range(300):
    time.sleep(0.1)
