"""Tests for the Python development tools: python -m unittest discover -s tests -p "test_*.py"

tools/bb_check.py must judge every fixture in tests/fixtures exactly as
extension/bb/grid.lua does (tests/e2e.lua runs the same fixtures through the
Lua side), and tools/fake_assistant.py must hold up its end of the shared
folder exchange. Nothing here needs Aseprite: where the extension's side of an
exchange is needed, a thread plays it by the rules in docs/PROTOCOL.md.
"""

import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS = os.path.join(ROOT, "tools")
FIXTURES = os.path.join(ROOT, "tests", "fixtures")
sys.path.insert(0, TOOLS)

import fake_assistant  # noqa: E402
import bb_check  # noqa: E402

CODES = ["not-json", "no-options", "bad-option", "frames-count", "bad-frame", "rows-count",
         "row-length", "bad-symbol", "bad-base", "bad-run"]
PALETTE = [["A", "#1a1c2c"], ["B", "#5d275d"], ["C", "#b13e53"], ["D", "#ef7d57"], ["E", "#ffcd75"]]
LANTERN = ["..AA..", ".ABBA.", ".ABBA.", "..AA.."]


def make_request(stage, width=16, height=16, **changes):
    frames = changes.get("frames", 1)
    request = {
        "protocol": 1, "id": "0001-" + stage, "session": "20261214-081502-4821", "step": stage,
        "stage": stage, "width": width, "height": height, "frames": frames, "options": 2,
        "palette": PALETTE, "subject": "a paper lantern", "style": "clean, chunky", "title": "",
        "note": "", "shape": False, "reference": False, "current": [False] * frames,
        "locked": [False] * frames, "pinned": [False] * frames, "only": False,
    }
    request.update(changes)
    return request


def small(stage="colour", **changes):
    return make_request(stage, 6, 4, **changes)


def codes(errors):
    return [error["code"] for error in errors]


def load_fixtures():
    fixtures = []
    for path in sorted(glob.glob(os.path.join(FIXTURES, "*.json"))):
        with open(path, encoding="utf-8") as handle:
            fixtures.append(json.load(handle))
    return fixtures


def drawn(request, **how):
    """The fake assistant's reply to a request, checked and resolved to full grids."""
    reply = fake_assistant.build_reply(request, **how)
    result, errors = bb_check.validate(request, reply)
    if result is None:
        raise AssertionError(
            "%s reply refused: %s" % (request["stage"], bb_check.error_lines(errors)))
    return reply, result


def filled(rows):
    return {(x, y) for y, row in enumerate(rows) for x, symbol in enumerate(row) if symbol != "."}


class FixtureTests(unittest.TestCase):
    def test_the_fixtures_cover_every_code(self):
        fixtures = load_fixtures()
        self.assertGreaterEqual(len(fixtures), 16)
        seen = {code for fixture in fixtures for code in fixture["expect"].get("codes", [])}
        self.assertEqual(seen, set(CODES))
        self.assertTrue(any(fixture["expect"]["ok"] for fixture in fixtures))

    def check(self, fixture, reply):
        result, errors = bb_check.validate(fixture["request"], reply)
        expect = fixture["expect"]
        if expect["ok"]:
            self.assertEqual(errors, [])
            self.assertEqual(len(result["options"]), expect["options"])
            for option in result["options"]:
                self.assertEqual(len(option["frames"]), fixture["request"]["frames"])
                for rows in option["frames"]:
                    self.assertEqual([len(row) for row in rows],
                                     [fixture["request"]["width"]] * fixture["request"]["height"])
            # Where a fixture pins the labels or the resolved grids, they must match too.
            if "labels" in expect:
                self.assertEqual([option["label"] for option in result["options"]], expect["labels"])
            if "frames" in expect:
                self.assertEqual([option["frames"] for option in result["options"]], expect["frames"])
        else:
            self.assertIsNone(result)
            self.assertEqual(codes(errors), expect["codes"])
            # One line per error, then at most one line counting those past the cap.
            self.assertEqual(bb_check.error_lines(errors)[:len(errors)],
                             [error["message"] for error in errors])
            if "messages" in expect:
                self.assertEqual(bb_check.error_lines(errors), expect["messages"])

    def test_every_fixture_gets_the_expected_verdict(self):
        for fixture in load_fixtures():
            with self.subTest(fixture["name"]):
                self.check(fixture, fixture["reply"])

    def test_a_reply_object_written_out_as_text_is_judged_the_same(self):
        for fixture in load_fixtures():
            if not isinstance(fixture["reply"], str):
                with self.subTest(fixture["name"]):
                    self.check(fixture, json.dumps(fixture["reply"], indent=1))


class ValidatorTests(unittest.TestCase):
    def refused(self, request, reply):
        result, errors = bb_check.validate(request, reply)
        self.assertIsNone(result)
        return errors

    def accepted(self, request, reply):
        result, errors = bb_check.validate(request, reply)
        self.assertEqual(errors, [])
        return result

    def test_messages_read_as_the_protocol_document_shows_them(self):
        tall = ["." * 32] * 32
        big = make_request("motion", 32, 32, frames=1, options=2)
        four = make_request("motion", 32, 32, frames=4, current=[False] * 4)
        two = make_request("motion", 32, 32, frames=2, current=[False] * 2)
        long_row = tall[:6] + ["." * 33] + tall[7:]
        odd_row = tall[:6] + ["." * 31 + "x"] + tall[7:]
        cases = [
            (big, "no JSON here", "reply.json is not valid JSON"),
            (big, {"options": []}, '"options" is missing or empty'),
            (big, {"options": [{"frames": [tall]}, {"label": "words only"}]},
             'option 2 has no "frames" list'),
            (four, {"options": [{"frames": [tall, tall, tall]}]}, "option 1: 3 frames, expected 4"),
            (two, {"options": [{"frames": [tall, 7]}]},
             'option 1, frame 2: not a grid, a change list or "keep"'),
            (big, {"options": [{"frames": [tall[:31]]}]}, "option 1, frame 1: 31 rows, expected 32"),
            (big, {"options": [{"frames": [long_row]}]},
             "option 1, frame 1, row 7: 33 symbols, expected 32"),
            (big, {"options": [{"frames": [odd_row]}]},
             'option 1, frame 1, row 7: symbol "x" is not in the palette'),
            (two, {"options": [{"frames": [tall, {"from": "reference", "runs": []}]}]},
             'option 1, frame 2: there is no "reference" to change from'),
            (two, {"options": [{"frames": [tall, {"from": "current",
                                                  "runs": [[0, 0, "A"], [1, 1, "B"], [31, 0, "AB"]]}]}]},
             "option 1, frame 2, run 3: leaves the canvas"),
            (two, {"options": [{"frames": [tall, {"from": "sideways", "runs": []}]}]},
             'option 1, frame 2: "from" must be "current" or "reference"'),
            (two, {"options": [{"frames": [tall, {"from": "current", "runs": [[0, "0", "A"]]}]}]},
             'option 1, frame 2, run 1: must be [x, y, "SYMBOLS"]'),
        ]
        for request, reply, message in cases:
            with self.subTest(message):
                self.assertEqual(bb_check.error_lines(self.refused(request, reply)), [message])

    def test_an_error_says_where_it_is(self):
        request = small("detail", current=[LANTERN])
        errors = self.refused(request, {"options": [
            {"frames": [["..AA..", ".ABBA.", ".AB", "..AA.."]]},
            {"frames": [{"from": "current", "runs": [[0, 0, "A"], [9, 0, "A"]]}]}]})
        self.assertEqual(errors[0], {
            "code": "row-length", "option": 1, "frame": 1, "row": 3, "run": None,
            "message": "option 1, frame 1, row 3: 3 symbols, expected 6"})
        self.assertEqual(errors[1], {
            "code": "bad-run", "option": 2, "frame": 1, "row": None, "run": 2,
            "message": "option 2, frame 1, run 2: leaves the canvas"})

    def test_change_lists_and_keep_become_full_grids(self):
        other = ["..AA..", ".ACCA.", ".ACCA.", "..AA.."]
        request = small("motion", frames=3, reference=LANTERN, current=[other, False, other],
                        locked=[False] * 3, pinned=[False] * 3)
        result = self.accepted(request, {"options": [{"label": "mixed", "frames": [
            {"from": "current", "runs": [[2, 1, "DD"], [0, 0, "E"], [2, 3, ".."]]},
            {"from": "current", "runs": [[1, 2, "AB BA"]]},
            "keep"]}, {"label": "from the approved artwork", "frames": [
                {"from": "reference", "runs": [[5, 3, "E"], [4, 3, "D"]]}, "keep",
                {"from": "reference", "runs": []}]}]})
        first, second = result["options"]
        self.assertEqual(first["frames"], [
            ["E.AA..", ".ADDA.", ".ACCA.", "......"],
            ["......", "......", ".ABBA.", "......"],
            other])
        self.assertEqual(second["frames"], [
            ["..AA..", ".ABBA.", ".ABBA.", "..AADE"], ["......"] * 4, LANTERN])

    def test_later_runs_draw_over_earlier_ones(self):
        request = small("detail", current=[LANTERN])
        result = self.accepted(request, {"options": [{"frames": [
            {"from": "current", "runs": [[0, 0, "CCCCCC"], [2, 0, "D"]]}]}]})
        self.assertEqual(result["options"][0]["frames"][0][0], "CCDCCC")

    def test_whitespace_in_rows_is_ignored(self):
        request = make_request("colour", 16, 2)
        result = self.accepted(request, {"options": [{"frames": [
            ["AAAAAAAA BBBBBBBB", " ....\t....  CCCCCCCC\n"]]}]})
        self.assertEqual(result["options"][0]["frames"][0], ["AAAAAAAABBBBBBBB", "........CCCCCCCC"])

    def test_the_shape_stage_takes_any_symbol_as_filled(self):
        result = self.accepted(small("shape"), {"options": [{"frames": [
            ["..#A..", ".ABCD.", ".####.", "..E#.."]]}]})
        self.assertEqual(result["options"][0]["frames"][0], ["..##..", ".####.", ".####.", "..##.."])
        errors = self.refused(small("colour"), {"options": [{"frames": [
            ["..##..", ".####.", ".####.", "..##.."]]}]})
        self.assertEqual(codes(errors), ["bad-symbol"] * 4)

    def test_labels_are_tidied(self):
        frame = {"frames": [LANTERN]}
        result = self.accepted(small(options=4), {"options": [
            dict(frame), dict(frame, label="  round \n and\tsquat  "), dict(frame, label="x" * 80),
            dict(frame, label=12)]})
        self.assertEqual([option["label"] for option in result["options"]],
                         ["option 1", "round and squat", "x" * 60, "option 4"])

    def test_options_beyond_those_asked_for_are_not_looked_at(self):
        good = {"label": "fine", "frames": [LANTERN]}
        result = self.accepted(small(options=1), {"options": [good, "nonsense", 5]})
        self.assertEqual(len(result["options"]), 1)
        result = self.accepted(small(options=9), {"options": [good] * 6})
        self.assertEqual(len(result["options"]), 4)

    def test_at_most_thirty_problems_are_reported(self):
        short = {"frames": [["."] * 8]}
        errors = self.refused(make_request("colour", 8, 8, options=4), {"options": [short] * 4})
        self.assertEqual(codes(errors), ["row-length"] * 30)
        # The two past the cap are counted, so the list does not look complete.
        self.assertEqual(errors.more, 2)
        lines = bb_check.error_lines(errors)
        self.assertEqual(len(lines), 31)
        self.assertEqual(lines[-1], "and 2 more problems not listed here; "
                                    "check the whole reply, not only the lines above")
        one = self.refused(make_request("colour", 8, 8, options=4), {"options": [short] * 3 + [
            {"frames": [["."] * 7 + ["." * 8]]}]})
        self.assertEqual(bb_check.error_lines(one)[-1], "and 1 more problem not listed here; "
                                                       "check the whole reply, not only the lines above")
        exact = self.refused(make_request("colour", 8, 8, options=4), {"options": [short] * 3 + [
            {"frames": [["."] * 6 + ["." * 8] * 2]}]})
        self.assertEqual((len(exact), exact.more, len(bb_check.error_lines(exact))), (30, 0, 30))

    def test_a_long_row_is_not_also_searched_for_bad_symbols(self):
        errors = self.refused(small(), {"options": [{"frames": [
            ["..AA..", ".ABxBA.", ".ABBA.", "..AA.."]]}]})
        self.assertEqual(bb_check.error_lines(errors),
                         ["option 1, frame 1, row 2: 7 symbols, expected 6"])

    def test_a_symbol_outside_ascii_counts_as_one(self):
        errors = self.refused(small(), {"options": [{"frames": [
            ["..AA..", ".A██A.", ".ABBA.", "..AA.."]]}]})
        self.assertEqual(bb_check.error_lines(errors),
                         ['option 1, frame 1, row 2: symbol "█" is not in the palette'])

    def test_whole_numbers_may_be_written_with_a_point(self):
        request = small("detail", current=[LANTERN])
        result = self.accepted(request, {"options": [{"frames": [
            {"from": "current", "runs": [[2.0, 1.0, "CC"]]}]}]})
        self.assertEqual(result["options"][0]["frames"][0][1], ".ACCA.")
        for x in (1.5, "2", True, None, 1e30):
            with self.subTest(x=x):
                errors = self.refused(request, {"options": [{"frames": [
                    {"from": "current", "runs": [[x, 1, "CC"]]}]}]})
                self.assertEqual(bb_check.error_lines(errors),
                                 ['option 1, frame 1, run 1: must be [x, y, "SYMBOLS"]'])

    def test_an_empty_object_counts_as_an_empty_list(self):
        # The Lua side cannot tell {} from [] once the text is decoded.
        request = small("detail", current=[LANTERN])
        self.assertEqual(codes(self.refused(request, {"options": {}})), ["no-options"])
        self.assertEqual(bb_check.error_lines(self.refused(request, {"options": [{"frames": {}}]})),
                         ["option 1: 0 frames, expected 1"])
        self.assertEqual(bb_check.error_lines(self.refused(request, {"options": [{"frames": [{}]}]})),
                         ["option 1, frame 1: 0 rows, expected 4"])
        result = self.accepted(request, {"options": [{"frames": [{"from": "current", "runs": {}}]}]})
        self.assertEqual(result["options"][0]["frames"][0], LANTERN)

    def test_nulls_are_not_rows_frames_or_options(self):
        request = small()
        self.assertEqual(codes(self.refused(request, {"options": [None]})), ["bad-option"])
        self.assertEqual(codes(self.refused(request, {"options": [{"frames": [None]}]})), ["bad-frame"])
        self.assertEqual(codes(self.refused(request, {"options": [{"frames": [LANTERN[:3] + [None]]}]})),
                         ["bad-frame"])
        self.assertEqual(codes(self.refused(request, {"options": None})), ["no-options"])
        self.assertEqual(codes(self.refused(request, None)), ["not-json"])
        self.assertEqual(codes(self.refused(request, [1, 2])), ["no-options"])

    def test_the_json_is_found_inside_other_text(self):
        body = json.dumps({"options": [{"label": 'a "}" in a label', "frames": [LANTERN]}]})
        for text in (body, "```json\n" + body + "\n```", "Here you are:\n" + body + "\nMore {later}."):
            with self.subTest(text[:12]):
                self.assertEqual(bb_check.extract_json(text), body)
                self.assertEqual(len(self.accepted(small(), text)["options"]), 1)
        self.assertIsNone(bb_check.extract_json("no braces"))
        self.assertIsNone(bb_check.extract_json('{"options": [{"frames": ['))
        self.assertIsNone(bb_check.extract_json(None))

    def test_text_that_is_not_strict_json_is_refused(self):
        frames = '"frames": [["..AA..", ".ABBA.", ".ABBA.", "..AA.."]]'
        for text in ('{"options": [{%s,}]}' % frames, "{'options': [{%s}]}" % frames,
                     '{"options": [{%s, "weight": NaN}]}' % frames,
                     '{"options": [{%s}] // two of them\n}' % frames):
            with self.subTest(text[:24]):
                self.assertEqual(codes(self.refused(small(), text)), ["not-json"])


    def test_text_that_is_not_utf8_is_refused_with_a_reason(self):
        # As a file is read: bytes that are not UTF-8 are kept as lone surrogates.
        good = json.dumps({"options": [{"label": "fine", "frames": [LANTERN]}]})
        utf16 = "reply.json is not UTF-8 text (it looks like UTF-16); save it as UTF-8"
        not_utf8 = "reply.json is not UTF-8 text; save it as UTF-8"
        cases = [
            (good.encode("utf-16"), utf16),              # Windows PowerShell 5.1: > and Out-File
            (good.encode("utf-16-le"), utf16),           # no byte-order mark: zero bytes
            (good.encode("utf-16-be"), utf16),
            (good.encode("utf-8").replace(b"fine", b"fin\xe9"), not_utf8),   # Latin-1
            (good.encode("utf-8").replace(b".ABBA.", b".AB\xc3\xa9\xff.", 1), not_utf8),
            (good.encode("utf-8").replace(b".ABBA.", b".AB\xe2\x96.", 1), not_utf8),  # cut short
            (good.encode("utf-8").replace(b"fine", b"\xed\xa0\x80"), not_utf8),  # a surrogate
        ]
        for data, message in cases:
            with self.subTest(data[:12]):
                text = data.decode("utf-8", "surrogateescape")
                self.assertEqual(bb_check.error_lines(self.refused(small(), text)), [message])
        for data in (good.encode("utf-8"), b"\xef\xbb\xbf" + good.encode("utf-8"),
                     good.replace(" ", "\r\n").encode("utf-8")):
            with self.subTest(data[:12]):
                self.accepted(small(), data.decode("utf-8", "surrogateescape"))

    def test_the_escape_u0000_is_refused(self):
        # The Lua side cuts every decoded string at it, so it would read
        # "options\u0000x" as "options" and "..AA..\u0000junk" as a 6-symbol row.
        zero = ["reply.json contains the escape \\u0000, which is not allowed"]
        frames = '"frames": [["..AA..", ".ABBA.", ".ABBA.", "..AA..%s"]]'
        for text in ('{"options": [{%s}]}' % (frames % "\\u0000junk"),
                     '{"options\\u0000x": 1, "options": [{%s}]}' % (frames % ""),
                     '{"options": [{"frames\\u0000a": "bad", %s}]}' % (frames % ""),
                     '{"options": [{"label": "\\\\\\u0000", %s}]}' % (frames % "")):
            with self.subTest(text):
                self.assertEqual(bb_check.error_lines(self.refused(small(), text)), zero)
        # A reply given as an object holding NUL is refused the same way.
        self.assertEqual(bb_check.error_lines(self.refused(small(), {"options": [
            {"label": "a\0b", "frames": [LANTERN]}]})), zero)
        # An escaped backslash before the letters u0000 is plain text.
        result = self.accepted(small(), '{"options": [{"label": "\\\\u0000", %s}]}' % (frames % ""))
        self.assertEqual(result["options"][0]["label"], "\\u0000")

    def test_a_label_that_is_not_utf8_counts_as_missing(self):
        result = self.accepted(small(), '{"options": [{"label": "ab\\ud800cd", "frames": [%s]}]}'
                               % json.dumps(LANTERN))
        self.assertEqual(result["options"][0]["label"], "option 1")
        result = self.accepted(small(), {"options": [{"label": "x" * 70 + "\udc00", "frames": [LANTERN]}]})
        self.assertEqual(result["options"][0]["label"], "option 1")

    def test_a_space_in_a_run_does_not_skip_a_pixel(self):
        request = small("detail", current=[LANTERN])
        result = self.accepted(request, {"options": [{"frames": [
            {"from": "current", "runs": [[0, 0, "E E E"], [3, 1, " C\tC\n"]]}]}]})
        self.assertEqual(result["options"][0]["frames"][0][:2], ["EEEA..", ".ABCC."])


class FakeAssistantDrawingTests(unittest.TestCase):
    def pieces(self, width=16, height=16):
        """A shape, flat colours and detailed artwork, each made from the one before."""
        shape = drawn(make_request("shape", width, height))[1]["options"][0]["frames"][0]
        flat = drawn(make_request("colour", width, height, shape=shape))[1]["options"][0]["frames"][0]
        art = drawn(make_request("detail", width, height, shape=shape,
                                 current=[flat]))[1]["options"][0]["frames"][0]
        return shape, flat, art

    def requests(self, width, height, options):
        shape, flat, art = self.pieces(width, height)
        four = dict(frames=4, locked=[False] * 4)
        return [
            make_request("shape", width, height, options=options),
            make_request("shape", width, height, options=options, current=[shape]),
            make_request("colour", width, height, options=options, shape=shape),
            make_request("colour", width, height, options=options),
            make_request("detail", width, height, options=options, shape=shape, current=[flat]),
            make_request("detail", width, height, options=options),
            make_request("variation", width, height, options=options, reference=art, current=[art]),
            make_request("motion", width, height, options=options, reference=art,
                         current=[art] * 4, pinned=[False, True, False, False], **four),
            make_request("motion", width, height, options=options, reference=art,
                         current=[False] * 4, pinned=[False] * 4, **four),
            make_request("practice", width, height, options=options),
        ]

    def test_every_stage_gets_a_valid_reply_at_every_size(self):
        sizes = [(16, 16), (32, 32), (8, 8), (24, 40), (64, 48), (96, 96), (5, 7), (2, 3), (1, 1)]
        for index, (width, height) in enumerate(sizes):
            options = index % 4 + 1
            for request in self.requests(width, height, options):
                with self.subTest(stage=request["stage"], size=(width, height), options=options):
                    reply, result = drawn(request)
                    self.assertEqual(len(result["options"]), options)
                    self.assertEqual(len(reply["options"]), options)
                    for option in reply["options"]:
                        self.assertTrue(option["label"].strip())
                    plain, same = drawn(request, full=True)
                    self.assertEqual(same, result)
                    for option in plain["options"]:
                        for frame in option["frames"]:
                            self.assertIsInstance(frame, list)

    def test_a_request_without_colours_still_gets_a_valid_reply(self):
        for stage in ("shape", "colour", "detail", "variation", "motion", "practice"):
            with self.subTest(stage):
                drawn(make_request(stage, palette=[]))

    def test_shape_options_are_different_silhouettes(self):
        _, result = drawn(make_request("shape", options=4))
        frames = [option["frames"][0] for option in result["options"]]
        self.assertEqual(len({tuple(rows) for rows in frames}), 4)
        for rows in frames:
            self.assertEqual(set("".join(rows)), {"#", "."})

    def test_colour_covers_exactly_the_approved_shape(self):
        shape, _, _ = self.pieces()
        _, result = drawn(make_request("colour", options=4, shape=shape))
        for option in result["options"]:
            rows = option["frames"][0]
            self.assertEqual(filled(rows), filled(shape))
            self.assertGreaterEqual(len(set("".join(rows)) - {"."}), 2)
        self.assertEqual(len({tuple(option["frames"][0]) for option in result["options"]}), 4)

    def test_detail_revises_the_draft_with_a_change_list(self):
        shape, flat, _ = self.pieces()
        reply, result = drawn(make_request("detail", options=4, shape=shape, current=[flat]))
        for option, resolved in zip(reply["options"], result["options"]):
            self.assertEqual(option["frames"][0]["from"], "current")
            self.assertTrue(option["frames"][0]["runs"])
            self.assertEqual(filled(resolved["frames"][0]), filled(flat))
            self.assertNotEqual(resolved["frames"][0], flat)

    def test_locked_pixels_and_the_only_mask_are_left_alone(self):
        shape, flat, _ = self.pieces()
        locked_spots = sorted(filled(shape))[:5]
        locked = [list("." * 16) for _ in range(16)]
        for x, y in locked_spots:
            locked[y][x] = "#"
        only = ["#" * 8 + "." * 8] * 16
        request = make_request("detail", options=4, shape=shape, current=[flat],
                               locked=[["".join(row) for row in locked]], only=only)
        _, result = drawn(request)
        for option in result["options"]:
            rows = option["frames"][0]
            for x, y in locked_spots:
                self.assertEqual(rows[y][x], flat[y][x])
            for y in range(16):
                self.assertEqual(rows[y][8:], flat[y][8:])
            self.assertNotEqual(rows, flat)

    def test_variations_are_the_approved_artwork_rearranged(self):
        _, _, art = self.pieces()
        _, result = drawn(make_request("variation", options=4, reference=art, current=[art]))
        frames = [option["frames"][0] for option in result["options"]]
        self.assertEqual(frames[0], [row[::-1] for row in art])
        self.assertEqual(frames[2], art[::-1])
        self.assertEqual(frames[1], ["." + row[:-1] for row in art])
        self.assertEqual(frames[3], ["." * 16] + art[:-1])

    def test_motion_moves_the_artwork_and_keeps_pinned_frames(self):
        _, flat, art = self.pieces()
        request = make_request("motion", options=4, frames=4, reference=art,
                               current=[art, flat, art, art], locked=[False] * 4,
                               pinned=[False, True, False, False])
        reply, result = drawn(request)
        for option, resolved in zip(reply["options"], result["options"]):
            self.assertEqual(option["frames"][1], "keep")
            self.assertEqual(resolved["frames"][1], flat)
            for index in (0, 2, 3):
                self.assertEqual(option["frames"][index]["from"], "reference")
            self.assertEqual(resolved["frames"][0], art)
            self.assertNotEqual(resolved["frames"][3], art)
            for rows in resolved["frames"]:
                self.assertLessEqual(set("".join(rows)), set("".join(art)))

    def test_the_practice_drawing_fits_the_practice_request(self):
        request = make_request("practice", 16, 16, options=2)
        _, result = drawn(request)
        first, second = (option["frames"][0] for option in result["options"])
        self.assertNotEqual(first, second)
        for rows in (first, second):
            self.assertGreater(len(filled(rows)), 30)
            self.assertGreaterEqual(len(set("".join(rows)) - {"."}), 3)

    def test_the_deliberately_wrong_reply_has_one_row_too_long(self):
        for request in (make_request("shape"), make_request("motion", frames=2, reference=LANTERN * 4,
                                                            pinned=[True, False])):
            result, errors = bb_check.validate(request, fake_assistant.spoiled_reply(request))
            self.assertIsNone(result)
            self.assertEqual(bb_check.error_lines(errors),
                             ["option 1, frame 1, row 1: 17 symbols, expected 16"])


# The command lines ------------------------------------------------------------------
def run_tool(script, *arguments, **options):
    return subprocess.run(
        [sys.executable, os.path.join(TOOLS, script)] + list(arguments),
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        timeout=options.get("timeout", 60))


def write(path, text):
    """Write a file the way the extension does: completely, then renamed into place."""
    with open(path + ".tmp", "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)
    for _ in range(100):
        try:
            os.replace(path + ".tmp", path)
            return
        except PermissionError:  # the other side is reading it at this moment (Windows)
            time.sleep(0.02)
    raise AssertionError("could not write " + path)


class TempFolderCase(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="bitbrain-test-")
        self.addCleanup(shutil.rmtree, self.root, True)


class CheckCommandTests(TempFolderCase):
    good = {"options": [{"label": "dark core", "frames": [LANTERN]},
                        {"label": "red core", "frames": [["..AA..", ".ACCA.", ".ACCA.", "..AA.."]]}]}
    bad = {"options": [{"label": "short", "frames": [["..AA..", ".ABBA", ".ABBA.", "..AA.."]]}]}

    def job(self, **replies):
        folder = os.path.join(self.root, "jobs", "0001-colour")
        os.makedirs(folder)
        write(os.path.join(folder, "request.json"), json.dumps(small()))
        for name, reply in replies.items():
            text = reply if isinstance(reply, str) else json.dumps(reply)
            write(os.path.join(folder, name.replace("_", ".") + ".json"), text)
        return folder

    def test_an_accepted_reply_exits_with_0(self):
        done = run_tool("bb_check.py", self.job(reply=self.good))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        lines = done.stdout.splitlines()
        self.assertEqual(lines[0], "ACCEPTED (reply.json)")
        self.assertEqual(lines[1:], ["2 options:", "  1. dark core", "  2. red core"])

    def test_a_refused_reply_exits_with_1_and_says_why(self):
        done = run_tool("bb_check.py", self.job(reply=self.bad))
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(done.stdout.splitlines(), [
            "NOT ACCEPTED (reply.json)", "- option 1, frame 1, row 2: 5 symbols, expected 6"])

    def test_a_reply_that_is_not_json_exits_with_1(self):
        done = run_tool("bb_check.py", self.job(reply="I could not draw this."))
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout.splitlines(),
                         ["NOT ACCEPTED (reply.json)", "- reply.json is not valid JSON"])

    def test_a_reply_saved_as_utf16_is_named_as_such(self):
        folder = self.job()
        for encoding in ("utf-16", "utf-16-le"):
            with self.subTest(encoding):
                with open(os.path.join(folder, "reply.json"), "wb") as handle:
                    handle.write(json.dumps(self.good).encode(encoding))
                done = run_tool("bb_check.py", folder)
                self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                self.assertEqual(done.stdout.splitlines(), [
                    "NOT ACCEPTED (reply.json)",
                    "- reply.json is not UTF-8 text (it looks like UTF-16); save it as UTF-8"])

    def test_the_newest_taken_reply_is_checked_when_none_is_waiting(self):
        done = run_tool("bb_check.py", self.job(reply_1=self.bad, reply_2=self.bad, reply_10=self.good))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(done.stdout.splitlines()[0], "ACCEPTED (reply.10.json)")
        shutil.rmtree(os.path.join(self.root, "jobs"))
        done = run_tool("bb_check.py", self.job(reply=self.bad, reply_1=self.good))
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout.splitlines()[0], "NOT ACCEPTED (reply.json)")

    def test_nothing_to_check_exits_with_2(self):
        done = run_tool("bb_check.py", self.job())
        self.assertEqual(done.returncode, 2)
        self.assertIn("no reply.json", done.stdout)
        done = run_tool("bb_check.py", os.path.join(self.root, "nowhere"))
        self.assertEqual(done.returncode, 2)
        self.assertIn("no request.json", done.stdout)
        self.assertEqual(run_tool("bb_check.py").returncode, 2)

    def test_a_preview_is_written_when_pillow_is_there_and_declined_politely_when_not(self):
        picture = os.path.join(self.root, "preview.png")
        done = run_tool("bb_check.py", self.job(reply=self.good), "--png", picture)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        try:
            import PIL  # noqa: F401
        except ImportError:
            self.assertFalse(os.path.exists(picture))
            self.assertIn("Pillow package is not installed", done.stdout)
        else:
            with open(picture, "rb") as handle:
                self.assertEqual(handle.read(8), b"\x89PNG\r\n\x1a\n")
            self.assertIn("Preview written", done.stdout)

    def test_without_pillow_the_preview_is_declined_in_a_sentence(self):
        result, _ = bb_check.validate(small(), self.good)
        picture = os.path.join(self.root, "preview.png")
        hidden = {name: sys.modules.pop(name) for name in list(sys.modules)
                  if name == "PIL" or name.startswith("PIL.")}
        sys.modules["PIL"] = None  # makes "from PIL import ..." fail as if it were not installed
        try:
            said = bb_check.write_preview(picture, small(), result)
        finally:
            del sys.modules["PIL"]
            sys.modules.update(hidden)
        self.assertIn("Pillow package is not installed", said)
        self.assertFalse(os.path.exists(picture))

    def test_a_refused_reply_gets_no_preview(self):
        picture = os.path.join(self.root, "preview.png")
        done = run_tool("bb_check.py", self.job(reply=self.bad), "--png", picture)
        self.assertEqual(done.returncode, 1)
        self.assertFalse(os.path.exists(picture))
        self.assertIn("No preview was written", done.stdout)


class Extension(threading.Thread):
    """Plays Aseprite's side of the shared folder, as docs/PROTOCOL.md describes it.

    `requests` are raised one after another, each once the one before has been
    answered. `on_ask` is what an ask.json gets: a request to raise, or a
    sentence saying why not. With take=False replies are left where they are.
    """

    def __init__(self, root, requests=(), on_ask=None, take=True):
        super().__init__(daemon=True)
        self.root, self.queue, self.on_ask, self.take = root, list(requests), on_ask, take
        self.sequence, self.waiting, self.attempts, self.unfinished = 0, None, 0, None
        self.accepted, self.verdicts, self.asks, self.failure = [], [], [], None
        self.stopping = threading.Event()
        os.makedirs(os.path.join(root, "jobs"), exist_ok=True)
        self.status()

    def path(self, *parts):
        return os.path.join(self.root, *parts)

    def status(self):
        write(self.path("status.json"), json.dumps({
            "protocol": 1, "app": "BitBrain", "version": "0.3.0", "waiting": self.waiting or False,
            "request": "jobs/%s/request.md" % self.waiting if self.waiting else False,
            "updated": time.strftime("%Y-%m-%dT%H:%M:%S")}))

    def post(self, request):
        self.sequence += 1
        job = "%04d-%s" % (self.sequence, request["stage"])
        os.makedirs(self.path("jobs", job))
        write(self.path("jobs", job, "request.json"), json.dumps(dict(request, id=job)))
        write(self.path("jobs", job, "request.md"), "# BitBrain request %s\n" % job)
        self.waiting, self.attempts, self.unfinished = job, 0, None
        self.status()
        return job

    def cancel(self):
        write(self.path("jobs", self.waiting, "result.md"),
              "CLOSED: the person cancelled this request. Do not answer it.\n")
        self.waiting = None
        self.status()

    def take_ask(self):
        try:
            with open(self.path("ask.json"), encoding="utf-8") as handle:
                asked = json.load(handle)
            os.remove(self.path("ask.json"))
        except (OSError, ValueError):
            return  # not there, or still being written
        self.asks.append(asked)
        if isinstance(self.on_ask, dict):
            job = self.post(dict(self.on_ask, note=asked.get("note", ""),
                                 options=min(max(int(asked.get("options", 2)), 1), 4)))
            write(self.path("ask-result.md"), "OK: jobs/%s/request.md is waiting.\n" % job)
        else:
            write(self.path("ask-result.md"), "NOT POSSIBLE: %s\n" % self.on_ask)

    def take_reply(self):
        folder = self.path("jobs", self.waiting)
        try:
            with open(os.path.join(folder, "reply.json"), encoding="utf-8") as handle:
                text = handle.read()
        except OSError:
            return
        reply, _ = bb_check.parse_reply(text)
        if reply is None and text != self.unfinished:
            self.unfinished = text  # it may still be being written: look once more
            return
        try:
            os.replace(os.path.join(folder, "reply.json"),
                       os.path.join(folder, "reply.%d.json" % (self.attempts + 1)))
        except OSError:
            return
        self.attempts += 1
        with open(os.path.join(folder, "request.json"), encoding="utf-8") as handle:
            request = json.load(handle)
        result, errors = bb_check.validate(request, text)
        if result is None:
            verdict = "Attempt %d: NOT ACCEPTED\n%s\nFix these and write reply.json again. " \
                      "Nothing was shown to the person.\n" % (
                          self.attempts, "\n".join("- " + line for line in bb_check.error_lines(errors)))
        else:
            verdict = "Attempt %d: ACCEPTED\n%d options received. The person will review them " \
                      "in Aseprite.\n" % (self.attempts, len(result["options"]))
        write(os.path.join(folder, "result.md"), verdict)
        self.verdicts.append(verdict)
        if result is not None:
            self.accepted.append((self.waiting, request, result))
            self.waiting = None
            self.status()

    def run(self):
        try:
            while not self.stopping.is_set():
                if self.on_ask is not None:
                    self.take_ask()
                if self.waiting and self.take:
                    self.take_reply()
                elif not self.waiting and self.queue:
                    self.post(self.queue.pop(0))
                time.sleep(0.03)
        except Exception as problem:  # shown by the test that joins the thread
            self.failure = problem

    def finish(self):
        self.stopping.set()
        self.join(10)
        if self.failure:
            raise self.failure


class ExchangeTests(TempFolderCase):
    def extension(self, *requests, **how):
        extension = Extension(self.root, requests, **how)
        extension.start()
        self.addCleanup(extension.finish)
        return extension

    def until(self, condition, seconds=10):
        deadline = time.monotonic() + seconds
        while not condition():
            self.assertLess(time.monotonic(), deadline, "the extension side never got there")
            time.sleep(0.02)

    def assistant(self, *arguments):
        return run_tool("fake_assistant.py", self.root, "--timeout", "20", *arguments)

    def files(self, job):
        return sorted(os.listdir(os.path.join(self.root, "jobs", job)))

    def status(self):
        with open(os.path.join(self.root, "status.json"), encoding="utf-8") as handle:
            return json.load(handle)

    def test_the_waiting_request_is_answered_once(self):
        extension = self.extension(make_request("colour", shape=drawn(make_request("shape"))[1]
                                                ["options"][0]["frames"][0], options=3))
        self.until(lambda: extension.waiting)
        done = self.assistant()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("Attempt 1: ACCEPTED\n3 options received.", done.stdout)
        extension.finish()
        self.assertEqual([job for job, _, _ in extension.accepted], ["0001-colour"])
        # The assistant wrote reply.json and nothing else.
        self.assertEqual(self.files("0001-colour"),
                         ["reply.1.json", "request.json", "request.md", "result.md"])
        self.assertEqual(os.listdir(self.root).count("ask.json"), 0)
        self.assertIs(self.status()["waiting"], False)

    def test_a_refused_reply_is_corrected_on_the_second_attempt(self):
        extension = self.extension(make_request("shape"))
        self.until(lambda: extension.waiting)
        done = self.assistant("--bad")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        extension.finish()
        self.assertEqual(len(extension.verdicts), 2)
        self.assertTrue(extension.verdicts[0].startswith(
            "Attempt 1: NOT ACCEPTED\n- option 1, frame 1, row 1: 17 symbols, expected 16\n"))
        self.assertTrue(extension.verdicts[1].startswith("Attempt 2: ACCEPTED\n"))
        self.assertLess(done.stdout.index("Attempt 1: NOT ACCEPTED"),
                        done.stdout.index("Attempt 2: ACCEPTED"))
        self.assertIn("- option 1, frame 1, row 1: 17 symbols, expected 16", done.stdout)
        self.assertEqual(self.files("0001-shape"),
                         ["reply.1.json", "reply.2.json", "request.json", "request.md", "result.md"])

    def test_asking_raises_a_request_and_answers_it(self):
        extension = self.extension(on_ask=make_request("detail"))
        done = self.assistant("--ask", "make the handle thicker", "--options", "3")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        extension.finish()
        self.assertEqual(extension.asks, [{"note": "make the handle thicker", "options": 3}])
        self.assertIn("OK: jobs/0001-detail/request.md is waiting.", done.stdout)
        self.assertIn("Attempt 1: ACCEPTED\n3 options received.", done.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.root, "ask.json")))
        job, request, result = extension.accepted[0]
        self.assertEqual((job, request["note"], len(result["options"])),
                         ("0001-detail", "make the handle thicker", 3))

    def test_asking_at_the_wrong_moment_is_reported(self):
        reason = "options are on screen in Aseprite; the person needs to pick one or discard them first."
        extension = self.extension(on_ask=reason)
        done = self.assistant("--ask", "rounder")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("NOT POSSIBLE: " + reason, done.stdout)
        extension.finish()
        self.assertEqual(os.listdir(os.path.join(self.root, "jobs")), [])

    def test_watching_answers_one_request_after_another(self):
        _, _, art = FakeAssistantDrawingTests().pieces()
        motion = make_request("motion", frames=4, reference=art, current=[art] * 4,
                              locked=[False] * 4, pinned=[False, False, True, False])
        extension = self.extension(make_request("shape"), make_request("practice"), motion)
        done = self.assistant("--watch", "--idle", "2")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        extension.finish()
        self.assertEqual([job for job, _, _ in extension.accepted],
                         ["0001-shape", "0002-practice", "0003-motion"])
        self.assertIn("Stopped watching after 3 accepted replies.", done.stdout)
        for job, request, result in extension.accepted:
            self.assertEqual(len(result["options"]), request["options"])
        self.assertEqual(extension.accepted[2][2]["options"][0]["frames"][2], art)

    def test_watching_can_be_stopped_from_outside(self):
        extension = self.extension(make_request("variation", reference=LANTERN * 4,
                                                current=[LANTERN * 4]))
        said = []
        count = fake_assistant.watch(self.root, timeout=20, stop=lambda: bool(extension.accepted),
                                     say=said.append)
        self.assertEqual(count, 1)
        self.assertTrue(any(line.startswith("Attempt 1: ACCEPTED") for line in said))

    def test_nothing_waiting_is_said_plainly(self):
        self.extension()
        done = self.assistant()
        self.assertEqual(done.returncode, 1)
        self.assertIn("Nothing is waiting", done.stdout)

    def test_a_folder_that_is_not_connected_is_said_plainly(self):
        done = self.assistant()
        self.assertEqual(done.returncode, 1)
        self.assertIn("There is no status.json", done.stdout)
        self.assertEqual(os.listdir(self.root), [])

    def test_a_reply_nobody_takes_is_left_in_place(self):
        extension = self.extension(make_request("shape"), take=False)
        self.until(lambda: extension.waiting)
        done = run_tool("fake_assistant.py", self.root, "--timeout", "1")
        self.assertEqual(done.returncode, 1)
        self.assertIn("Nobody took jobs/0001-shape/reply.json", done.stdout)
        self.assertIn("reply.json", self.files("0001-shape"))

    def test_an_ask_nobody_takes_is_removed(self):
        self.extension()
        done = run_tool("fake_assistant.py", self.root, "--timeout", "1", "--ask", "rounder")
        self.assertEqual(done.returncode, 1)
        self.assertIn("Nobody took ask.json", done.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.root, "ask.json")))

    def test_a_request_cancelled_while_the_reply_waits_is_noticed(self):
        extension = self.extension(make_request("shape"), take=False)
        self.until(lambda: extension.waiting)
        reply_path = os.path.join(self.root, "jobs", "0001-shape", "reply.json")
        canceller = threading.Thread(target=lambda: (self.until(lambda: os.path.exists(reply_path)),
                                                     extension.cancel()), daemon=True)
        canceller.start()
        with self.assertRaises(fake_assistant.Problem) as caught:
            fake_assistant.answer(self.root, "0001-shape", timeout=20, say=lambda line: None)
        canceller.join(10)
        self.assertEqual(str(caught.exception), (
            "Request 0001-shape is no longer waiting. CLOSED: the person cancelled this request. "
            "Do not answer it. Nothing will read the reply."))

    def test_a_job_that_is_not_the_waiting_one_is_not_answered(self):
        extension = self.extension(make_request("shape"))
        self.until(lambda: extension.waiting)
        os.makedirs(os.path.join(self.root, "jobs", "0000-colour"))
        write(os.path.join(self.root, "jobs", "0000-colour", "request.json"),
              json.dumps(make_request("colour")))
        with self.assertRaises(fake_assistant.Problem):
            fake_assistant.answer(self.root, "0000-colour", timeout=5, say=lambda line: None)
        self.assertEqual(self.files("0000-colour"), ["request.json"])


def read_text(*parts):
    with open(os.path.join(ROOT, *parts), encoding="utf-8") as handle:
        return handle.read()


def flat(text):
    """The text with every run of white space made one space, so wrapping does not matter."""
    return " ".join(text.split())


DOCUMENTS = ["README.md", "AGENTS.md", os.path.join("extension", "assistant", "PLAYBOOK.md"),
             os.path.join("plugins", "bitbrain", "skills", "draw", "SKILL.md")] + \
    [os.path.relpath(p, ROOT) for p in sorted(glob.glob(os.path.join(ROOT, "docs", "*.md")))]


class DocumentTests(unittest.TestCase):
    """The documents say what the extension does."""

    def test_every_template_value_is_listed_where_the_template_uses_it(self):
        section = read_text("docs", "PROTOCOL.md").split("\n## 8.")[1].split("\n## 9.")[0]
        rows = {}
        for line in section.splitlines():
            cells = line.split("|")
            if len(cells) > 3:
                for name in re.findall(r"`([a-z-]+\.md)`", cells[1]):
                    rows[name] = cells[3]
        for path in sorted(glob.glob(os.path.join(ROOT, "extension", "prompts", "*.md"))):
            name = os.path.basename(path)
            with self.subTest(template=name):
                self.assertIn(name, rows, "PROTOCOL.md section 8 has no row for " + name)
                used = {(mark, value) for mark, value in
                        re.findall(r"\{\{([#^/]?)([a-z_]+)\}\}", read_text(path)) if mark != "/"}
                for mark, value in sorted(used):
                    self.assertIn("`{{%s%s}}`" % (mark, value), rows[name])
                if not used:
                    self.assertIn("nothing", rows[name])

    def test_every_value_prompts_lua_gives_a_template_is_described(self):
        lua = read_text("extension", "bb", "prompts.lua")
        table = lua.split("local function variables")[1].split("return {", 1)[1].split("\n    }", 1)[0]
        values = re.findall(r"(?:^|[,{]|\n)\s*([a-z_]+) =", table)
        self.assertGreater(len(values), 15)
        section = read_text("docs", "PROTOCOL.md").split("\n## 8.")[1].split("\n## 9.")[0]
        for value in values:
            self.assertIn("`%s`" % value, section)

    def test_every_document_that_names_a_version_names_1_3_14_or_later(self):
        for document in DOCUMENTS:
            for found in re.finditer(r"Aseprite (\d+)\.(\d+)(?:\.(\d+))?", read_text(document)):
                version = tuple(int(part or 0) for part in found.groups())
                with self.subTest(document=document, version=found.group(0)):
                    self.assertGreaterEqual(version, (1, 3, 14))

    def test_the_menu_path_to_the_window_is_given_in_full(self):
        for document in [os.path.join("extension", "assistant", "PLAYBOOK.md"),
                         os.path.join("plugins", "bitbrain", "skills", "draw", "SKILL.md"),
                         os.path.join("docs", "PORTING.md")]:
            text = flat(read_text(document))
            with self.subTest(document=document):
                self.assertIn("Sprite > BitBrain > Open / Close Window", text)
                self.assertEqual(text.count("Sprite > BitBrain"), text.count("Sprite > BitBrain > Open / Close Window"))

    def test_the_chat_window_entries_are_said_to_need_a_waiting_request(self):
        porting = flat(read_text("docs", "PORTING.md")).split("## 4.")[1].split("## 5.")[0]
        protocol = flat(read_text("docs", "PROTOCOL.md")).split("## 9.")[1].split("## 10.")[0]
        self.assertIn("appear only while a request is waiting", porting)
        self.assertIn("While a request is waiting", protocol)

    def test_the_practice_drawing_is_described_as_it_appears(self):
        porting = flat(read_text("docs", "PORTING.md"))
        self.assertNotIn("if the window offers it", porting)
        self.assertIn("one layer per option. The first is visible, and the second is on a hidden layer", porting)

    def test_a_reply_to_a_closed_job_is_never_said_to_be_judged(self):
        protocol = flat(read_text("docs", "PROTOCOL.md"))
        self.assertNotIn("this request is closed", protocol.split("## 6.")[1].split("## 7.")[0])
        self.assertIn("A reply written to a job that is not the waiting one is never taken", protocol)
        # Such a job may have been accepted, or dropped with no verdict at all.
        self.assertNotIn("already reads `CLOSED`", protocol)
        self.assertIn("an earlier `ACCEPTED`, or nothing at all", protocol)

    def test_every_reason_a_request_is_closed_is_listed(self):
        # Joined first, so that a reason split over two string pieces reads whole.
        code = re.sub(r'"\s*\.\.\s*"', "", read_text("extension", "bb", "exchange.lua")
                      + read_text("extension", "bb", "ui.lua"))
        reasons = set(re.findall(r'closeWaiting\("([^"]+)"\)', code))
        reasons |= set(re.findall(r'X\.cancel\("([^"]+)"\)', code))
        reasons |= set(re.findall(r'retire\([^"\n]*"([^"]+)"\)', code))
        reasons |= {reason for reason in re.findall(r'"CLOSED: ([^"]+?)(?:\. Do not answer it\.\\n)?"', code)
                    if reason != '" .. reason .. "'}
        self.assertGreater(len(reasons), 7)
        section = flat(read_text("docs", "PROTOCOL.md")).split("## 6.")[1].split("## 7.")[0]
        for reason in sorted(reasons):
            with self.subTest(reason=reason):
                self.assertIn("`%s`" % reason, section)
        # The assistant's own instructions name more than a cancel, and say to stop.
        for document in [os.path.join("extension", "assistant", "PLAYBOOK.md"),
                         os.path.join("plugins", "bitbrain", "skills", "draw", "SKILL.md")]:
            text = flat(read_text(document))
            with self.subTest(document=document):
                self.assertNotIn("cancelled or replaced the request", text)
                closed = text.split("`CLOSED")[1][:600]
                for words in ["cancelled", "approved, skipped or removed", "newer request", "disconnected",
                              "Stop: do not answer it"]:
                    self.assertIn(words, closed)

    def test_the_conditions_for_writing_agents_md_again_are_all_named(self):
        # AGENTS.md is overwritten only when it is exactly a text BitBrain wrote;
        # otherwise the playbook goes beside it as BITBRAIN-PLAYBOOK.md.
        protocol = flat(read_text("docs", "PROTOCOL.md")).split("## 1.")[1].split("## 2.")[0]
        for words in ["the installed extension's version", "exactly a playbook text BitBrain itself wrote",
                      "for each folder", "`BITBRAIN-PLAYBOOK.md`", "`\"agents_kept\": true`",
                      "`CLAUDE.md` is written only when there is none", "jobs/` holds a request BitBrain wrote"]:
            self.assertIn(words, protocol)
        self.assertNotIn("all three could be read", protocol)
        self.assertNotIn("including anything added below its first line", protocol)
        for document in [os.path.join("plugins", "bitbrain", "skills", "draw", "SKILL.md"),
                         os.path.join("docs", "PORTING.md")]:
            text = flat(read_text(document))
            with self.subTest(document=document):
                self.assertNotIn("unless someone changed its first line", text)
                self.assertNotIn("as long as its first line is still BitBrain's", text)
                self.assertNotIn("with BitBrain's own `status.json` beside it", text)
                self.assertNotIn("while BitBrain's `status.json` is beside it", text)
                self.assertIn("BITBRAIN-PLAYBOOK.md", text)
                self.assertIn("`\"agents_kept\": true`", text)

    def test_the_playbook_tells_the_assistant_to_prefer_the_newer_copy(self):
        playbook = read_text("extension", "assistant", "PLAYBOOK.md")
        first = flat(playbook.split("## Your role")[0])
        self.assertTrue(playbook.startswith("# BitBrain: instructions for the drawing assistant\n"))
        self.assertIn("`BITBRAIN-PLAYBOOK.md`", first)
        self.assertIn("read that file instead", first)
        # Every field status.json carries is described in section 2.
        code = read_text("extension", "bb", "exchange.lua")
        keys = re.findall(r'"([a-z_]+)"', re.search(r"STATUS_KEYS = \{([^}]*)\}", code).group(1))
        self.assertIn("agents_kept", keys)
        table = read_text("docs", "PROTOCOL.md").split("## 2.")[1].split("## 3.")[0]
        for key in keys:
            with self.subTest(key=key):
                self.assertIn("`%s`" % key, table)
        self.assertIn('SPARE = "BITBRAIN-PLAYBOOK.md"', code)

    def test_one_file_again_means_renaming_the_spare(self):
        # Copying the spare into AGENTS.md leaves it beside it, and the playbook
        # then tells the assistant to read the spare, not the person's notes.
        ui = flat(read_text("extension", "bb", "ui.lua"))
        help_text = re.search(r'local KEPT_HELP = (.+?)local STATUS_WORD', ui).group(1)
        self.assertNotIn("copy any notes of yours into BITBRAIN-PLAYBOOK.md", help_text)
        self.assertIn("rename BITBRAIN-PLAYBOOK.md to", help_text)
        self.assertIn("at the end of AGENTS.md", help_text)
        for document in [("docs", "PROTOCOL.md"), ("docs", "PORTING.md")]:
            with self.subTest(document=document):
                text = flat(read_text(*document))
                self.assertIn("rename", text.split("To have one file again")[1][:200].replace("renames", "rename"))

    def test_every_request_field_prompts_lua_reads_is_in_the_request_json_table(self):
        fields = set(re.findall(r"\breq\.([a-z_]+)", read_text("extension", "bb", "prompts.lua")))
        self.assertIn("earlier", fields)
        table = read_text("docs", "PROTOCOL.md").split("\n## 3.")[1].split("\n## 4.")[0]
        named = set(re.findall(r"^\| `([a-z_]+)`(?:, `([a-z_]+)`)?", table, re.M))
        named = {name for pair in named for name in pair if name}
        for field in sorted(fields):
            with self.subTest(field=field):
                self.assertIn(field, named)

    def test_a_licence_credit_is_the_only_exception_to_no_personal_names(self):
        agents = flat(read_text("AGENTS.md"))
        self.assertIn("No personal names, email addresses or machine-specific paths anywhere in the repository, "
                      "except the credit a licence requires (see README.md, Credits).", agents)
        self.assertRegex(read_text("README.md"), r"(?m)^## Credits")

    def test_prompts_job_ids_and_the_selection_after_a_crash_are_described_as_they_are(self):
        protocol, playbook = flat(read_text("docs", "PROTOCOL.md")), flat(read_text("extension", "assistant", "PLAYBOOK.md"))
        # prompts/ is empty only at first: the person or the assistant may fill it.
        self.assertNotIn("until then `prompts/` is empty", protocol)
        self.assertNotIn("stays empty until the person chooses", playbook)
        self.assertIn("`prompts/` is empty when the folder is first connected", protocol)
        self.assertIn("`prompts/` is empty when the folder is first connected", playbook)
        self.assertIn("a `prompts` or `jobs` folder that is not empty", protocol)
        # Job numbers run past four digits, up to six.
        self.assertNotIn("a 4-digit running number", protocol)
        self.assertIn("at least four digits (padded with zeros) and at most six", protocol)
        # After a crash an ask.json request's selection comes from request.json.
        selection = protocol.split("### What happens to an accepted reply")[1].split("## 6.")[0]
        self.assertNotIn("a job whose kept copy is missing is not used", selection)
        self.assertIn("After a crash", selection)
        self.assertIn("its selection is then read from `request.json`", selection)

    def test_the_version_in_exchange_lua_is_package_json_s(self):
        # AGENTS.md is written again after an update when the version changes. The
        # version is written out in exchange.lua, so that starting Aseprite reads no
        # file, and a release bumps both.
        package = json.loads(read_text("extension", "package.json"))["version"]
        literal = re.search(r'\bVERSION = "([^"]+)"', read_text("extension", "bb", "exchange.lua"))
        self.assertIsNotNone(literal)
        self.assertEqual(literal.group(1), package)

    def test_the_step_that_is_gone_is_a_closed_reason_the_assistant_is_told(self):
        for document in [os.path.join("extension", "assistant", "PLAYBOOK.md"),
                         os.path.join("plugins", "bitbrain", "skills", "draw", "SKILL.md")]:
            closed = flat(read_text(document)).split("`CLOSED")[1][:600]
            with self.subTest(document=document):
                self.assertIn("the step is gone", closed)

    def test_ask_result_examples_read_as_the_extension_writes_them(self):
        # ui.lua refuses an ask.json with a reason; exchange.lua writes "NOT POSSIBLE: "
        # and the reason as it is, with no full stop added.
        code = re.sub(r'"\s*\.\.\s*"', "", read_text("extension", "bb", "ui.lua"))
        examples = re.findall(r"(?m)^NOT POSSIBLE: (.*)$", read_text("docs", "PROTOCOL.md"))
        self.assertGreater(len(examples), 1)
        for example in examples:
            with self.subTest(example=example):
                written = example.replace("jobs/0007-colour/", 'jobs/" .. waiting .. "/')
                self.assertIn('refuse("%s"' % written, code)

    def test_job_numbers_and_jobs_taken_up_after_a_restart_are_described_as_they_are(self):
        protocol = flat(read_text("docs", "PROTOCOL.md"))
        ids = protocol.split("**Job ids**")[1].split("## 2.")[0]
        self.assertNotIn("skipping any id whose job folder already exists", ids)
        self.assertNotIn("after `999999` the numbering starts again", ids)
        self.assertIn("a number is never given twice", ids)
        self.assertIn("There is no number after `999999`", ids)
        self.assertIn("counts as BitBrain's even without its `status.json`", protocol.split("## 1.")[1])
        replies = protocol.split("## 6.")[1].split("## 7.")[0]
        # Only the job the preferences remember as waiting is taken up; any other
        # is not, even for a piece that is open, and one that could still wait is
        # closed with the reason exchange.lua writes.
        self.assertIn("the only job waited for is the one Aseprite's preferences remember as waiting", replies)
        self.assertIn("raised for a piece that is open in Aseprite", replies)
        lost = re.search(r'local LOST = "([^"]+)"', read_text("extension", "bb", "exchange.lua"))
        self.assertIsNotNone(lost)
        self.assertIn("`%s`" % lost.group(1), replies)
        self.assertIn("`CLOSED: %s. Do not answer it.`" % lost.group(1), replies)
        # The first look comes before anything else, and a remembered job with an
        # attempt judged that the preferences do not know of is closed, not judged
        # again; one whose NOT ACCEPTED attempts they know of keeps waiting.
        self.assertIn("comes before anything else BitBrain does there", replies)
        self.assertNotIn("already holds any `reply.<n>.json`", replies)
        self.assertNotIn("This also closes a request that had a `NOT ACCEPTED` attempt", replies)
        self.assertIn("more judged attempts than they remember", replies)
        self.assertIn("a `reply.<n>.json` with `n` above that number", replies)
        self.assertIn("the next `reply.json` is judged as the attempt after the last one remembered", replies)
        code = read_text("extension", "bb", "exchange.lua")
        self.assertIn("attemptsOnDisk(waiting) > rememberedAttempts()", code)
        self.assertIn("if id == waiting then prefs.attempts = n end", code)
        # status.json is never written before the first look has succeeded,
        # whatever the person does meanwhile.
        self.assertIn("`status.json` is left as it is", replies)
        status = code.split("local function writeStatus()")[1].split("end")[0]
        self.assertIn("if not synced then return true", status)
        self.assertIn("Every way a job ends is noted there", replies)
        for document in [os.path.join("extension", "assistant", "PLAYBOOK.md"),
                         os.path.join("plugins", "bitbrain", "skills", "draw", "SKILL.md")]:
            with self.subTest(document=document):
                text = flat(read_text(document))
                self.assertIn("closed unexpectedly", text)
                after = text.split("closed unexpectedly")[1][:300]
                # It is closed at the first thing BitBrain does, not when Aseprite starts.
                self.assertNotIn("when it starts again", after)
                self.assertIn("at the first thing it does after", after)
                self.assertIn("opens the BitBrain window", after)
                self.assertIn("ask again", after)
                self.assertIn("did not keep", text.split("`CLOSED")[1][:600])


if __name__ == "__main__":
    unittest.main()
