#!/usr/bin/env python3
"""Check a drawing reply the way BitBrain does.

This is a Python mirror of the reply validator in extension/bb/grid.lua
(G.extractJson, G.parseReply, G.validate). The extension never needs it: it is
a development tool for tests, CI, and people teaching another assistant to
answer BitBrain requests. The two must give the same verdict, the same
error codes in the same order and the same message texts; the files in
tests/fixtures pin that down for both. If you change one, change the other.

As a module:

    result, errors = validate(request, reply)

`request` is the request.json object. `reply` is the reply.json object, or the
reply as text (then it may be wrapped in a code fence or prose, as a pasted
chat answer would be). An accepted reply gives
    ({"options": [{"label": str, "frames": [[row, ...], ...]}, ...]}, [])
with every frame resolved to a full grid ("keep" and change lists applied; in
the shape stage every filled pixel is "#"). A refused one gives (None, errors),
each error a dict with "code", "option", "frame", "row", "run" (1-based, None
where it does not apply) and "message".

From the command line:

    python tools/bb_check.py <job folder> [--png preview.png]

reads request.json and reply.json (or, when that has been taken already, the
newest reply.<n>.json) from the job folder and prints ACCEPTED or NOT ACCEPTED
with the reasons. Exit code 0 for accepted, 1 for not accepted, 2 when there
was nothing to check.
"""

import argparse
import json
import os
import re
import sys

MAX_ERRORS = 30
MAX_OPTIONS = 4
MAX_LABEL = 60
EMPTY, FILLED = ".", "#"

# Aseprite's JSON reader refuses anything nested deeper than this (the outer
# object is level 0).
MAX_DEPTH = 200

# The whitespace that is removed from rows and runs: space, tab, CR, LF, VT, FF,
# and nothing else (a no-break space is a symbol, and not one any palette has).
_WHITESPACE = re.compile(r"[ \t\r\n\v\f]+")
_NOT_EMPTY = re.compile(r"[^.]")
_REPLY_COPY = re.compile(r"^reply\.(\d+)\.json$")
_ZERO_ESCAPE = re.compile(r"(\\+)u0000")

_NOT_JSON = "reply.json is not valid JSON"
_UTF16 = "reply.json is not UTF-8 text (it looks like UTF-16); save it as UTF-8"
_NOT_UTF8 = "reply.json is not UTF-8 text; save it as UTF-8"
_ZERO = "reply.json contains the escape \\u0000, which is not allowed"


# Reading the text --------------------------------------------------------------
def extract_json(text):
    """The first balanced top-level {...} in the text, or None.

    Braces inside JSON strings do not count; a string runs from a '"' to the
    next '"' that is not escaped with a backslash.
    """
    if not isinstance(text, str):
        return None
    start = text.find("{")
    if start < 0:
        return None
    depth, in_string, i = 0, False, start
    while i < len(text):
        c = text[i]
        if in_string:
            if c == "\\":
                i += 1  # the escaped character cannot end the string
            elif c == '"':
                in_string = False
        elif c == '"':
            in_string = True
        elif c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return text[start:i + 1]
        i += 1
    return None


def _refuse_constant(name):
    raise ValueError(name + " is not JSON")


def _whole_string(text):
    """The string itself; one holding NUL is refused (the Lua side would cut it there)."""
    if "\0" in text:
        raise ValueError(_ZERO)
    return text


def _plain(value, depth=0, limit=None):
    """The value as grid.lua sees it once decoded.

    A null inside a list becomes False (so the list has no holes) and a key
    whose value is null is simply absent. A string or key holding NUL raises
    ValueError: parse_reply refuses the escape \\u0000 before decoding.
    """
    if limit is not None and depth > limit:
        raise ValueError("nested too deeply")
    if isinstance(value, str):
        return _whole_string(value)
    if isinstance(value, list):
        return [False if item is None else _plain(item, depth + 1, limit) for item in value]
    if isinstance(value, dict):
        return {
            _whole_string(key): _plain(item, depth + 1, limit)
            for key, item in value.items()
            if item is not None
        }
    return value


def decode(text):
    """JSON text -> Python values, or None when it does not parse."""
    if not isinstance(text, str):
        return None
    try:
        value = json.loads(text, parse_constant=_refuse_constant)
        return _plain(value, 0, MAX_DEPTH)
    except (ValueError, RecursionError):
        return None


def _not_json(message=_NOT_JSON):
    return [_error("not-json", message)]


def _unreadable(text):
    """Why the text cannot be read at all, or None.

    Text read with _read keeps each byte that is not UTF-8 as a lone surrogate,
    so a UTF-16 byte-order mark FF FE arrives as "\\udcff\\udcfe".
    """
    if text.startswith(("\udcff\udcfe", "\udcfe\udcff")) or "\0" in text:
        return _UTF16
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        return _NOT_UTF8
    return None


def _has_zero_escape(body):
    """True when the JSON holds the escape \\u0000 (an odd run of backslashes)."""
    return any(len(match.group(1)) % 2 == 1 for match in _ZERO_ESCAPE.finditer(body))


def parse_reply(text):
    """Reply text -> (reply object, []) or (None, errors).

    The text may be a bare JSON file or a pasted chat answer with a code fence
    or sentences around the JSON.
    """
    if not isinstance(text, str):
        return None, _not_json()
    problem = _unreadable(text)
    if problem:
        return None, _not_json(problem)
    body = extract_json(text)
    if body and _has_zero_escape(body):
        return None, _not_json(_ZERO)
    reply = decode(body) if body else None
    if not isinstance(reply, (dict, list)):
        return None, _not_json()
    return reply, []


# Judging a reply ----------------------------------------------------------------
class _Errors(list):
    """The problems reported, and in `more` how many past the cap were only counted."""
    more = 0


def _error(code, message, option=None, frame=None, row=None, run=None):
    return {"code": code, "option": option, "frame": frame, "row": row, "run": run,
            "message": message}


def _whole(value):
    """The integer for a whole number (3 or 3.0), None for anything else.

    The Lua side holds every JSON number as a 64-bit float first, so a number
    too large for a 64-bit integer is not a whole number here either.
    """
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        as_float = float(value)
    except OverflowError:
        return None
    if as_float != as_float or as_float in (float("inf"), float("-inf")):
        return None
    if as_float % 1 != 0 or not -2.0 ** 63 <= as_float < 2.0 ** 63:
        return None
    return int(as_float)


def _as_list(value):
    """The value as a list, or None when it is not one.

    Once decoded, the Lua side cannot tell an empty JSON object from an empty
    list, so {} counts as an empty list wherever a list is expected.
    """
    if isinstance(value, list):
        return value
    if isinstance(value, dict) and not value:
        return []
    return None


def _strip(row):
    if not isinstance(row, str):
        return ""
    return _WHITESPACE.sub("", row)


def _length(symbols):
    """Length in characters, so a stray non-ASCII symbol counts as one.

    Text that is not valid UTF-8 (a lone surrogate from a \\ud800 escape) is
    counted in bytes, as the Lua side does.
    """
    try:
        symbols.encode("utf-8")
    except UnicodeEncodeError:
        return len(symbols.encode("utf-8", "surrogatepass"))
    return len(symbols)


def _allowed(request):
    allowed = {EMPTY}
    if request.get("stage") == "shape":
        allowed.add(FILLED)
    palette = request.get("palette")
    for pair in palette if isinstance(palette, list) else []:
        symbol = pair[0] if isinstance(pair, list) and pair else None
        if isinstance(symbol, str) and len(symbol) == 1 and ord(symbol) < 128:
            allowed.add(symbol)
    return allowed


def _base_rows(grid, width, height):
    """A grid the request carries (a draft or the reference) as clean rows.

    A missing grid, or a row of the wrong size, counts as empty. The extension
    writes these grids itself, so they hold plain ASCII symbols.
    """
    rows = []
    for y in range(height):
        row = _strip(grid[y]) if isinstance(grid, list) and y < len(grid) else ""
        rows.append(row if len(row) == width else EMPTY * width)
    return rows


def _label(value, number):
    text = _WHITESPACE.sub(" ", value) if isinstance(value, str) else ""
    if text.startswith(" "):
        text = text[1:]
    if text.endswith(" "):
        text = text[:-1]
    if text == "":
        return "option %d" % number
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        return "option %d" % number  # from an escape such as \\ud800: not UTF-8
    return text[:MAX_LABEL]


def _where(option, frame=None, kind=None, number=None):
    text = "option %d" % option
    if frame is not None:
        text += ", frame %d" % frame
    if kind is not None:
        text += ", %s %d" % (kind, number)
    return text


def _count(number, word):
    """'1 row', '3 rows': how many there are of something."""
    return "%d %s%s" % (number, word, "" if number == 1 else "s")


def _number(value):
    """A size from the request, written as Lua writes it (4, not 4.0)."""
    whole = _whole(value)
    return value if whole is None else whole


def validate(request, reply):
    """Judge a reply against its request. See the module text for the result."""
    if isinstance(reply, str):
        reply, errors = parse_reply(reply)
        if reply is None:
            return None, errors
    else:
        try:
            reply = _plain(reply)
        except ValueError:
            return None, _not_json(_ZERO)
    if not isinstance(reply, (dict, list)):
        return None, _not_json()
    options = _as_list(reply.get("options")) if isinstance(reply, dict) else None
    if not options:
        return None, [_error("no-options", '"options" is missing or empty')]

    width, height = _number(request.get("width")), _number(request.get("height"))
    frames = _whole(request.get("frames"))
    frames = 1 if frames is None else frames
    asked = _whole(request.get("options"))
    asked = max(MAX_OPTIONS if asked is None else asked, 1)
    current = request.get("current") if isinstance(request.get("current"), list) else []
    reference = request.get("reference")
    shape_stage = request.get("stage") == "shape"
    allowed = _allowed(request)
    errors = _Errors()

    def report(code, text, option, frame=None, kind=None, number=None):
        if len(errors) >= MAX_ERRORS:
            errors.more += 1  # counted, so the reader learns the list is incomplete
            return None
        joint = " " if code == "bad-option" else ": "
        errors.append(_error(
            code, _where(option, frame, kind, number) + joint + text, option, frame,
            number if kind == "row" else None, number if kind == "run" else None))
        return None

    def draft(frame_number):
        return current[frame_number - 1] if frame_number <= len(current) else None

    def symbol_problem(symbols):
        for symbol in symbols:
            if symbol not in allowed:
                return 'symbol "%s" is not in the palette' % symbol
        return None

    def grid(o, f, frame):
        if len(frame) != height:
            return report("rows-count", "%s, expected %s" % (_count(len(frame), "row"), height), o, f)
        rows = []
        for r, raw in enumerate(frame, 1):
            row = _strip(raw)
            n = _length(row)
            if n != width:
                # Length first; symbols are only looked at when the length is right.
                report("row-length", "%s, expected %s" % (_count(n, "symbol"), width), o, f, "row", r)
            else:
                problem = symbol_problem(row)
                if problem:
                    report("bad-symbol", problem, o, f, "row", r)
            rows.append(row)
        return rows

    def apply_run(rows, run, o, f, k):
        x = y = symbols = None
        if isinstance(run, list) and len(run) == 3:
            x, y, symbols = _whole(run[0]), _whole(run[1]), run[2]
        if x is None or y is None or not isinstance(symbols, str):
            return report("bad-run", 'must be [x, y, "SYMBOLS"]', o, f, "run", k)
        symbols = _strip(symbols)
        n = _length(symbols)
        if x < 0 or y < 0 or y >= height or x + n > width:
            return report("bad-run", "leaves the canvas", o, f, "run", k)
        problem = symbol_problem(symbols)
        if problem:
            return report("bad-symbol", problem, o, f, "run", k)
        rows[y] = rows[y][:x] + symbols + rows[y][x + n:]
        return None

    def changes(o, f, frame, runs):
        base = frame.get("from")
        if base not in ("current", "reference"):
            return report("bad-base", '"from" must be "current" or "reference"', o, f)
        if base == "reference" and not isinstance(reference, (list, dict)):
            return report("bad-base", 'there is no "reference" to change from', o, f)
        rows = _base_rows(reference if base == "reference" else draft(f), width, height)
        for k, run in enumerate(runs, 1):
            apply_run(rows, run, o, f, k)
        return rows

    def resolve(o, f, frame):
        if frame == "keep":
            return _base_rows(draft(f), width, height)
        runs = _as_list(frame.get("runs")) if isinstance(frame, dict) else None
        if runs is not None:
            return changes(o, f, frame, runs)
        rows = _as_list(frame)
        if rows is not None and all(isinstance(row, str) for row in rows):
            return grid(o, f, rows)
        return report("bad-frame", 'not a grid, a change list or "keep"', o, f)

    result = {"options": []}
    for o in range(1, min(len(options), asked, MAX_OPTIONS) + 1):
        option = options[o - 1]
        given = _as_list(option.get("frames")) if isinstance(option, dict) else None
        if given is None:
            report("bad-option", 'has no "frames" list', o)
        elif len(given) != frames:
            report("frames-count", "%s, expected %d" % (_count(len(given), "frame"), frames), o)
        else:
            out = {"label": _label(option.get("label"), o), "frames": []}
            for f in range(1, frames + 1):
                rows = resolve(o, f, given[f - 1]) or []
                if shape_stage:
                    rows = [_NOT_EMPTY.sub(FILLED, row) for row in rows]
                out["frames"].append(rows)
            result["options"].append(out)

    if errors:
        return None, errors
    return result, []


def error_lines(errors):
    """One line per problem, and a last one when problems past the cap were left out."""
    lines = [error["message"] for error in errors or []]
    more = getattr(errors, "more", 0)
    if more:
        lines.append("and %s not listed here; check the whole reply, not only the lines above"
                     % _count(more, "more problem"))
    return lines


# The command line ----------------------------------------------------------------
def _read(path):
    # A byte that is not UTF-8 is kept as a lone surrogate, so parse_reply can
    # refuse the text as grid.lua does (and recognise UTF-16).
    with open(path, encoding="utf-8", errors="surrogateescape", newline="") as handle:
        return handle.read()


def find_reply(folder):
    """reply.json, else the reply.<n>.json with the highest n, else None."""
    waiting = os.path.join(folder, "reply.json")
    if os.path.isfile(waiting):
        return waiting
    taken = []
    for name in os.listdir(folder):
        match = _REPLY_COPY.match(name)
        if match:
            taken.append((int(match.group(1)), name))
    return os.path.join(folder, max(taken)[1]) if taken else None


def write_preview(path, request, result, scale=None):
    """An enlarged picture of the options: one row per option, one cell per frame.

    Needs Pillow. Returns a sentence saying what happened.
    """
    try:
        from PIL import Image, ImageDraw
    except ImportError:
        return ("No preview was written, because the Pillow package is not installed. "
                "If you would like previews: python -m pip install pillow")
    width, height = request["width"], request["height"]
    scale = scale or max(1, min(16, 256 // max(width, height)))
    colours = {FILLED: (40, 40, 48)}
    for pair in request.get("palette") or []:
        try:
            colours[pair[0]] = tuple(int(pair[1].lstrip("#")[i:i + 2], 16) for i in (0, 2, 4))
        except (IndexError, TypeError, ValueError, AttributeError):
            continue  # a pair that is not [symbol, "#rrggbb"] has no colour to show
    gap = scale
    most = max(len(option["frames"]) for option in result["options"])
    picture = Image.new(
        "RGB",
        (gap + most * (width * scale + gap), gap + len(result["options"]) * (height * scale + gap)),
        (90, 90, 96))
    draw = ImageDraw.Draw(picture)
    for o, option in enumerate(result["options"]):
        for f, rows in enumerate(option["frames"]):
            left, top = gap + f * (width * scale + gap), gap + o * (height * scale + gap)
            for y, row in enumerate(rows):
                for x, symbol in enumerate(row):
                    # Empty pixels get a light checker so they read as "nothing here".
                    colour = colours.get(symbol, (228, 228, 232) if (x + y) % 2 else (208, 208, 214))
                    box = (left + x * scale, top + y * scale,
                           left + (x + 1) * scale - 1, top + (y + 1) * scale - 1)
                    draw.rectangle(box, fill=colour)
    picture.save(path)
    return "Preview written to %s (one row per option, one cell per frame)." % path


def main(argv=None):
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(errors="backslashreplace")
    parser = argparse.ArgumentParser(
        description="Check a BitBrain reply against its request, as the extension would.")
    parser.add_argument("job", help="a job folder, for example <shared folder>/jobs/0007-colour")
    parser.add_argument("--png", metavar="FILE",
                        help="also write an enlarged preview of the options (needs Pillow)")
    args = parser.parse_args(argv)

    request_path = os.path.join(args.job, "request.json")
    if not os.path.isfile(request_path):
        print("There is no request.json in %s. Give the path of a job folder." % args.job)
        return 2
    request = decode(_read(request_path))
    if not isinstance(request, dict):
        print("%s could not be read as JSON." % request_path)
        return 2
    reply_path = find_reply(args.job)
    if reply_path is None:
        print("There is no reply.json or reply.<n>.json in %s yet." % args.job)
        return 2

    name = os.path.basename(reply_path)
    result, errors = validate(request, _read(reply_path))
    if result is None:
        print("NOT ACCEPTED (%s)" % name)
        for line in error_lines(errors):
            print("- " + line)
        if args.png:
            print("No preview was written, because there is nothing accepted to show.")
        return 1
    count = len(result["options"])
    print("ACCEPTED (%s)" % name)
    print("%d option%s:" % (count, "" if count == 1 else "s"))
    for number, option in enumerate(result["options"], 1):
        print("  %d. %s" % (number, option["label"]))
    if args.png:
        print(write_preview(args.png, request, result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
