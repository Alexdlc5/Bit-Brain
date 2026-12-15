#!/usr/bin/env python3
"""A stand-in drawing assistant for BitBrain. No AI: its drawings follow fixed rules.

It answers requests in a shared folder exactly as a real assistant should (see
docs/PROTOCOL.md), so the whole exchange with the extension can be tried,
tested and demonstrated without any model. The extension never needs it.

    python tools/fake_assistant.py <shared folder>
        answer the waiting request once
    python tools/fake_assistant.py <shared folder> --watch
        keep answering until stopped with Ctrl+C (or, with --idle 60, after a quiet minute)
    python tools/fake_assistant.py <shared folder> --ask "rounder, please"
        ask Aseprite to raise a request for the step the person is on, then answer it
    python tools/fake_assistant.py <shared folder> --bad
        send a reply with a row that is too long first, then correct it (shows the retry path)

What it draws, per stage: shape, a filled ellipse or rounded box; colour, the
approved shape in two or three bands of palette colours; detail, the draft with
a darker outline and a highlight; variation, the approved artwork mirrored or
moved; motion, part of the approved artwork moving a pixel per frame; practice,
a small mug. It leaves locked pixels, pinned frames and everything outside an
"only" mask as they are, though the extension enforces those whatever a reply says.

Exit code 0 when the last reply was accepted (or the watch ended normally), else 1.
"""

import argparse
import json
import os
import re
import sys
import time

EMPTY, FILLED = ".", "#"
GROUP = 8             # a space after every 8 symbols, as request.md suggests
WAVE = (0, 1, 0, -1)  # offsets that lead back into the first frame
POLL = 0.2            # seconds between looks at the folder
GRACE = 10.0          # how long a verdict may take to appear once the reply is taken


class Problem(Exception):
    """Something the person running the tool has to know about."""


# Grids ----------------------------------------------------------------------------
def _blank(width, height):
    return [[EMPTY] * width for _ in range(height)]


def _grid(value, width, height):
    """A grid from the request as rows of symbols, or None if it is absent."""
    if not isinstance(value, list) or len(value) != height:
        return None
    rows = []
    for row in value:
        row = "".join(row.split()) if isinstance(row, str) else ""
        if len(row) != width:
            return None
        rows.append(list(row))
    return rows


def _is_blank(grid):
    return grid is None or all(symbol == EMPTY for row in grid for symbol in row)


def _item(values, index):
    return values[index] if isinstance(values, list) and index < len(values) else False


def _filled(grid, x, y):
    return 0 <= y < len(grid) and 0 <= x < len(grid[0]) and grid[y][x] != EMPTY


def _tones(request):
    """The palette's symbols from darkest to lightest."""
    tones = []
    for order, pair in enumerate(request.get("palette") or []):
        try:
            symbol, colour = pair[0], pair[1].lstrip("#")
            red, green, blue = (int(colour[i:i + 2], 16) for i in (0, 2, 4))
        except (IndexError, TypeError, ValueError, AttributeError):
            continue
        tones.append((0.299 * red + 0.587 * green + 0.114 * blue, order, symbol))
    return [symbol for _, _, symbol in sorted(tones)]


def _spread(tones, count, start):
    """`count` different tones spread across the palette, lightest first."""
    count = min(count, len(tones))
    if count < 2:
        return tones[:1]
    step = (len(tones) - 1) / (count - 1)
    return [tones[(start + round(j * step)) % len(tones)] for j in reversed(range(count))]


# Shapes ---------------------------------------------------------------------------
def _ellipse(width, height, narrow=1.0):
    mask = _blank(width, height)
    radius_x = max(0.6, (width / 2 - (1 if width >= 12 else 0)) * narrow)
    radius_y = max(0.6, height / 2 - (1 if height >= 12 else 0))
    for y in range(height):
        for x in range(width):
            dx, dy = (x + 0.5 - width / 2) / radius_x, (y + 0.5 - height / 2) / radius_y
            if dx * dx + dy * dy <= 1.0:
                mask[y][x] = FILLED
    return mask


def _rounded_box(width, height, left, top, right, bottom):
    mask = _blank(width, height)
    smaller = min(right - left, bottom - top) + 1
    radius = max(1, smaller // 4) if smaller >= 3 else 0
    for y in range(top, bottom + 1):
        for x in range(left, right + 1):
            dx = max(left + radius - x, x - (right - radius), 0)
            dy = max(top + radius - y, y - (bottom - radius), 0)
            if dx * dx + dy * dy <= radius * radius:
                mask[y][x] = FILLED
    return mask


def _silhouette(width, height, k):
    margin_x, margin_y = (1 if width >= 8 else 0), (1 if height >= 8 else 0)
    box = (margin_x, margin_y, width - 1 - margin_x, height - 1 - margin_y)
    if k == 0:
        return "round", _ellipse(width, height)
    if k == 1:
        return "rounded box", _rounded_box(width, height, *box)
    if k == 2:
        return "tall and narrow", _ellipse(width, height, 0.65)
    low = (box[0], min(height // 3, box[3]), box[2], box[3])
    return "wide and low", _rounded_box(width, height, *low)


def _bands(mask, colours, direction):
    """The mask filled with the colours in bands across its own extent."""
    art = _blank(len(mask[0]), len(mask))
    spots = [(x, y) for y, row in enumerate(mask) for x, symbol in enumerate(row) if symbol != EMPTY]
    if not spots or not colours:
        return art
    place = {"down": lambda x, y: y, "across": lambda x, y: x,
             "diagonal": lambda x, y: x + y}[direction]
    low = min(place(x, y) for x, y in spots)
    span = max(place(x, y) for x, y in spots) - low + 1
    for x, y in spots:
        art[y][x] = colours[(place(x, y) - low) * len(colours) // span]
    return art


FLATS = (("three bands, top to bottom", 3, "down"), ("two bands, side by side", 2, "across"),
         ("two bands, top and bottom", 2, "down"), ("three bands on the diagonal", 3, "diagonal"))


def _flats(mask, tones, k):
    label, count, direction = FLATS[k]
    return label, _bands(mask, _spread(tones, count, k), direction)


# Detail ---------------------------------------------------------------------------
DETAILS = ("dark outline, lit from the left", "softer outline, lit from the right",
           "shadow on the lower right only", "dark outline, larger highlight")


def _detail(base, tones, k):
    art = [row[:] for row in base]
    if not tones:
        return DETAILS[k], art
    width, height = len(base[0]), len(base)
    near = ((1, 0), (-1, 0), (0, 1), (0, -1))

    def on_edge(x, y, sides=near):
        return _filled(base, x, y) and any(not _filled(base, x + dx, y + dy) for dx, dy in sides)

    line = tones[min(1, len(tones) - 1)] if k == 1 else tones[0]
    sides = ((1, 0), (0, 1)) if k == 2 else near
    for y in range(height):
        for x in range(width):
            if on_edge(x, y, sides):
                art[y][x] = line

    inside = [(x, y) for y in range(height) for x in range(width)
              if _filled(base, x, y) and not on_edge(x, y)]
    if inside:
        from_right = k == 1
        x, y = min(inside, key=lambda p: (p[1] + (width - 1 - p[0] if from_right else p[0]), p[1]))
        glints = [(x, y), (x - 1 if from_right else x + 1, y)]
        if k == 3:
            glints.append((x, y + 1))
        for spot in glints:
            if spot in inside:
                art[spot[1]][spot[0]] = tones[-1]
    return DETAILS[k], art


# Variation and motion ---------------------------------------------------------------
def _shift(grid, dx, dy, moving=lambda x, y: True):
    """The grid with the chosen pixels moved by (dx, dy); what they leave is empty."""
    width, height = len(grid[0]), len(grid)
    out = [[EMPTY if moving(x, y) else grid[y][x] for x in range(width)] for y in range(height)]
    for y in range(height):
        for x in range(width):
            if moving(x, y) and grid[y][x] != EMPTY and 0 <= x + dx < width and 0 <= y + dy < height:
                out[y + dy][x + dx] = grid[y][x]
    return out


def _variation(source, k):
    if k == 0:
        return "mirrored left to right", [row[::-1] for row in source]
    if k == 1:
        return "moved one pixel to the right", _shift(source, 1, 0)
    if k == 2:
        return "mirrored top to bottom", [row[:] for row in source[::-1]]
    return "moved one pixel down", _shift(source, 0, 1)


def _motion(source, k, frame):
    width, height = len(source[0]), len(source)
    step = WAVE[frame % len(WAVE)]
    if k == 0:
        return "upper half sways", _shift(source, step, 0, lambda x, y: y < max(1, height // 2))
    if k == 1:
        return "the whole piece bobs", _shift(source, 0, step)
    if k == 2:
        return "lower half sways", _shift(source, step, 0, lambda x, y: y >= height // 2)
    return "right half bobs", _shift(source, 0, step, lambda x, y: x >= width // 2)


# Practice ---------------------------------------------------------------------------
MUGS = ("wide mug", "tall mug with steam", "wide mug, another colour", "tall mug, another colour")


def _mug(width, height, tones, k):
    art = _blank(width, height)
    if not tones:
        return MUGS[k], art
    tall = k % 2 == 1
    body = tones[(len(tones) // 2 + k // 2) % len(tones)]
    left, right = (width * 4 // 16, width * 9 // 16) if tall else (width * 3 // 16, width * 10 // 16)
    top, bottom = height * (4 if tall else 5) // 16, min(height - 1, height * 13 // 16)
    right, bottom = max(left, min(right, width - 1)), max(top, bottom)
    for y in range(top, bottom + 1):
        for x in range(left, right + 1):
            art[y][x] = tones[-1] if y == top else tones[0] if y == bottom else body
    if right - left >= 2 and bottom > top:
        art[bottom][left] = art[bottom][right] = EMPTY  # a rounded base
    grip_right, grip_top, grip_bottom = min(width - 1, right + 3), top + 2, bottom - 2
    if grip_right > right and grip_bottom > grip_top:
        for x in range(right + 1, grip_right + 1):
            art[grip_top][x] = art[grip_bottom][x] = body
        for y in range(grip_top, grip_bottom + 1):
            art[y][grip_right] = body
    if k == 1:
        for x, y in ((left + 1, top - 2), (left + 2, top - 3), (right - 1, top - 2)):
            if 0 <= x < width and 0 <= y < height:
                art[y][x] = tones[-1]
    return MUGS[k], art


# Building a reply -------------------------------------------------------------------
def _draw(request, k, frame):
    """(label, drawing) for option k and frame `frame`, both counted from 0."""
    width, height, stage = request["width"], request["height"], request.get("stage")
    tones = _tones(request)
    draft = _grid(_item(request.get("current"), frame), width, height)
    reference = _grid(request.get("reference"), width, height)
    if stage == "shape":
        return _silhouette(width, height, k)
    if stage == "practice":
        return _mug(width, height, tones, k)

    # What there is to build on, best first; an ellipse of flat colour if nothing.
    shape = _grid(request.get("shape"), width, height)
    if shape is None:
        shape = _ellipse(width, height) if _is_blank(draft) else draft
    flat = _flats(shape, tones, 0)[1]
    if stage == "colour":
        return _flats(shape, tones, k)
    if stage == "detail":
        return _detail(flat if _is_blank(draft) else draft, tones, k)
    source = reference or (flat if _is_blank(draft) else draft)
    if stage == "variation":
        return _variation(source, k)
    return _motion(source, k, frame)


def _constrain(art, draft, locked, only):
    """Put back the draft wherever the person locked a pixel or did not ask for a change."""
    for y, row in enumerate(art):
        for x in range(len(row)):
            if (locked and locked[y][x] == FILLED) or (only and only[y][x] != FILLED):
                row[x] = draft[y][x]
    return art


def _rows(art):
    rows = ["".join(row) for row in art]
    return [" ".join(row[i:i + GROUP] for i in range(0, len(row), GROUP)) for row in rows]


def _runs(art, base):
    """The differences between a drawing and its base as [x, y, "SYMBOLS"] runs."""
    runs = []
    for y, row in enumerate(art):
        x = 0
        while x < len(row):
            if row[x] == base[y][x]:
                x += 1
                continue
            start = x
            while x < len(row) and row[x] != base[y][x]:
                x += 1
            runs.append([start, y, "".join(row[start:x])])
    return runs


def build_reply(request, full=False):
    """The reply.json object for a request.

    Pinned frames are answered with "keep", detail passes on a draft and motion
    frames with change lists, everything else with full grids. With full=True
    every frame is a full grid.
    """
    width, height = request["width"], request["height"]
    count = min(max(int(request.get("options") or 2), 1), 4)
    stage = request.get("stage")
    reference = _grid(request.get("reference"), width, height)
    only = _grid(request.get("only"), width, height)
    options = []
    for k in range(count):
        label, frames = _draw(request, k, 0)[0], []
        for i in range(int(request.get("frames") or 1)):
            given = _grid(_item(request.get("current"), i), width, height)
            draft = given or _blank(width, height)
            if _item(request.get("pinned"), i):
                frames.append(_rows(draft) if full else "keep")
                continue
            art = _draw(request, k, i)[1]
            art = _constrain(art, draft, _grid(_item(request.get("locked"), i), width, height), only)
            if full:
                frames.append(_rows(art))
            elif stage == "motion" and reference:
                frames.append({"from": "reference", "runs": _runs(art, reference)})
            elif stage in ("detail", "motion") and given:
                frames.append({"from": "current", "runs": _runs(art, given)})
            else:
                frames.append(_rows(art))
        options.append({"label": label, "frames": frames})
    return {"options": options}


def spoiled_reply(request):
    """A reply whose first row is one symbol too long: what --bad sends first."""
    reply = build_reply(request, full=True)
    rows = reply["options"][0]["frames"][0]
    rows[0] = rows[0] + EMPTY
    return reply


# The exchange -----------------------------------------------------------------------
# The extension replaces its files (status.json, result.md, ask-result.md) by
# renaming a finished copy into place. On Windows that fails while someone else
# has the file open, so this side looks at a file's details often and opens it
# only once those say it has been written again.
def _stamp(path):
    """Something that changes whenever the file is written again; None if it is not there."""
    try:
        details = os.stat(path)
    except OSError:
        return None
    return details.st_mtime_ns, details.st_size, details.st_ctime_ns


def _read_text(path, patience=1.5):
    """The text of a file that may be being replaced at this moment; None if it stays unreadable."""
    deadline = time.monotonic() + patience
    while True:
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                return handle.read()
        except OSError:
            if time.monotonic() >= deadline:
                return None
            time.sleep(0.05)


def _read_json(path, patience=1.5):
    try:
        return json.loads(_read_text(path, patience) or "")
    except ValueError:
        return None


def _write(path, text):
    with open(path, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)


def waiting_job(root):
    """The id of the job waiting for a reply, or None."""
    status = _read_json(os.path.join(root, "status.json"))
    waiting = status.get("waiting") if isinstance(status, dict) else None
    return waiting if isinstance(waiting, str) and waiting else None


def _new_text(path, before):
    """Wait for the file to be written again and return its text."""
    deadline = time.monotonic() + GRACE
    while _stamp(path) in (None, before):
        if time.monotonic() >= deadline:
            raise Problem("%s was not written. Something went wrong on the Aseprite side."
                          % os.path.basename(path))
        time.sleep(POLL / 4)
    return _read_text(path) or ""


def _accepted(verdict):
    return re.match(r"Attempt \d+: ACCEPTED", verdict) is not None


def send(root, job, reply, timeout=120.0):
    """Write reply.json, wait until it is taken and return the text of result.md."""
    folder = os.path.join(root, "jobs", job)
    status_path = os.path.join(root, "status.json")
    reply_path, result_path = os.path.join(folder, "reply.json"), os.path.join(folder, "result.md")
    status_seen, verdict_seen = _stamp(status_path), _stamp(result_path)
    if waiting_job(root) != job:
        raise Problem("Request %s is no longer waiting, so nothing was sent." % job)
    _write(reply_path, json.dumps(reply, indent=1) + "\n")
    deadline = time.monotonic() + timeout
    while os.path.exists(reply_path):
        if _stamp(status_path) != status_seen:
            # The status changed while the reply is still there: was the job closed?
            status_seen = _stamp(status_path)
            if waiting_job(root) != job and os.path.exists(reply_path):
                closed = _read_text(result_path) if _stamp(result_path) != verdict_seen else None
                raise Problem("Request %s is no longer waiting. %s Nothing will read the reply."
                              % (job, (closed or "It was closed or replaced.").strip()))
        if time.monotonic() >= deadline:
            raise Problem(
                "Nobody took jobs/%s/reply.json within %g seconds. Is Aseprite running with the "
                "BitBrain window open? The reply stays in the folder." % (job, timeout))
        time.sleep(POLL)
    return _new_text(result_path, verdict_seen)


def answer(root, job, bad=False, timeout=120.0, say=print):
    """Answer one job. True when the final reply was accepted."""
    request = _read_json(os.path.join(root, "jobs", job, "request.json"))
    if not isinstance(request, dict):
        raise Problem("jobs/%s/request.json is missing or cannot be read." % job)
    say("Request %s: %s, %s x %s, %s option(s) of %s frame(s)." % (
        job, request.get("stage"), request.get("width"), request.get("height"),
        request.get("options"), request.get("frames")))
    replies = [build_reply(request)]
    if bad:
        replies.insert(0, spoiled_reply(request))
        say("Sending a reply with a row that is too long, on purpose.")
    verdict = ""
    for reply in replies:
        verdict = send(root, job, reply, timeout)
        say(verdict.rstrip())
        if "NOT ACCEPTED" not in verdict:
            break
    return _accepted(verdict)


def ask(root, note, options=2, timeout=120.0, say=print):
    """Ask the extension to raise a request. Returns the new job's id, or None if it said no."""
    ask_path, result_path = os.path.join(root, "ask.json"), os.path.join(root, "ask-result.md")
    before = _stamp(result_path)
    _write(ask_path, json.dumps({"note": note, "options": options}) + "\n")
    say("Wrote ask.json.")
    deadline = time.monotonic() + timeout
    while os.path.exists(ask_path):
        if time.monotonic() >= deadline:
            # Left behind, it would raise a request the next time the window opens.
            try:
                os.remove(ask_path)
            except OSError:
                pass
            raise Problem(
                "Nobody took ask.json within %g seconds, so it has been removed. Is Aseprite "
                "running with the BitBrain window open?" % timeout)
        time.sleep(POLL)
    text = _new_text(result_path, before)
    say(text.rstrip())
    if not text.startswith("OK"):
        return None
    named = re.search(r"jobs/([^/\s]+)/request\.md", text)
    deadline = time.monotonic() + GRACE
    while True:
        job = waiting_job(root)
        if job and (not named or job == named.group(1)):
            return job
        if time.monotonic() >= deadline:
            raise Problem(
                "ask-result.md says a request is waiting, but status.json does not name it.")
        time.sleep(POLL)


def watch(root, bad=False, timeout=120.0, idle=None, stop=None, say=print):
    """Answer every request that comes up. Returns how many were accepted."""
    status_path = os.path.join(root, "status.json")
    seen, accepted, status_seen, quiet_since = set(), 0, None, time.monotonic()
    while not (stop and stop()):
        job = None
        if _stamp(status_path) != status_seen:
            status_seen = _stamp(status_path)
            job = waiting_job(root)
        if job and job not in seen:
            seen.add(job)
            try:
                accepted += 1 if answer(root, job, bad, timeout, say) else 0
            except Problem as problem:
                say(str(problem))
            quiet_since = time.monotonic()
        elif idle is not None and time.monotonic() - quiet_since >= idle:
            break
        else:
            time.sleep(POLL)
    return accepted


def main(argv=None):
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(errors="backslashreplace", line_buffering=True)
    parser = argparse.ArgumentParser(
        description="A rule-based stand-in for a drawing assistant, to try BitBrain's "
                    "exchange without any AI.")
    parser.add_argument("folder", help="the shared folder connected in Aseprite")
    parser.add_argument("--watch", action="store_true", help="keep answering until stopped")
    parser.add_argument("--ask", metavar="NOTE",
                        help="first ask Aseprite to raise a request with this direction")
    parser.add_argument("--options", type=int, default=2, metavar="N",
                        help="how many options to ask for with --ask (1 to 4, default 2)")
    parser.add_argument("--bad", action="store_true",
                        help="send a faulty reply first, then the corrected one")
    parser.add_argument("--timeout", type=float, default=120.0, metavar="SECONDS",
                        help="how long to wait for Aseprite to take a file (default 120)")
    parser.add_argument("--idle", type=float, default=None, metavar="SECONDS",
                        help="with --watch: stop after this long without a request")
    args = parser.parse_args(argv)
    root = args.folder

    try:
        if _read_json(os.path.join(root, "status.json")) is None:
            raise Problem("There is no status.json in %s. Connect this folder in Aseprite first "
                          "(Sprite > BitBrain)." % root)
        accepted = True
        if args.ask is not None:
            job = ask(root, args.ask, args.options, args.timeout)
            accepted = bool(job) and answer(root, job, args.bad, args.timeout)
        elif not args.watch:
            job = waiting_job(root)
            if not job:
                raise Problem("Nothing is waiting in %s. Ask for options in Aseprite, or use --ask."
                              % root)
            accepted = answer(root, job, args.bad, args.timeout)
        if args.watch:
            print("Watching %s. Press Ctrl+C to stop." % root)
            count = watch(root, args.bad, args.timeout, args.idle)
            print("Stopped watching after %d accepted repl%s."
                  % (count, "y" if count == 1 else "ies"))
            return 0
        return 0 if accepted else 1
    except Problem as problem:
        print(problem)
        return 1
    except KeyboardInterrupt:
        print("Stopped.")
        return 0


if __name__ == "__main__":
    sys.exit(main())
