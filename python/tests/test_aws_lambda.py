"""The wrapper for an AWS Lambda handler."""

from __future__ import annotations

import unittest
from typing import Any
from unittest import mock

from fita.aws_lambda import wrap_handler

from .support import Integration


class Lambda(Integration):
    options = {"batch": {"interval": 60}, "metrics": "off"}

    def test_each_invocation_is_apart_and_sent_before_the_answer(self) -> None:
        c = self.client

        @wrap_handler
        def handler(event: Any, context: Any) -> int:
            """Charges."""
            c.info(f"step {event}")
            if event == 2:
                raise ValueError("refused")
            return int(event) + 1

        self.assertEqual((handler(1, None), handler.__name__, handler.__doc__), (2, "handler", "Charges."))
        self.assertEqual([log["message"] for log in self.ingest.items("/v1/logs")], ["step 1"])
        with self.assertRaisesRegex(ValueError, "refused"):
            handler(2, mock.Mock(function_name="charge"))
        self.assertEqual(len(self.ingest.at("/api/1/envelope/")), 1)
        [event] = self.errors(1)
        self.assertEqual(event["transaction"], "charge")
        self.assertEqual(event["exception"]["values"][-1]["mechanism"], {"type": "aws-lambda", "handled": False})
        self.assertEqual([s["message"] for s in event["breadcrumbs"]["values"]], ["step 2"])
        self.assertIsNone(c._scopes.context)

    def test_without_init_the_handler_just_runs(self) -> None:
        self.client.close(0)
        self.assertEqual(wrap_handler(lambda event, context: event)(7, None), 7)


if __name__ == "__main__":
    unittest.main()
