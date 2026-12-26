"""``with_user``, ``with_fields``, ``span`` and ``with_heartbeat``: as a block and as a decorator, around plain
code, coroutines, futures and generators, without leaking to whoever calls or consumes them."""

from __future__ import annotations

import asyncio
import concurrent.futures
import inspect
import json
import sys
import unittest
from collections.abc import AsyncIterator, Iterator
from typing import Any

from .support import Integration


class Around(Integration):
    options = {"metrics": "off"}

    def by_message(self) -> dict[str, dict[str, Any]]:
        return {log["message"]: log for log in self.logs()}

    def test_the_fields_add_up_and_the_inner_one_wins(self) -> None:
        c = self.client
        with c.with_fields({"order": 1, 7: "x"}, step="a"):
            with c.with_fields(step="b"):
                c.info("inside", own=1)
                c.info("wins", step="own")
            c.info("after")
        c.info("outside")
        logs = self.by_message()
        inside = logs["inside"]
        self.assertEqual((inside["order"], inside["7"], inside["step"], inside["own"]), (1, "x", "b", 1))
        self.assertEqual((logs["wins"]["step"], logs["after"]["step"]), ("own", "a"))
        self.assertNotIn("order", logs["outside"])

    def test_nobody_changes_nothing(self) -> None:
        c = self.client
        with c.with_user("u_1"):
            for nobody in (None, "", "None", "  "):
                with c.with_user(nobody):
                    c.info(f"still {nobody!r}")
        with c.with_user(None):
            c.info("alone")
        with c.with_user(0):
            c.info("zero")
        logs = self.by_message()
        self.assertEqual({logs[f"still {n!r}"]["user_id"] for n in (None, "", "None", "  ")}, {"u_1"})
        self.assertNotIn("user_id", logs["alone"])
        self.assertEqual(logs["zero"]["user_id"], "0")

    def test_the_same_block_may_be_used_again_even_inside_itself(self) -> None:
        c = self.client
        block = c.with_fields(n=1)
        with block:
            with block:
                c.info("inner")
            c.info("outer")
        with block:
            c.info("again")
        c.info("out")
        logs = self.by_message()
        self.assertEqual([logs[m].get("n") for m in ("inner", "outer", "again", "out")], [1, 1, 1, None])
        # an exit without an entry (a mistake of the app's) does nothing
        block.__exit__(None, None, None)

    def test_a_decorated_function_keeps_its_name_its_answer_and_its_kind(self) -> None:
        c = self.client

        @c.with_user("u_1")
        def plain(a: int, b: int = 2) -> int:
            """Adds."""
            c.info("plain")
            return a + b

        @c.with_user("u_2")
        async def coroutine() -> str:
            await asyncio.sleep(0)
            c.info("coroutine")
            return "done"

        self.assertEqual((plain(1), plain.__name__, plain.__doc__), (3, "plain", "Adds."))
        self.assertTrue(inspect.iscoroutinefunction(coroutine))
        self.assertEqual(asyncio.run(coroutine()), "done")
        c.info("outside")
        logs = self.by_message()
        self.assertEqual((logs["plain"]["user_id"], logs["coroutine"]["user_id"]), ("u_1", "u_2"))
        self.assertNotIn("user_id", logs["outside"])

    def test_a_plain_function_that_gives_a_coroutine_or_a_future(self) -> None:
        c = self.client

        async def later() -> str:
            await asyncio.sleep(0)
            c.info("later")
            return "ok"

        async def main() -> None:
            made = c.with_fields(n=1)(lambda: later())()
            c.info("between")
            self.assertEqual(await made, "ok")
            task = c.with_fields(n=2)(lambda: asyncio.ensure_future(later()))()
            self.assertIsInstance(task, asyncio.Future)
            self.assertEqual(await task, "ok")

        asyncio.run(main())
        logs = self.logs()
        self.assertEqual(
            [(log["message"], log.get("n")) for log in logs],
            [("between", None), ("later", 1), ("later", 2)],
        )

    def test_a_generator_is_inside_only_while_its_own_code_runs(self) -> None:
        c = self.client

        @c.with_fields(n=1)
        def rows() -> Iterator[int]:
            got = yield 1
            c.info("row", got=got)
            try:
                yield 2
            except KeyError:
                c.info("caught")
            yield 3
            return "end"

        self.assertTrue(inspect.isgeneratorfunction(rows))
        source = rows()
        self.assertEqual(next(source), 1)
        c.info("consumer")
        self.assertEqual(source.send("sent"), 2)
        self.assertEqual(source.throw(KeyError("x")), 3)
        with self.assertRaises(StopIteration) as stop:
            next(source)
        self.assertEqual(stop.exception.value, "end")
        logs = self.by_message()
        self.assertEqual((logs["row"]["n"], logs["row"]["got"], logs["caught"]["n"]), (1, "sent", 1))
        self.assertNotIn("n", logs["consumer"])

    def test_an_async_generator_too(self) -> None:
        c = self.client
        closed = []

        @c.with_fields(n=1)
        async def rows() -> AsyncIterator[int]:
            try:
                got = yield 1  # type: ignore[misc]
                c.info("row", got=got)
                try:
                    yield 2
                except KeyError:
                    c.info("caught")
                yield 3
            finally:
                closed.append(True)

        self.assertTrue(inspect.isasyncgenfunction(rows))

        async def main() -> None:
            source: Any = rows()
            self.assertEqual(await source.__anext__(), 1)
            c.info("consumer")
            self.assertEqual(await source.asend("sent"), 2)
            self.assertEqual(await source.athrow(KeyError("x")), 3)
            await source.aclose()
            self.assertEqual([n async for n in rows()], [1, 2, 3])

        asyncio.run(main())
        self.assertEqual(closed, [True, True])
        logs = self.logs()
        self.assertEqual([log.get("n") for log in logs if log["message"] == "consumer"], [None])
        self.assertEqual([log["n"] for log in logs if log["message"] in ("row", "caught")], [1, 1, 1])

    def test_an_error_caught_outside_still_says_who_and_what(self) -> None:
        c = self.client
        try:
            with c.with_user("u_1", email="ana@example.com"), c.with_fields(order=81):
                c.info("charging")
                raise ValueError("refused")
        except ValueError as error:
            c.capture_error(error, tries=2)
        [event] = self.errors(1)
        self.assertEqual(event["user"]["id"], "u_1")
        self.assertEqual(event["extra"], {"order": 81, "tries": 2})
        self.assertEqual([s["message"] for s in event["breadcrumbs"]["values"]], ["charging"])

    def test_an_error_that_takes_no_attribute_goes_without_the_user(self) -> None:
        class Closed(Exception):
            def __setattr__(self, name: str, value: object) -> None:
                raise AttributeError(name)

        try:
            with self.client.with_user("u_1"):
                raise Closed("x")
        except Closed as error:
            self.client.capture_error(error)
        self.assertNotIn("user", self.errors(1)[0])


class Heartbeats(Integration):
    options = {"metrics": "off", "release": "r1"}

    def beats(self, count: int) -> list[dict[str, Any]]:
        self.client.flush(3)
        bodies = [r.body.split("\n") for r in self.ingest.wait_for("/api/1/envelope/", count)]
        self.assertTrue(all(json.loads(lines[1]) == {"type": "check_in"} for lines in bodies))
        return sorted((json.loads(lines[2]) for lines in bodies), key=lambda b: str(b["monitor_slug"]))

    def test_by_hand(self) -> None:
        self.client.heartbeat("backup")
        self.client.heartbeat("report", "error", duration=1.23456)
        backup, report = self.beats(2)
        self.assertEqual((backup["status"], backup["environment"], backup["release"]), ("ok", "production", "r1"))
        self.assertNotIn("duration", backup)
        self.assertEqual((report["status"], report["duration"]), ("error", 1.235))

    def test_a_slug_that_won_t_do_warns_and_sends_nothing(self) -> None:
        self.client.heartbeat("")
        with self.client.with_heartbeat(None):  # type: ignore[arg-type]
            pass
        self.client.flush(1)
        self.assertEqual(self.ingest.at("/api/1/envelope/"), [])
        self.assertEqual(self.stderr.getvalue().count("heartbeat needs the heartbeat's slug"), 1)

    def test_how_each_job_went(self) -> None:
        c = self.client

        def failing() -> None:
            raise OSError("disk")

        async def lazy() -> str:
            await asyncio.sleep(0.02)
            return "ok"

        def leave(code: Any) -> None:
            sys.exit(code)

        with self.assertRaises(OSError):
            c.with_heartbeat("a-fails")(failing)()
        self.assertEqual(asyncio.run(c.with_heartbeat("b-async")(lazy)()), "ok")
        for slug, code in (("c-exit", 0), ("d-exit", 3)):
            with self.assertRaises(SystemExit):
                c.with_heartbeat(slug)(leave)(code)
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            c.with_heartbeat("e-future")(lambda: pool.submit(failing))()
            c.with_heartbeat("f-future")(lambda: pool.submit(int))()
        got = self.beats(6)
        self.assertEqual([b["status"] for b in got], ["error", "ok", "ok", "error", "error", "ok"])
        self.assertGreaterEqual(got[1]["duration"], 0.02)

    def test_a_cancelled_job_failed(self) -> None:
        async def main() -> None:
            task = self.client.with_heartbeat("job")(lambda: asyncio.ensure_future(asyncio.sleep(5)))()
            await asyncio.sleep(0)
            task.cancel()
            await asyncio.wait([task])

        asyncio.run(main())
        self.assertEqual(self.beats(1)[0]["status"], "error")


class Development(Integration):
    options = {"env": "development"}

    def test_a_heartbeat_is_only_announced(self) -> None:
        self.client.heartbeat("backup")
        self.assertIn("(development, not sent) check-in backup ok", self.stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
