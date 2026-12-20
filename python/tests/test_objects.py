"""An object the app turns into text, or passes in place of it: the password inside does not leave through any
door (the log, ``logging``, the error, the event, the metric). The rule for the text is in the contract."""

from __future__ import annotations

import collections
import dataclasses
import enum
import logging
from typing import Any

from fita._redact import make_policy, redact

from .test_client import Base

SECRET = "s3cret-stays-in"


@dataclasses.dataclass
class Login:
    id: int
    senha: str


class Key(enum.Enum):
    MAIN = SECRET


Pair = collections.namedtuple("Pair", ["senha", "id"])


class Objects(Base):
    def sent(self) -> str:
        """Everything that reached the ingest, on every route, without the password."""
        assert self.client is not None
        self.assertTrue(self.client.close(3))
        everything = "\n".join(request.body for request in self.ingest.received)
        self.assertNotIn(SECRET, everything)
        return everything

    def test_passed_as_the_message(self) -> None:
        c = self.start()
        # only field redaction hides the last two: as text, the name has a space, and the value a comma
        for value in (
            {"senha": SECRET, "order": 1},
            [{"senha": SECRET}],
            ({"a": {"senha": SECRET}},),
            Login(1, SECRET),
            Pair(SECRET, 1),
            Key.MAIN,
            {"my senha": SECRET},
            {"senha": ("x", SECRET)},
        ):
            c.info(value)  # type: ignore[arg-type]
        self.sent()
        messages = [log["message"] for log in self.ingest.items("/v1/logs")]
        self.assertEqual(messages[0], "{'senha': '[redacted]', 'order': 1}")
        self.assertEqual(messages[1], "[{'senha': '[redacted]'}]")
        self.assertEqual(messages[3], "Login(id=1, senha='[redacted]')")
        self.assertEqual(messages[4], "Pair(senha='[redacted]', id=1)")
        self.assertEqual(len(messages), 8)

    def test_written_in_the_message_and_in_a_field(self) -> None:
        c = self.start()
        c.info("login " + str({"senha": SECRET, "id": 7}), body=repr(Login(1, SECRET)), items=[f"senha='{SECRET}'"])
        self.sent()
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual(log["message"], "login {'senha': '[redacted]', 'id': 7}")
        self.assertEqual(log["body"], "Login(id=1, senha='[redacted]')")

    def test_by_the_standard_logging(self) -> None:
        self.start(logging=True)
        log = logging.getLogger("shop.objects")
        log.warning({"senha": SECRET})
        log.warning({"my senha": SECRET})
        log.warning("body %s", {"senha": SECRET})
        log.warning("body %s", {"a": {"senha": SECRET}})
        log.warning("bodies %s and %s", {"senha": SECRET}, Login(1, SECRET))
        self.sent()
        messages = [log["message"] for log in self.ingest.items("/v1/logs")]
        self.assertEqual(messages[0], "{'senha': '[redacted]'}")
        self.assertEqual(messages[4], "bodies {'senha': '[redacted]'} and Login(id=1, senha='[redacted]')")
        self.assertEqual(len(messages), 5)

    def test_in_an_error(self) -> None:
        c = self.start()
        c.capture_error(ValueError({"senha": SECRET}))
        c.capture_error(KeyError("failed " + repr({"senha": SECRET})))
        c.capture_error({"my senha": SECRET, "id": 7})
        try:
            raise RuntimeError("from outside") from ValueError(Login(1, SECRET))
        except RuntimeError as error:
            c.capture_error(error)
            c.error("with the error in a field", error=error.__cause__)
        everything = self.sent()
        self.assertEqual(len(self.ingest.at("/api/1/envelope/")), 4)
        self.assertIn("\"value\":\"{'senha': '[redacted]'}\"", everything)
        self.assertIn('"value":"{\\"my senha\\": \\"[redacted]\\", \\"id\\": 7}"', everything)

    def test_in_an_event_and_in_a_metric(self) -> None:
        c = self.start(metrics="app")
        text = str({"senha": SECRET})
        c.track(text, {"body": text})
        c.metric(text, 1, {"body": text})
        self.sent()
        self.assertTrue(self.ingest.at("/v1/events"))
        self.assertTrue(self.ingest.at("/v1/metrics"))

    def test_the_options_of_redact_decide_in_the_text_too(self) -> None:
        c = self.start(redact={"fields": ["enrollment"], "allow": ["cpf"]})
        c.info('{"enrollment":"123","cpf":"456"}')
        self.sent()
        [log] = self.ingest.items("/v1/logs")
        self.assertEqual(log["message"], '{"enrollment":"[redacted]","cpf":"456"}')

    def test_a_namedtuple_in_a_field_keeps_its_shape_without_the_secret(self) -> None:
        self.assertEqual(redact({"pair": Pair(SECRET, 1)}, make_policy()), {"pair": ["[redacted]", 1]})


class ManyFields(Base):
    def test_the_ceiling_is_of_the_app_s_fields_and_never_cuts_the_log_s_own(self) -> None:
        from .test_client import EVERYONE, toggle

        self.ingest.rules = [toggle("new", [EVERYONE])]
        c = self.start(release="v9")
        self.assertTrue(c.ready(3))
        fields: dict[str, Any] = {f"field_{i}": i for i in range(250)}
        with c.with_user("u_1"):
            c.flag("new", False)
            # a name that belongs to the SDK: the SDK wins, as always
            c.warn("many", {**fields, "level": "from the app", "service": "from the app"})
        self.assertTrue(c.flush(3))
        [log] = self.ingest.items("/v1/logs")
        own = {k: v for k, v in log.items() if not k.startswith("field_")}
        self.assertTrue(own.pop("dt"))
        self.assertEqual(
            own,
            {
                "message": "many",
                "level": "warn",
                "service": "checkout",
                "env": "production",
                "release": "v9",
                "user_id": "u_1",
                "flag.new": "on",
            },
        )
        self.assertEqual([k for k in log if k.startswith("field_")], [f"field_{i}" for i in range(200)])
