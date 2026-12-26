"""Children of ``multiprocessing``, which leave through ``os._exit``: what each one logged goes all the same."""

import multiprocessing
import warnings

import fita

warnings.simplefilter("ignore", DeprecationWarning)
fita.init(batch={"interval": 60})
fita.info("parent")


def work(n: int) -> None:
    fita.info(f"child {n}")


children = [multiprocessing.get_context("fork").Process(target=work, args=(n,)) for n in range(2)]
for child in children:
    child.start()
for child in children:
    child.join()
