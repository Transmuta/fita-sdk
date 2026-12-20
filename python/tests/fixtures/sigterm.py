# SIGTERM without an app handler: the SDK sends what is left and the process ends by the signal.
import time

import fita

fita.init()
fita.info("before the signal")
print("ready", flush=True)
# waits in pieces, as a server does: Python only runs the handler between one and the next
for _ in range(300):
    time.sleep(0.1)
