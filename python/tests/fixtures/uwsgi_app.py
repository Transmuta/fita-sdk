"""What uWSGI does with an app: loads it in the master, forks, and says to each worker
that it was born. The module ``uwsgi`` here stands for the one that only exists inside it."""

import os
import sys
import threading
import types

uwsgi = types.ModuleType("uwsgi")
born = {"worker": 0, "respawns": 1}
uwsgi.worker_id = lambda: born["worker"]
uwsgi.mule_id = lambda: 0
uwsgi.workers = lambda: [{"respawn_count": born["respawns"]}]
uwsgi.opt = {b"enable-threads": True} if "threads" in sys.argv else {}
sys.modules["uwsgi"] = uwsgi

import fita  # noqa: E402

fita.init(logging=False)
fita.info("boot")
print("ready", fita.ready(5), "threads", threading.active_count(), flush=True)
for worker, respawns in ((1, 1), (2, 1), (1, 2)):
    if os.fork() == 0:
        born.update(worker=worker, respawns=respawns)
        uwsgi.post_fork_hook()
        fita.info("hit", worker=worker)
        fita.flush(5)
        print("flag", fita.flag("new", False), flush=True)
        os._exit(0)
    os.wait()
# the master ends without sending what the first worker already did
os._exit(0)
