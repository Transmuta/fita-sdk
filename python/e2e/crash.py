"""The error that escapes unhandled (``e2e/README.md``): the process has to exit with 1, and the error has to
arrive. ``fita-run`` turns the SDK on (``e2e/python.sh``), without a line of Fita here: that is what proves the
command turns everything on from the environment."""

from __future__ import annotations

import os


def process() -> None:
    raise TypeError(f"unhandled crash {os.environ.get('FITA_RELEASE', '')}")


process()
