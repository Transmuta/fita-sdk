"""The startup of ``fita-run``: Python runs this file before the app, because its folder is at the front of
``PYTHONPATH``. It turns on traces (if the app has OpenTelemetry) and the SDK from the environment, and then
runs the ``sitecustomize`` the app already had. Nothing here may keep the app from starting."""

import os
import sys


def _has_tracing() -> bool:
    try:
        import importlib.util

        return importlib.util.find_spec("opentelemetry.sdk") is not None
    except Exception:
        # without the opentelemetry package, find_spec of the submodule raises instead of returning None
        return False


def _start() -> None:
    try:
        import fita

        if _has_tracing():
            import fita.tracing

            fita.tracing.start()
        fita.init()
    except Exception as error:
        try:
            sys.stderr.write(f"[fita] fita-run did not turn the SDK on, and the app carries on: {error}\n")
        except Exception:
            pass


def _chain() -> None:
    """The ``sitecustomize`` of the app (or of the environment), which this one shadowed."""
    here = os.path.dirname(os.path.abspath(__file__))
    try:
        sys.path[:] = [p for p in sys.path if os.path.abspath(p or os.curdir) != here]
    except Exception:
        pass
    try:
        import importlib.machinery
        import importlib.util

        spec = importlib.machinery.PathFinder.find_spec("sitecustomize", sys.path)
        if spec is None or spec.loader is None:
            return
        module = importlib.util.module_from_spec(spec)
        sys.modules["sitecustomize"] = module
        spec.loader.exec_module(module)
    except Exception as error:
        try:
            sys.stderr.write(f"[fita] the app's sitecustomize failed: {error}\n")
        except Exception:
            pass


_start()
_chain()
