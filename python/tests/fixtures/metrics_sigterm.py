# SIGTERM without an app handler: the SDK sends the open period and raises the signal again.
import os
import signal

import fita

fita.init()
fita.metric("orders", 1, type="counter")
fita.metric("orders", 1, type="counter")
os.kill(os.getpid(), signal.SIGTERM)
signal.pause()
