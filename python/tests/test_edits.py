"""What two rules leave of the same text, when one takes whole pieces out of it before the other reads it."""

from __future__ import annotations

import unittest
from collections.abc import Callable

from fita._edits import Edit, blank_hidden, hide_any, keep_both
from fita._redact import make_policy, redact_text

HIDDEN = "[redacted]"
POLICY = make_policy({"patterns": False})


def cut(piece: str, instead: str = HIDDEN, whole: bool = False) -> Callable[[str], list[Edit]]:
    def rule(text: str) -> list[Edit]:
        at = text.find(piece)
        return [Edit(at, at + len(piece), instead, whole)] if at >= 0 else []

    return rule


def hiding(*pieces: str) -> Callable[..., str]:
    def others(text: str, _found: bool = True) -> str:
        for piece in pieces:
            text = text.replace(piece, HIDDEN)
        return text

    return others


class EditsTest(unittest.TestCase):
    def test_no_piece_reads_the_text_once(self) -> None:
        read: list[str] = []
        self.assertEqual(keep_both("a ana", cut("x"), lambda text, _found: read.append(text) or "b"), "b")
        self.assertEqual(read, ["a ana"])

    def test_what_each_reading_hides_is_hidden(self) -> None:
        cases = [
            # only the first reading sees it, before and after the piece, and with one of another size in its place
            ("a ana {x} b", cut("{x}"), hiding("ana {x} b"), "a [redacted]"),
            ("é ana {x} bia c", cut("{x}", "{long}"), lambda t, _found: hiding("ana", "bia")(t) if "{x}" in t else t,
             "é [redacted] {long} [redacted] c"),
            # only the second
            ("a ana {x} b", cut("{x}"), lambda t, _found: t if "{x}" in t else hiding("ana")(t),
             "a [redacted] [redacted] b"),
            # inside the piece, and across where it starts and where it ends
            ("a {ana} b", cut("{ana}", "{?}"), hiding("ana"), "a {?} b"),
            ("a {ana} b", cut("{ana}", "{?}"), hiding("a {an"), "[redacted]{?} b"),
            ("a {ana} b c", cut("{ana}", "{?}"), hiding("na} b"), "a {?}[redacted] c"),
            ("a {ana} b c", cut("{ana}", "{?}", whole=True), hiding("na} b"), "a {?} b c"),
        ]  # fmt: skip
        for text, rule, others, expected in cases:
            self.assertEqual(keep_both(text, rule, others), expected, text)

    def test_another_text_goes_whole_but_for_its_colours(self) -> None:
        self.assertEqual(keep_both("a {x} b", cut("{x}"), lambda t, _found: t.upper()), HIDDEN)
        plain = hiding("ana")
        coloured = "\x1b[1ma\x1b[0m {x} ana"
        self.assertEqual(
            keep_both(coloured, cut("{x}"), lambda t, _found: plain(t.replace("\x1b[1m", ""))),
            "a [redacted] [redacted]",
        )

    def test_a_colour_inside_another_is_not_read_again_for_each(self) -> None:
        reads: list[str] = []
        text = "{x}" + "\x1b" * 2000 + "[0m" * 2000
        self.assertEqual(keep_both(text, cut("{x}"), lambda t, _found: reads.append(t) or "another"), HIDDEN)
        self.assertEqual(len(reads), 2)

    def test_what_any_reading_hides_is_hidden(self) -> None:
        def read(text: str) -> list[tuple[str, str]]:
            blank = text.replace("up", "xx")
            return [(text, hiding("ana")(text)), (blank, hiding("na bi")(blank))]

        self.assertEqual(hide_any("up ana bia", read), "up [redacted]a")
        coloured = "\x1b[1ma\x1b[0m ana"
        self.assertEqual(hide_any(coloured, lambda t: [(t, hiding("ana")(t.replace("\x1b[0m", "")))]), "a [redacted]")
        self.assertEqual(hide_any("ana", lambda t: [(t, t), (t, "bia")]), HIDDEN)

    def test_what_a_rule_hides_is_blank(self) -> None:
        self.assertEqual(blank_hidden("é ana b 41", "é [redacted] b [redacted]"), "é xxx b xx")
        for text in ("a [redacted]", "a b"):
            self.assertEqual(blank_hidden(text, text), text)
        self.assertEqual(blank_hidden("a b", "another"), "a b")

    def test_a_command_log_beside_another(self) -> None:
        query = "QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana'"
        for lead in ("CMD x - [find shop ", 'Command started find shop {"a": "bia"} ', 'Command started a b {"a": '):
            for text in (f"{lead}{query}", f"{query} {lead}", f"{query}\n{lead}{query}"):
                self.assertNotRegex(redact_text(text, POLICY), "ana|bia", text)


if __name__ == "__main__":
    unittest.main()
