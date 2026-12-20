# An app that logs while the interpreter is shutting down: the ``__del__`` of an object in a cycle, like aiohttp's
# "Unclosed client session". On 3.10 and 3.11, starting a thread at that point never returns.
import logging

import fita

fita.init()


class Session:
    def __init__(self):
        self.me = self

    def __del__(self):
        logging.getLogger("app").warning("session not closed")
        fita.metric("sessions", 1)
        fita.track("end")
        fita.flag("new-checkout", False)
        fita.capture_error(ValueError("at the end"))
        fita.flush(5)
        print("__del__ finished", flush=True)


session = Session()
fita.info("before the end")
print("end of the script", flush=True)
