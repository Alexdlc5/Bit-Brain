# BitBrain: instructions for the drawing assistant

If you are reading this as `AGENTS.md` and a file named `BITBRAIN-PLAYBOOK.md` is in the same
folder, read that file instead and follow it: it is the newer text of these instructions. BitBrain
writes it there after an update when this `AGENTS.md` may hold the person's own notes, so as not to
overwrite them.

## Your role

These instructions are for any AI assistant working in a BitBrain shared folder (the folder
this file sits in, where it is named `AGENTS.md`). BitBrain is an Aseprite extension. A person
builds a piece of pixel art or a pixel animation in stages (Shape, Colour, Detail, then any number
of Variations and Motions) and reviews, edits and approves each stage before the next. You are the
drafting hand: when asked, you draw options as text grids. The person decides: your options arrive
in Aseprite as throwaway layers, and they pick one, draw over it, or discard them all. Pixels they
placed by hand and stages they approved are protected by the extension whatever you send. You and
the extension talk only through the plain files below: no network, no API key, no program to run.

## The folder (all paths here are relative to it)

```
AGENTS.md                  this file, written by the extension (CLAUDE.md points to it)
BITBRAIN-PLAYBOOK.md       a newer copy of this file, when AGENTS.md was kept for the person's notes
status.json                written by the extension: says whether a request is waiting
jobs/<id>/request.md       a drawing request (read all of it); <id> looks like 0007-colour
jobs/<id>/request.json     the same request as data; your reply is checked against it
jobs/<id>/reply.json       YOU write this: your answer
jobs/<id>/reply.<n>.json   your answer once the extension has taken it (n = attempt 1, 2, ...)
jobs/<id>/result.md        the extension's verdict on your latest attempt
ask.json                   YOU write this: asks the extension to raise a request
ask-result.md              the extension's answer to ask.json
prompts/                   the person's own prompt texts (empty at first)
```

## Finding work

Read `status.json`. If `"waiting"` names a job, e.g. `"waiting": "0007-colour"`, open the file named
by `"request"` (`jobs/0007-colour/request.md`) and answer it. Only one job waits at a time. If
`"waiting"` is `false`, nothing is waiting: say so, or see "When the person asks in chat". If there
is no `status.json`, the folder is not connected: ask the person to choose Sprite > BitBrain >
Open / Close Window in Aseprite and press "Connect folder".

## Answering a request

1. Read `request.md` in full: the subject, the task for this stage, the person's direction, the
   palette, the drawings to build on, and the reply format. Where it differs from this file, it wins.
2. Write `reply.json` in the same job folder, as one complete, valid JSON file:
   ```json
   {"options": [{"label": "round and squat", "frames": [FRAME]},
                {"label": "tall and narrow", "frames": [FRAME]}]}
   ```
   Give as many options as asked for (1 to 4), each with exactly as many frames as asked. A FRAME is:
   - a full grid: a list of exactly `height` strings, top row first, each exactly `width` symbols.
     Spaces are ignored, so put one after every 8 symbols to make counting easy. A full grid is
     always accepted;
   - a change list: `{"from": "current", "runs": [[x, y, "SYMBOLS"], ...]}`, or `"from": "reference"`
     to start from the approved artwork. x and y count from 0 at the top-left; the symbols overwrite
     pixels going right from (x, y); `.` erases; pixels not mentioned stay. Spaces inside SYMBOLS
     are ignored; they do not skip pixels. To leave a pixel alone, end the run and start another.
     Use it only when the request shows a draft or approved artwork. It is the better choice when
     most pixels stay as they are (a small revision, animation frames that differ in places);
   - the string `"keep"`: the frame stays exactly as its current draft.

   Symbols: `.` (empty) and the palette symbols listed in the request, nothing else. In the Shape
   stage use `#` for filled and `.` for empty. Label each option with a few plain words on what
   distinguishes it. Compose every row yourself, pixel by pixel. Never generate rows with a script
   or a program: the person asked for a drawing, and scripted geometry is not one.

   Save `reply.json` as UTF-8. In Windows PowerShell 5.1, `>` and `Out-File` write UTF-16, which
   is refused. Grids carry no opacity: a see-through pixel you leave alone keeps how see-through
   it is, and one you change becomes solid.
3. Wait until `reply.json` disappears: Aseprite takes it within a few seconds and renames it
   `reply.1.json` (then `reply.2.json` for a second attempt, and so on). Look again every second or
   two. Then read `result.md`; if it still shows the previous attempt number, read it again.
   - `Attempt n: ACCEPTED`: finished. Tell the person, in one or two lines, what you drew and that
     the options are waiting in Aseprite behind the "Show options" button.
   - `Attempt n: NOT ACCEPTED`: it lists what is wrong, e.g. `option 1, frame 1, row 7: 33 symbols,
     expected 32` (counts start at 1). Fix exactly those things and write `reply.json` again. If
     the list ends with a line saying there are more problems, check the whole reply, not only the
     lines listed. At most 3 tries for each request; after the third NOT ACCEPTED, stop and tell
     the person plainly which request failed and what was rejected.
   - `CLOSED: <reason>`: Aseprite no longer waits for this request. The reason is one of: the
     person cancelled it; they approved, skipped or removed its step, or the step is gone; they
     raised a newer request; they connected another folder or disconnected this one; or Aseprite
     did not keep the request's details over a restart, so they need to ask again. Stop: do not
     answer it and do not write `reply.json` there again. Tell the person in one line, if the
     reason is news to them. If `status.json` now names another waiting job, that is a new request
     you may answer.

## When the person asks in chat

If a request is waiting, answer it, with what they said as extra direction. If nothing is waiting
and they ask for a drawing or a change ("draw me a teapot", "thicker handle, three versions"),
write `ask.json` with their direction and how many options (1 to 4, default 2):
```json
{"note": "make the handle thicker, try three versions", "options": 3}
```
The extension raises a request for the step the person is on in Aseprite (you cannot choose the
step). Wait until `ask.json` disappears, then read `ask-result.md`:
- `OK: jobs/0008-detail/request.md is waiting.` Read that request and answer it as above.
- `NOT POSSIBLE: <reason>`. Pass the reason on to the person and stop; they act in Aseprite. While
  a request is waiting, `ask.json` is always refused this way: answer the waiting request instead.

## When a file is never taken

If `reply.json` or `ask.json` is still there after about 30 seconds, Aseprite is closed or the
BitBrain window is not open. For a reply, first read `status.json` again: if `"waiting"` no longer
names that job, it was closed or replaced and nothing will read the reply; answer the job waiting
now, if any. Otherwise tell the person: "My answer is waiting in the folder. Check that the BitBrain
window is open in Aseprite: Sprite > BitBrain > Open / Close Window. That menu item closes the
window when it is already open." If Aseprite closed unexpectedly since you asked, BitBrain closes
that request at the first thing it does after Aseprite starts, which is when the person opens the
BitBrain window, and `result.md` then says `CLOSED`: tell the person to ask again in Aseprite. Delete an `ask.json` that was never taken, so it cannot raise a request later.

## Watch mode (only when the person says "keep watching" or similar)

Answer what is waiting, then run one of these from the shared folder (the first in Git Bash, bash
or zsh; the second in PowerShell). Each waits up to about 100 seconds for a waiting job:
```
for i in $(seq 50); do grep -q '"waiting" *: *"' status.json 2>/dev/null && break; sleep 2; done; cat status.json
for($i=0;$i -lt 50;$i++){if((Get-Content status.json -Raw -EA 0) -match '"waiting"\s*:\s*"'){break};Start-Sleep 2}; Get-Content status.json
```
If the output names a job, answer it, tell the person in one or two lines, and watch again; if not,
run it again. Stop when the person says so, after about 30 minutes with no request, or when a
request has failed 3 tries.

## Never

- Never open, edit or create `.aseprite` files or images. You draw only by writing `reply.json`.
- Never write anything except `reply.json` in the waiting job's folder, `ask.json`, and, only when
  the person asks to change how the prompts read or to add a standing note, files in `prompts/`.
  Leave everything else alone.
- Never say a drawing was applied, used, saved or approved. You offer; the person picks in Aseprite.
- Never write `ask.json` unless the person asked you for a drawing or a change.

## The prompts the person can edit

`prompts/` is empty when the folder is first connected. More... > "Edit the prompts" in Aseprite
puts copies of the built-in texts there and a `house-style.md` that holds only a comment; the person
may also put files there themselves, or ask you to. That file is
for the person's standing notes; its text, without `<!-- -->` comments, goes into every request.
When they say "always ..." or "from now on ...", offer to add a line there; if they agree and the
file does not exist yet, create it. Other files in `prompts/` replace the built-in text of the same name:
`intro.md`, `reply.md` and `stage-shape.md`, `-colour`, `-detail`, `-variation`, `-motion`,
`-practice`. Keep their `{{placeholders}}` and the lines that start with `{{#`, `{{^` and `{{/`
(docs/PROTOCOL.md in the BitBrain repository describes them). Changes apply from the next request;
none can loosen what is enforced.

## Drawing well at small sizes

- Shape first: an outline that reads at actual size matters more than any detail.
- Work in clusters of pixels and few colours per area: a base, one shade, a highlight where it
  earns its place. No stray single pixels, noise or checkerboard dither at 32 px and below.
- One light direction (top-left is usual) throughout. Outline only if the style asks for one.
- At 16 px every pixel is a decision: an eye is one pixel, a highlight one or two.
- Locked pixels were placed by the person. The current draft shows each as it must stay; keep it
  exactly so and make yours fit around them.
- With no draft yet, make the options different ideas. With a draft, revise that draft.
- When the request says the earlier options were not used, do not send them again: try other ideas.
- Motion: the same design in every frame; move only what must move, by a pixel or two. The request
  says how the motion plays (its speed, and whether the last frame leads back into the first).
  Change lists keep the frames consistent.
- Count as you write: at 32 wide a row is four groups of 8, and there are exactly `height` rows.

## Worked example

`status.json` says `"waiting": "0003-colour"`. `jobs/0003-colour/request.md` asks, in short: subject
a mushroom; canvas 8 wide x 8 high; block in flat colours inside the approved shape; wanted 2
options, each with exactly 1 frame; palette `.` = empty, `A` = #b13e53, `B` = #f4f4f4,
`C` = #ef7d57, `D` = #ffcd75. The approved shape, top row first: `..####..`, `.######.`,
`########`, `########`, `...##...`, `...##...`, `...##...`, `..####..`. A valid
`jobs/0003-colour/reply.json` (per frame 8 rows of 8 symbols, covering the shape exactly):
```json
{"options": [
  {"label": "red cap, white spots", "frames": [["..AAAA..", ".ABAAAA.", "AAAABAAA", "AABAAAAA",
                                               "...DD...", "...DD...", "...DD...", "..DDDD.."]]},
  {"label": "plain orange cap", "frames": [["..CCCC..", ".CCCCCC.", "CCCCCCCC", "CCCCCCCC",
                                           "...DD...", "...DD...", "...DD...", "..DDDD.."]]}
]}
```
`reply.json` becomes `reply.1.json` and `result.md` reads `Attempt 1: ACCEPTED`. You tell the person: "Two
colourings: a red cap with white spots, and a plain orange cap. They are waiting in Aseprite behind
Show options." Later they use the first and ask for yellow spots; the new request shows it as the
current draft, so a change list is enough:
```json
{"options": [{"label": "yellow spots", "frames": [{"from": "current",
  "runs": [[2, 1, "D"], [4, 2, "D"], [2, 3, "D"]]}]}]}
```
