"""``fita-run``: runs the app with the SDK turned on from the environment, without touching the code.

::

    FITA_KEY=fita_br_sec_… fita-run python app.py
    fita-run gunicorn app:app
    fita-run celery -A tasks worker

Like ``opentelemetry-instrument``: the command puts at the front of ``PYTHONPATH`` a folder with a
``sitecustomize``, which Python runs at the startup of every Python process born from it (the app's and its
children, such as gunicorn's workers). It turns on traces (if the app has OpenTelemetry) and the SDK, all from
the environment (``FITA_KEY``, ``FITA_SERVICE``, ``FITA_ENV``…), before the app imports the rest; and then it
runs the ``sitecustomize`` the app already had, if any. The command is replaced by the app's (``exec``): the
exit code, the signals and the terminal are the app's own.

If the app's code also calls ``fita.init``, it only gets a warning: the configuration is the one from the
environment, the first one.
"""

from __future__ import annotations

import os
import shutil
import sys

USAGE = """usage: fita-run <command> [arguments...]

Runs the command with the Fita SDK turned on from the environment (FITA_KEY, FITA_SERVICE, FITA_ENV...),
without changing the app's code. For example: fita-run python app.py, fita-run gunicorn app:app.
"""


def boot_dir() -> str:
    """The folder with Fita's ``sitecustomize``."""
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), "_run")


def main(argv: list[str] | None = None) -> None:
    """The command: replaces this process with the app's. Exits with 64 on wrong usage, 127 when the command
    does not exist and 126 when it cannot run, like the shell."""
    args = list(sys.argv[1:] if argv is None else argv)
    if not args or args[0] in ("-h", "--help"):
        sys.stdout.write(USAGE)
        sys.exit(0 if args else 64)
    here = boot_dir()
    current = os.environ.get("PYTHONPATH", "")
    parts = [p for p in current.split(os.pathsep) if p and p != here]
    os.environ["PYTHONPATH"] = os.pathsep.join([here, *parts])
    program = args[0] if os.sep in args[0] or (os.altsep and os.altsep in args[0]) else shutil.which(args[0])
    if program is None:
        sys.stderr.write(f"fita-run: command not found: {args[0]}\n")
        sys.exit(127)
    try:
        os.execv(program, args)
    except FileNotFoundError:
        sys.stderr.write(f"fita-run: command not found: {args[0]}\n")
        sys.exit(127)
    except OSError as error:
        sys.stderr.write(f"fita-run: could not run {args[0]}: {error.strerror or error}\n")
        sys.exit(126)


if __name__ == "__main__":
    main()
