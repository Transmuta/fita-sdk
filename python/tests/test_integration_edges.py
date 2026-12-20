"""The integrations when something goes wrong, or with the SDK off: the app's request and task come out the
same. The integrations against the real libraries are in each one's tests."""

from __future__ import annotations

import asyncio
import importlib.util
import unittest
from typing import Any
from unittest import mock

import fita.celery
import fita.django
import fita.flask
import fita.rq
import fita.starlette
from fita import _requests

from .support import Integration

HAS_DJANGO = importlib.util.find_spec("django") is not None
HAS_FLASK = importlib.util.find_spec("flask") is not None


class Person:
    """A logged-in user, with whatever attributes the test gives."""

    is_authenticated = True

    def __init__(self, **attributes: Any) -> None:
        self.__dict__.update(attributes)


class Signal:
    """A blinker or Celery signal: it only keeps whoever listens."""

    def __init__(self) -> None:
        self.receivers: list[Any] = []

    def connect(self, receiver: Any, weak: bool) -> None:
        self.receivers.append(receiver)

    def disconnect(self, receiver: Any) -> None:
        self.receivers.remove(receiver)

    def send(self, **data: Any) -> None:
        for receiver in list(self.receivers):
            receiver(sender=None, **data)


class Celery(Integration):
    def signals(self) -> Any:
        names = ("task_failure", "after_setup_logger", "worker_process_shutdown", "worker_shutdown")
        signals = mock.Mock(**{name: Signal() for name in names})
        self.undo = fita.celery._connect(self.client, signals)
        return signals

    def test_a_failure_without_an_exception_or_a_name(self) -> None:
        signals = self.signals()
        signals.task_failure.send(exception="not an error")
        signals.task_failure.send(exception=ValueError("no name"))
        [event] = self.errors(1)
        self.assertNotIn("transaction", event)
        self.assertNotIn("celery.task", event["tags"])
        self.undo()
        self.assertEqual(signals.task_failure.receivers, [])

    def test_a_defect_of_ours_does_not_reach_the_worker(self) -> None:
        signals = self.signals()
        # the client in this test does not turn logging on: there is no handler to put back
        signals.after_setup_logger.send()
        with (
            mock.patch.object(self.client, "_capture_unhandled", side_effect=RuntimeError("defect")),
            mock.patch.object(self.client, "flush", side_effect=RuntimeError("defect")),
            mock.patch.object(self.client, "_logging_hook", mock.Mock(**{"ensure.side_effect": RuntimeError})),
        ):
            signals.task_failure.send(exception=ValueError("x"))
            signals.after_setup_logger.send()
            signals.worker_shutdown.send()


class Rq(Integration):
    def test_a_job_without_a_name_still_goes(self) -> None:
        class Job:
            id = "j1"
            origin = "default"

            @property
            def func_name(self) -> str:
                raise ValueError("the job does not open")

        error = ValueError("crashed")
        fita.rq.exception_handler(Job(), ValueError, error, None)
        [event] = self.errors(1)
        self.assertEqual(event["extra"], {"job_id": "j1", "queue": "default"})
        self.assertNotIn("transaction", event)

    def test_a_defect_of_ours_does_not_reach_the_worker(self) -> None:
        class Base:
            handlers: list[Any] = []

            def push_exc_handler(self, handler: Any) -> None:
                self.handlers.append(handler)

            def perform_job(self, job: str) -> str:
                return f"did {job}"

        class Worker(fita.rq._Fita, Base):
            pass

        with mock.patch("fita.rq.current_client", side_effect=RuntimeError("defect")):
            self.assertEqual(Worker().perform_job("j1"), "did j1")
            fita.rq.exception_handler(None, ValueError, ValueError("x"), None)

    def test_a_name_the_module_does_not_have(self) -> None:
        with self.assertRaisesRegex(AttributeError, "Laborer"):
            _ = fita.rq.Laborer  # type: ignore[attr-defined]


class Starlette(Integration):
    def user(self, user: Any) -> str | None:
        return fita.starlette._user_id({"user": user})

    def test_the_first_id_the_person_has(self) -> None:
        class Simple(Person):
            """Starlette's ``BaseUser`` raises for what the app did not write."""

            @property
            def identity(self) -> str:
                raise NotImplementedError

        self.assertEqual(self.user(Simple(pk=7)), "7")
        self.assertEqual(self.user(Simple(id="", username="ana")), "ana")
        self.assertIsNone(self.user(Simple()))
        self.assertIsNone(self.user(None))
        self.assertIsNone(self.user(mock.Mock(is_authenticated=False, id=7)))
        self.assertIsNone(fita.starlette._user_id(None))

    def test_off_the_request_passes_straight(self) -> None:
        seen: list[Any] = []

        async def app(scope: Any, receive: Any, send: Any) -> None:
            seen.append(scope["type"])

        middleware = fita.starlette.FitaMiddleware(app, client=self.client)
        self.client.close(0.5)
        for kind in ("http", "lifespan"):
            asyncio.run(middleware({"type": kind}, None, None))
        self.assertEqual(seen, ["http", "lifespan"])


class Route(unittest.TestCase):
    def test_a_router_that_breaks_gives_no_route(self) -> None:
        class Broken:
            @property
            def path_format(self) -> str:
                raise RuntimeError("the app's router")

            path = "/orders/{id}"

        self.assertEqual(_requests.asgi_route({"route": Broken()}), "/orders/{id}")
        self.assertIsNone(_requests.asgi_route({"route": None, "fastapi": 3}))
        self.assertIsNone(_requests.asgi_route(None))


class Measures(Integration):
    def test_the_response_of_another_version_ends_the_measure_right_away(self) -> None:
        holder: dict[str, Any] = {}
        measure = _requests.begin(self.client, holder, "GET")
        assert measure is not None
        # a request already being measured does not get another measurement
        self.assertIsNone(_requests.begin(self.client, holder, "GET"))
        self.assertIsNone(_requests.begin(self.client, "not a dictionary", "GET"))
        with mock.patch.object(self.client, "_measured") as measured:
            _requests.end_with(measure, None)
            measure.end()
        measured.assert_called_once()

    def test_the_wsgi_app_with_a_crooked_status_goes_without_it(self) -> None:
        def app(environ: Any, start_response: Any) -> Any:
            start_response("crooked", [])
            return [b"ok"]

        start = mock.Mock()
        with mock.patch.object(self.client, "_measured") as measured:
            self.assertEqual(_requests.wsgi_call(self.client, app, {"REQUEST_METHOD": "GET"}, start), [b"ok"])
        start.assert_called_once_with("crooked", [])
        self.assertNotIn("http.response.status_code", measured.call_args.args[2])

    def test_the_body_of_the_app_is_closed_even_if_it_breaks(self) -> None:
        class Body:
            def __iter__(self) -> Any:
                return iter([b"a"])

            def close(self) -> None:
                raise RuntimeError("from the app")

        measure = mock.Mock()
        with self.assertRaisesRegex(RuntimeError, "from the app"):
            _requests._Body(Body(), measure).close()
        measure.end.assert_called_once_with()


@unittest.skipUnless(HAS_DJANGO, "without Django")
class Django(Integration):
    def test_the_person_the_app_loaded(self) -> None:
        def request(**attributes: Any) -> Any:
            return Person(**attributes)

        from django.utils.functional import SimpleLazyObject

        lazy = SimpleLazyObject(lambda: Person(pk=7))
        # nobody has read it yet: the SDK does not run the app's query
        self.assertIsNone(fita.django._user_id(request(user=lazy)))
        _ = lazy.pk
        self.assertEqual(fita.django._user_id(request(user=lazy)), "7")
        self.assertEqual(fita.django._user_id(request(user=Person(pk=8))), "8")
        self.assertIsNone(fita.django._user_id(request(user=Person())))
        self.assertIsNone(fita.django._user_id(request()))

    def test_a_request_without_a_route(self) -> None:
        class Broken:
            @property
            def resolver_match(self) -> Any:
                raise RuntimeError("defect")

        self.assertIsNone(fita.django._route(Broken()))
        self.assertIsNone(fita.django._route(None))

    def test_off_the_middleware_passes_straight(self) -> None:
        async def view(request: Any) -> str:
            return f"async {request}"

        self.client.close(0.5)
        self.assertEqual(fita.django.FitaMiddleware(lambda request: f"sync {request}")("r"), "sync r")
        self.assertEqual(asyncio.run(fita.django.FitaMiddleware(view)("r")), "async r")

    def test_a_defect_of_ours_does_not_reach_the_500_of_the_app(self) -> None:
        signal = mock.Mock()
        signal.disconnect.side_effect = RuntimeError("defect")
        undo = fita.django._connect(self.client, mock.Mock(got_request_exception=signal))
        receiver = signal.connect.call_args.args[0]
        receiver()
        with mock.patch.object(self.client, "_capture_unhandled", side_effect=RuntimeError("defect")):
            try:
                raise ValueError("from the app")
            except ValueError:
                receiver(request=None)
        undo()
        self.assertEqual(self.errors(), [])


@unittest.skipUnless(HAS_FLASK, "without Flask")
class Flask(Integration):
    def signals(self, client: Any = None) -> fita.flask._Signals:
        return fita.flask._Signals(client or self.client)

    def environ(self) -> Any:
        import flask

        return flask.Flask(__name__).test_request_context("/x")

    def test_a_defect_of_ours_does_not_reach_the_request(self) -> None:
        signals = self.signals()
        with (
            self.environ(),
            mock.patch.object(self.client, "_enter_request", side_effect=RuntimeError("defect")),
            mock.patch.object(self.client, "_capture_unhandled", side_effect=RuntimeError("defect")),
        ):
            signals.started(None)
            signals.failed(None, exception=ValueError("x"))
            # nothing was opened: there is nothing to close
            signals.finished(None, response=None)
            signals.torn_down(None)

    def test_the_request_of_another_client_is_not_ours_to_close(self) -> None:
        ours = self.signals()
        with self.environ():
            ours.started(None)
            state = fita.flask._current.get()
            assert state is not None
            other = self.signals(mock.Mock())
            other.finished(None, response=mock.Mock(status_code=200))
            other.torn_down(None)
            self.assertIs(fita.flask._current.get(), state)
            self.assertIsNone(state.status)
            ours.torn_down(None)
            self.assertIsNone(fita.flask._current.get())

    def test_a_response_whose_close_list_breaks_ends_the_measure(self) -> None:
        signals = self.signals()
        with self.environ(), mock.patch.object(_requests, "end_with", side_effect=RuntimeError("defect")):
            signals.started(None)
            with mock.patch.object(self.client, "_measured") as measured:
                signals.finished(None, response=mock.Mock(status_code=200))
                measured.assert_called_once()
            signals.torn_down(None)

    def test_off_nothing_opens(self) -> None:
        self.client.close(0.5)
        with self.environ():
            self.signals().started(None)
            self.assertIsNone(fita.flask._current.get())

    def test_the_teardown_in_another_context_still_forgets_the_request(self) -> None:
        signals = self.signals()
        with self.environ():
            signals.started(None)
            state = fita.flask._current.get()
            assert state is not None
            state.own = None
            signals.torn_down(None)
        self.assertIsNone(fita.flask._current.get())


if __name__ == "__main__":
    unittest.main()
