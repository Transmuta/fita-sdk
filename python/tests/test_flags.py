"""Evaluating a flag with malformed rules: what Fita does not send today, but which must not raise nor turn the
flag on for someone it should not. The right evaluation is in the contract (``test_contract``)."""

from __future__ import annotations

import unittest
from typing import Any

from fita._flags import bucket, cites_cohort, evaluate, text

from .test_client import EVERYONE, toggle


def rule(who: Any, **options: Any) -> dict[str, Any]:
    return {"who": who, "percent": 100, "split": {"on": 100}, **options}


class CrookedRules(unittest.TestCase):
    def variant(self, rules: Any, context: dict[str, Any] | None = None) -> str:
        return evaluate(toggle("f", rules), context or {"id": "u_1"})["variant"]

    def test_a_rule_without_what_it_needs_matches_nobody(self) -> None:
        crooked: list[Any] = [
            None,
            "everyone",
            rule(None),
            rule("everyone"),
            rule({"kind": "people"}),
            rule({"kind": "company"}),
            rule({"kind": "company", "value": ""}),
            rule({"kind": "property", "prop": "plan"}),
            rule({"kind": "device"}),
            rule({"kind": "cohort"}),
            rule({"kind": "made-up", "value": "x"}),
            rule({"kind": "everyone"}, percent="100"),
            rule({"kind": "everyone"}, percent=True),
            rule({"kind": "everyone"}, percent=float("nan")),
            rule({"kind": "everyone"}, split=None),
            rule({"kind": "everyone"}, split=["on"]),
        ]
        for one in crooked:
            with self.subTest(rule=one):
                self.assertEqual(self.variant([one]), "off")
                # and the good rule that comes after it still applies
                self.assertEqual(self.variant([one, EVERYONE]), "on")
        self.assertEqual(self.variant("none"), "off")

    def test_a_partial_share_needs_a_person(self) -> None:
        half = rule({"kind": "everyone"}, percent=99.9)
        self.assertEqual(evaluate(toggle("f", [half]), {})["variant"], "off")

    def test_the_cohort_that_came_alone_counts_as_a_list(self) -> None:
        vip = rule({"kind": "cohort", "value": "vip"})
        self.assertEqual(self.variant([vip], {"id": "u_1", "cohorts": "vip"}), "on")
        self.assertEqual(self.variant([vip], {"id": "u_1", "cohorts": ["other", 3]}), "off")
        self.assertTrue(cites_cohort(toggle("f", [vip])))
        self.assertFalse(cites_cohort(toggle("f", [vip], on=False)))

    def test_half_an_emoji_in_the_id_falls_in_the_bucket_of_the_replacement(self) -> None:
        self.assertEqual(bucket("f", "u\ud83d"), bucket("f", "u�"))

    def test_the_limits_of_a_number_as_text(self) -> None:
        for value, expected in ((0.0, "0"), (-0.0, "0"), (1.5e300, "1.5e+300"), (1234567890.5, "1234567890.5")):
            self.assertEqual(text(value), expected)


if __name__ == "__main__":
    unittest.main()
