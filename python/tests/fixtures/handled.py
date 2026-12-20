# An app that handles its own errors decides: its hook stays in charge, and the SDK only sends.
import sys


def hook(kind, value, tb):
    sys.stderr.write(f"the app handled it its own way: {value}\n")


sys.excepthook = hook

import fita  # noqa: E402

fita.init()
raise ValueError("handled by the app")
