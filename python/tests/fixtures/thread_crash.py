# An error that escapes a thread is sent, and the process carries on to the end, with 0.
import threading

import fita

fita.init()


def work():
    raise RuntimeError("thread crash")


t = threading.Thread(target=work)
t.start()
t.join()
print("the process carried on")
