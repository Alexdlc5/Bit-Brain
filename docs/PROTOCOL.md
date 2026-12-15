# The BitBrain file protocol (version 1)

BitBrain, an Aseprite extension, and a drawing assistant talk only through plain files in
one shared folder. There is no network connection, no API key and no helper program. This document
is the whole contract: anything that can read and write files in that folder, and follows the
rules below, can act as the drawing assistant.

Two parties:

- **The extension** runs inside Aseprite. It raises drawing requests, judges replies and shows the
  accepted ones to the person as options.
- **The assistant** is whatever answers the requests: an AI coding agent, a chat assistant with the
  person copying and pasting, or a program.

The assistant can do exactly two things: answer a drawing request, and ask the extension to raise
a request for the step the person is on. It cannot use, approve or change artwork. Whatever a
reply contains, the extension only ever puts it on throwaway option layers, re-applies the
person's hand-placed pixels on top, and never writes to an approved step.

## 1. The shared folder

```
<root>/                       the folder the person connected (see below)
  AGENTS.md                   instructions for the assistant, written by the extension
  BITBRAIN-PLAYBOOK.md        the same instructions, when AGENTS.md is kept as the person's (see below)
  CLAUDE.md                   one line: @AGENTS.md
  status.json                 written by the extension
  ask.json                    written by the assistant (optional)
  ask-result.md               the extension's answer to ask.json
  prompts/                    the person's own prompt texts and house-style.md (empty at first)
  jobs/<id>/request.md        the full request for the assistant, human readable
  jobs/<id>/request.json      the same request as data; replies are validated against this
  jobs/<id>/reply.json        written by the assistant
  jobs/<id>/reply.<n>.json    a reply the extension has taken and judged (n = attempt number)
  jobs/<id>/result.md         the extension's verdict on the latest attempt
  jobs/<id>/api-*.json, .txt  only with an API key: what was sent to the AI service and what came back
```

Who writes what:

| File | Written by | Read by |
|---|---|---|
| `AGENTS.md`, `BITBRAIN-PLAYBOOK.md`, `CLAUDE.md`, `status.json` | extension | assistant |
| `jobs/<id>/request.md`, `request.json`, `result.md`, `reply.<n>.json` | extension | assistant |
| `jobs/<id>/reply.json` | assistant | extension (which then renames it) |
| `ask.json` | assistant | extension (which then deletes it) |
| `ask-result.md` | extension | assistant |
| `prompts/*.md` | the person (or the assistant, when the person asks) | extension |

**The folder.** The window offers `<home>/BitBrain` by default. When the home folder's name cannot
be read safely (on Windows, for example, a profile folder whose name has accented or non-Latin
letters), it offers `BitBrain` in the person's Documents folder instead, which may be inside
OneDrive. The person can type any other folder. More... > "Folder and help" in the BitBrain window shows the folder actually used.
Connecting refuses a folder that already holds an `AGENTS.md`, `CLAUDE.md` or `status.json` that
BitBrain did not write, so that none of those is overwritten or taken over. An `AGENTS.md` is
accepted when it is exactly a playbook text BitBrain wrote (see "AGENTS.md and CLAUDE.md" below),
or when its first line is one BitBrain writes and the folder shows that it is BitBrain's: its
`status.json` is BitBrain's, or `jobs/` holds a request BitBrain wrote (as described below). The
second kind is accepted but never overwritten. A copy of the playbook with the person's own notes
added, in a folder that shows nothing else of BitBrain's, is therefore theirs and is refused. A
folder BitBrain has not used before (one without its `status.json`) is also refused when it holds
an `ask.json` or an `ask-result.md`, or a `prompts` or `jobs` folder that is not empty, so that
nothing of the person's is taken for BitBrain's own, or overwritten and deleted: a `prompts/`
folder therefore starts empty. Only something BitBrain wrote shows that a folder is its own: its
`status.json`, or, when that was deleted, a `jobs/` that holds nothing but job folders, at least one
of them with a `request.json` of the form BitBrain writes. Such a folder counts as BitBrain's even
without its `status.json`. BitBrain's playbook as `AGENTS.md` is not enough, since people copy it
into their own projects. A file named `prompts` or `jobs` is refused. The refusal names everything
it found, and says what a folder holds (files, folders, or only empty folders).

**AGENTS.md and CLAUDE.md** are written when the folder is connected, and again, once, at the first
thing BitBrain does after Aseprite starts (opening its window, or a command from its menu) when the
installed extension's version (the `version` in `status.json`) is not the one that last wrote them,
as Aseprite's preferences remember it (a folder connected before the version was remembered counts
as written by another version). Each time the same rule decides what is written:

- `AGENTS.md` is overwritten only when it is missing or its whole text is exactly a playbook text
  BitBrain itself wrote: the installed playbook, or one whose fingerprint (a short checksum kept in
  Aseprite's preferences, for each folder) shows BitBrain wrote it into this folder. Its first line,
  `status.json` and `jobs/` do not count here: a copy that keeps BitBrain's first line and adds the
  person's notes is never overwritten, whatever else is in the folder.
- Otherwise `AGENTS.md` is left exactly as it is, and the installed playbook is written beside it
  as `BITBRAIN-PLAYBOOK.md`. `status.json` then says so (`"playbook": "BITBRAIN-PLAYBOOK.md"`,
  `"agents_kept": true`), and so does the window's "Folder and help". The playbook's first lines
  tell the assistant to prefer `BITBRAIN-PLAYBOOK.md` whenever that file exists, since it is the
  newer text. A playbook written into `AGENTS.md` later removes a `BITBRAIN-PLAYBOOK.md` BitBrain
  wrote. So does the next start of Aseprite when `AGENTS.md` is exactly a playbook text BitBrain
  wrote and the `BITBRAIN-PLAYBOOK.md` beside it is too (the person copied the playbook back into
  `AGENTS.md` and left the copy); a `BITBRAIN-PLAYBOOK.md` with anything added is left alone. To
  have one file again, the person renames `BITBRAIN-PLAYBOOK.md` to `AGENTS.md` (replacing the
  old one) and adds their own notes at its end; at the next update that `AGENTS.md` is kept in
  turn and the new playbook goes beside it again.
- `CLAUDE.md` is written only when there is none.

If writing them fails, it is tried again the next time Aseprite starts.

**Text.** All files are UTF-8 text. A `reply.json` that is not UTF-8 is refused; this includes
UTF-16, which Windows PowerShell 5.1 writes with `>` and `Out-File` (use `Set-Content -Encoding utf8`
or write the file another way). A UTF-8 byte-order mark at the start is allowed.

**Complete files.** The extension writes each of its files in full under a temporary name
(`<name>.bitbrain-tmp`) and then renames it into place, so a file under its own name is always
complete. Two things are not guaranteed. On Windows, replacing a file that already exists first
moves the old one aside to `<name>.bitbrain-old` for an instant, so a read at that moment can find
the file missing: read again a moment later. And files that belong together are written one after
another, not at once: `request.json` and `request.md` are in place before `status.json` names the
job, and `result.md` is written after `reply.json` has been renamed. Ignore `.bitbrain-tmp` and
`.bitbrain-old` files; one can be left behind if Aseprite stops in the middle of a write. Those
names are BitBrain's own, so a person's own `<name>.tmp` or `<name>.old` is never touched.

**Job ids** are a running number, a hyphen and the stage: `0007-colour`, `0012-motion`,
`0001-practice`. The number has at least four digits (padded with zeros) and at most six, from
`0001` to `999999`. Each new job takes the number after the highest one used so far (the higher of
the one Aseprite remembers and the highest in `jobs/`), so a number is never given twice. There is
no number after `999999`: the extension then raises no new request and asks the person to clear out
the old jobs in `jobs/`. Only once `jobs/` holds no job at all does the numbering start again from
`0001`. Entries in `jobs/` whose names do not have exactly this form do not count.
Do not work out which job is waiting from the numbers: `status.json` says. Only one job is waiting
at a time. Raising a new one closes the old one.

## 2. status.json

```json
{"protocol": 1, "app": "BitBrain", "version": "0.4.1",
 "waiting": "0007-colour", "request": "jobs/0007-colour/request.md",
 "playbook": "AGENTS.md", "agents_kept": false, "updated": "2026-12-14T08:15:02Z"}
```

| Field | Meaning |
|---|---|
| `protocol` | protocol version, `1` |
| `app`, `version` | the extension's name and version |
| `waiting` | id of the job waiting for a reply, or `false` when nothing is waiting |
| `request` | path of that job's `request.md`, relative to the root, or `false` |
| `playbook` | the file that holds this version's instructions: `AGENTS.md`, or `BITBRAIN-PLAYBOOK.md` when `AGENTS.md` was kept |
| `agents_kept` | `true` when the folder's `AGENTS.md` may hold the person's own notes and was left as it is (section 1) |
| `updated` | time of the last change, in UTC (ISO 8601, ending in `Z`) |

An assistant finds work by reading this file. If the file does not exist, the folder has not been
connected in Aseprite.

## 3. request.json

```json
{"protocol": 1, "id": "0007-colour", "session": "20261214-081502-4821", "step": "colour",
 "stage": "colour", "width": 32, "height": 32, "frames": 1, "options": 3, "fps": false, "loop": false,
 "palette": [["A", "#1a1c2c"], ["B", "#5d275d"]], "palette_left_out": 0,
 "subject": "a paper lantern", "style": "clean, chunky", "title": "", "note": "warm", "earlier": 0,
 "shape": ["..##..", "..."],
 "reference": false,
 "current": [["......", "..."]],
 "locked": [false],
 "pinned": [false],
 "only": false}
```

(The grids above are shortened. Real ones have `height` rows of `width` symbols.)

| Field | Meaning |
|---|---|
| `id` | the job id |
| `session` | identifies the piece the request belongs to |
| `step` | id of the step in the piece: `shape`, `colour`, `detail`, `var1`, `mot2`, ... (an id, not the name of a timeline tag: the person may rename tags in Aseprite) |
| `stage` | what kind of drawing is wanted: `shape`, `colour`, `detail`, `variation`, `motion`, `practice` (the ids keep the spelling `colour` of the first versions, so that pieces and folders made with them keep working; the Color step is meant) |
| `width`, `height` | canvas size in pixels |
| `frames` | number of frames every option must have |
| `options` | number of options wanted, 1 to 4 |
| `palette` | ordered pairs of symbol and `#rrggbb` color |
| `palette_left_out` | how many colors of the person's palette did not fit into `palette` and cannot be used in this request; `0` when all fit, always `0` in the shape stage |
| `fps`, `loop` | motion only: how the motion plays, as the person set it in the window. `fps` is the speed in frames a second; `loop` is `forward` (the last frame leads back into the first), `reverse` (played from the last frame to the first, frame 1 leading back into the last) or `pingpong` (forward and then back, so the first and last frames need not join up). Both are `false` in other stages |
| `subject`, `style` | the person's description of the piece |
| `title` | the person's description of a variation or motion, else empty |
| `note` | the person's direction for this pass, possibly empty |
| `earlier` | how many requests the person raised for this step in the window ("Ask for options") before this one, since an option of it was last used or it was approved or reopened: their options were not used. `0` when none. Requests raised through `ask.json` are not counted; the practice request always has `0` |
| `shape` | the approved shape as a `#` mask, or `false` |
| `reference` | the approved artwork this step builds on (variation and motion), in palette symbols, or `false` |
| `current` | one entry per frame: that frame's draft in palette symbols, or `false` when the frame is empty |
| `locked` | one entry per frame: a `#` mask of pixels the person placed by hand, or `false` when there are none |
| `pinned` | one entry per frame: `true` when the whole frame is fixed |
| `only` | a `#` mask of the only pixels that may change (the person's selection), or `false`. The extension enforces the selection from a copy it keeps itself, not from this file (section 5 says where, and when this file is used after all) |

**Grids** are arrays of exactly `height` strings of exactly `width` symbols, top row first, with no
spaces. (`request.md` shows the same rows with a space after every 8 symbols; replies may use
spaces too.)

**Symbols.** Palette symbols are taken, in order, from

```
ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789
```

so a palette has at most 62 colors (`palette_left_out` counts the colors that did not fit). `.`
always means empty (transparent). `#` appears only in
masks (`shape`, `locked`, `only`) and in the shape stage, where the drawing itself is a mask: in a
shape-stage request `current` uses `#` and `.`.

**No opacity.** Grids carry no opacity, so an assistant cannot change how see-through a pixel is. A
see-through pixel in a draft is sent as the palette color nearest to it. When a reply leaves that
pixel at that color, the extension keeps the pixel's own opacity; when the reply changes it, the
new pixel is solid.

**Stages.**

| Stage | What is wanted | What the request carries |
|---|---|---|
| `shape` | one solid outline shape of the subject, `#` and `.` only | `current` as a mask, if there is a draft |
| `colour` | flat color areas | `shape` when a shape was approved |
| `detail` | shading, highlights, small features | `shape` when approved; `current` holds the draft to work on, normally the approved flat colors |
| `variation` | a new one-frame take on the approved artwork | `reference`; `title` |
| `motion` | an animation of `frames` frames | `reference`; `title`; `current`, `locked`, `pinned` per frame |
| `practice` | a fixed test drawing (16 x 16, 2 options, 5 colors) | palette only |

## 4. request.md

The same request as a prompt, complete on its own: an assistant needs nothing else to answer it.
Its layout:

```
# BitBrain request 0007-colour

<introduction: the assistant's role and how to draw at this size>

## The piece
- Subject: ...
- Detailed description: ...
- Canvas: 32 wide x 32 high, in pixels

## Standing notes from the person         (only when prompts/house-style.md has text)

## This pass
<the task for this stage>

Direction from the person for this pass: ...      (or: No extra direction from the person ...)

This is request 2 for this step; ...               (only when earlier is not 0)

Wanted: 3 options, each with exactly 1 frame.

Plays at 8 frames a second, forward, as a loop: ...  (motion only)

## Palette
- `.` = empty (transparent)
- `A` = #1a1c2c
...
2 more colors in the person's palette did not fit ... (only when palette_left_out is not 0)

### Approved shape (`#` = inside the shape)
### Approved artwork (the design to build on)
### Frame 1: current draft
### Frame 1: locked pixels
Frame 2 is pinned: reply with "keep" for it.
### Only these pixels may change (`#`)

## How to reply
<the reply format, as in section 5>
```

Grid sections appear only when the request has that grid. Grids are in fenced blocks with a space
after every 8 symbols. A locked-pixels section says that the current draft above it already shows
those pixels as they must stay; its grid only marks where they are. When `earlier` is not `0`,
a line says so in full: `This is request 2 for this step; the earlier options were not used.`
(the number is `earlier` + 1), so that the assistant does not send the same ideas again. The motion line says how the
motion plays, from `fps` and `loop`; without them it says only that the last frame of a loop must
lead back into the first. `request.md` is for reading; validation uses `request.json`.

## 5. reply.json

```json
{"options": [{"label": "round and squat", "frames": [FRAME]},
             {"label": "tall and narrow", "frames": [FRAME]}]}
```

- `options`: 1 to 4 options. If more arrive than the request asked for, the extra ones are ignored
  without an error.
- `label`: a short description of the option. A missing label becomes `option N`. Labels are cut
  to 60 characters.
- `frames`: exactly `request.frames` entries. Each FRAME is one of the three forms below.

**A full grid**: an array of `height` strings, each `width` symbols long once whitespace is removed.

```json
["..AAAA..", ".ABAAAA.", "AAAABAAA", "AABAAAAA", "...DD...", "...DD...", "...DD...", "..DDDD.."]
```

**A change list**: a base and the runs of pixels that differ from it.

```json
{"from": "current", "runs": [[2, 1, "D"], [4, 2, "DD."]]}
```

`from` is `"current"` (the frame's draft, `request.current[i]`; an empty frame counts as an
all-empty base) or `"reference"` (`request.reference`, which must not be `false`). Each run is
`[x, y, "SYMBOLS"]`: x and y are 0-based from the top-left, and the symbols overwrite pixels going
right from (x, y). `.` erases a pixel. Pixels not mentioned stay as in the base. A run may not
leave the canvas. Spaces inside SYMBOLS are ignored; they do not skip pixels. To leave a pixel
alone, end the run and start another: `[0, 0, "E E E"]` sets three pixels in a row, x = 0, 1 and 2.

A full grid is always accepted. A change list is the better choice when most pixels stay as they
are: a small revision of a draft, or animation frames that differ from the draft in places.

**The string `"keep"`**: the frame stays exactly as its current draft.

**Allowed symbols**: `.` and the request's palette symbols. In the `shape` stage `#` means filled,
and any palette symbol also counts as filled.

**Wrapping.** The reply text may be wrapped in a Markdown code fence or have prose around it: the
extension takes the first balanced top-level `{...}` in the text. This exists for replies pasted
from a chat window; a `reply.json` file should hold only the JSON.

### Validation

A reply is checked against `request.json`. Each error has a code, the option, frame and row or run
where known, and a message. Indices in messages are 1-based. At most 30 errors are reported; when
there are more, a last line says how many: `and 66 more problems not listed here; check the whole
reply, not only the lines above`.

| Code | Meaning | Example message |
|---|---|---|
| `not-json` | not UTF-8 text, or not parseable as a JSON object | `reply.json is not valid JSON`; `reply.json is not UTF-8 text (it looks like UTF-16); save it as UTF-8`; `reply.json is not UTF-8 text; save it as UTF-8`; `reply.json contains the escape \u0000, which is not allowed` |
| `no-options` | no `options` array, or it is empty | `"options" is missing or empty` |
| `bad-option` | an option is not an object with `frames` | `option 2 has no "frames" list` |
| `frames-count` | wrong number of frames | `option 1: 3 frames, expected 4` |
| `bad-frame` | a frame is not a grid, a change list or `"keep"` | `option 1, frame 2: not a grid, a change list or "keep"` |
| `rows-count` | wrong number of rows | `option 1, frame 1: 31 rows, expected 32` |
| `row-length` | wrong row length | `option 1, frame 1, row 7: 33 symbols, expected 32` |
| `bad-symbol` | a symbol that is not allowed | `option 1, frame 1, row 7: symbol "x" is not in the palette` |
| `bad-base` | change list base missing or unknown | `option 1, frame 2: there is no "reference" to change from` |
| `bad-run` | malformed run, or one that leaves the canvas | `option 1, frame 2, run 3: leaves the canvas` |

A reply is accepted only when there are no errors. An accepted reply is resolved to full grids:
change lists and `"keep"` are applied, and shape-stage grids are normalized to `#` and `.`.

### What happens to an accepted reply

Nothing, until the person presses "Show options" in Aseprite. Then, for each option, the extension
enforces the following, in this order, before anything is shown:

1. pinned frames are kept whole;
2. except in the shape stage: a see-through pixel of the draft that the option left at its color
   keeps its own opacity (see "No opacity" in section 3);
3. color stage only: pixels outside the approved shape are trimmed;
4. the selection: pixels outside it are put back to the current draft. The selection is the one
   the extension kept in the `.aseprite` file when the person asked, not the `only` field of
   `request.json`, which the assistant could change. A request raised through `ask.json` has no
   such copy in the file; its selection is the copy kept in Aseprite's own preferences when it was
   raised (for the 64 newest requests);
5. the person's locked pixels are put back, using the locks as they are at that moment, so
   anything drawn while the request was waiting is protected too.

**A known limit.** Aseprite saves its preferences only when it closes properly. After a crash
(for a reply accepted in the session that crashed, to a request raised in that session; the
request the saved preferences name as waiting is closed instead, see section 6), or for a
request older than the 64 newest, the copy kept for a request raised through `ask.json` is
missing, and its selection is then read from `request.json`, which the assistant could have
changed. A request the person raised in the window is not affected: its selection is in the
`.aseprite` file. The exception is a file that was not saved after asking, which has no copy for
that request: its selection then comes from the copy in Aseprite's preferences (from `request.json`
after a crash), and its palette from `request.json`.

The palette works the same way. For a request the person raised in the window, the symbols of
the reply are read with the palette kept in the `.aseprite` file when the person asked, so
changing `palette` in `request.json` changes no color. A request raised through `ask.json` is
read with the palette in its `request.json`.

The results appear as option layers. The person previews them, uses one, draws over it or discards
them all. A valid reply is therefore a suggestion and never more than that; a reply does not need
to get the constraints exactly right to be safe, only to be good.

## 6. result.md and the order of events

The extension looks for the waiting job's `reply.json` every 0.7 seconds while the BitBrain
window is open. When it finds one it:

1. renames `reply.json` to `reply.<n>.json` (n is the attempt number, starting at 1), then
2. writes `result.md`.

So the assistant's rule is: **write `reply.json`, wait until `reply.json` is gone, then read
`result.md`.** Because the rename comes first, there is a brief moment in which `result.md` still
holds the previous attempt's verdict; check the attempt number.

A `reply.json` that does not parse is given one more look before it is judged `not-json`, in case
it was still being written. Assistants should still write the file in one go.

`result.md` is one of:

```
Attempt 2: ACCEPTED
3 options received. The person will review them in Aseprite.
```

```
Attempt 1: NOT ACCEPTED
- option 1, frame 1, row 7: 33 symbols, expected 32
- option 2, frame 1: 31 rows, expected 32
Fix these and write reply.json again. Nothing was shown to the person.
```

```
CLOSED: the person canceled this request. Do not answer it.
```

After `ACCEPTED`, `status.json` has `"waiting": false` and the job is finished. After
`NOT ACCEPTED` the job keeps waiting and a corrected `reply.json` may be written. The protocol sets
no limit on attempts; the playbook tells assistants to stop after three and tell the person.

`CLOSED: <reason>. Do not answer it.` is written to the job that was waiting when the extension
stops waiting for it without a reply. The reasons it writes:

| Reason | When |
|---|---|
| `the person canceled this request` | More... > "Cancel the waiting request" |
| `the person approved this step`, `the person skipped this step`, `the person removed this step` | the step the request was raised for was approved, skipped or removed |
| `the step this request was raised for is gone` | that step was taken away (by Edit > Undo, for example) and a new step took its place |
| `a newer request replaced this one` | the person raised another request in the window (an `ask.json` cannot: it is refused while a request is waiting) |
| `the person connected another folder`, `the person disconnected the folder` | the folder was changed or disconnected |
| `the AI service's answer could not be used` | with an API key: the service could not be reached or said no, or three answers in a row were not accepted |
| `Aseprite did not keep the details of this request; the person needs to ask again` | at the first thing BitBrain did after Aseprite started, or when the folder was connected: `status.json` named a job that Aseprite's preferences do not remember as waiting, or the job they remember as waiting had a reply judged that they do not know of (see "After a restart" below) |

The job is then finished: an assistant stops working on it and does not answer it. Another job may
be waiting by then; `status.json` names it.

**Replies nobody takes.** The extension only looks in the waiting job's folder, and only while
its window is open. A `reply.json` that stays where it is means one of two things: Aseprite is
closed or the BitBrain window is not open; or the job is no longer the waiting one (check
`status.json`). A reply written to a job that is not the waiting one is never taken: `reply.json`
stays where it is, whatever that job's `result.md` says. That may be `CLOSED`, an earlier
`ACCEPTED`, or nothing at all (for example when someone deleted it).

**After a restart.** The first look into the folder after Aseprite starts comes before anything
else BitBrain does there, whatever that is: opening the BitBrain window (which looks at once), or a
command from its menu such as Ask for Options, which raises a request only after this look. Connecting a
folder makes the same look. Until it has succeeded (for example while another program holds
`status.json` for a moment) nothing is posted or taken, and the next action tries again.

On that look the only job waited for is the one Aseprite's preferences remember as waiting, and
only while it can still wait:

- A job the preferences remember as finished is never waited for again, whatever its `result.md`
  says now. Every way a job ends is noted there: accepted (with the attempt), canceled, replaced
  by a newer request, its step approved, skipped, removed or gone, the folder changed or
  disconnected, or closed on this look. They keep this for the 64 newest jobs.
- With the job they remember as waiting they also remember how many replies to it were judged so
  far (written each time one is judged). That job is closed as lost when its folder shows more
  judged attempts than they remember: a `reply.<n>.json` with `n` above that number, or a
  `result.md` that says `ACCEPTED` (they never remember a waiting job as accepted). A reply to it
  was then judged in a session whose preferences were not saved (a crash), and what came of it is
  not known. Otherwise it is still waited for: a request that had a `NOT ACCEPTED` attempt before
  Aseprite was closed properly keeps waiting, and the next `reply.json` is judged as the attempt
  after the last one remembered (`reply.2.json` after one `NOT ACCEPTED`). A `result.md` that says
  `CLOSED` ends it as closed.
- Any other job `status.json` names is not taken up, even when it is the newest request in
  `jobs/`, numbered above every number remembered, and raised for a piece that is open in Aseprite.
  When such a job could still be waiting (it has a `request.json`, and no verdict or only
  `NOT ACCEPTED`), it is closed as lost.

A job closed as lost gets the `result.md`
`CLOSED: Aseprite did not keep the details of this request; the person needs to ask again. Do not answer it.`,
is noted as finished in the preferences, and the BitBrain window tells the person that Aseprite did
not keep the request and that the assistant will not answer it, naming the step to ask again for
when the request was raised for a piece that is open (it says nothing when the person has just
asked again for that same step). Then `status.json` is written again with what the preferences say.

Until this look has succeeded `status.json` is never written, whatever the person does: when they
disconnect the folder or connect another one meanwhile, the preferences change but the folder's
`status.json` is left as it is, so that a request it names which was lost in a crash is still
closed when the folder is connected again.

Aseprite saves its preferences only when it closes properly. After a crash they do not know a
request raised since they were last saved, nor what came of the request they name as waiting after
that, so those requests are closed in this way and the person asks again. After a proper close they know
every request, so a job the assistant brings back (by deleting its `result.md`, writing a new
reply and naming it in `status.json`) is never taken up.

## 7. ask.json: asking the extension to raise a request

When nothing is waiting, and the person has asked the assistant in conversation for a drawing or a
change, the assistant may write `ask.json` in the root:

```json
{"note": "make the handle thicker, try three versions", "options": 3}
```

- `note`: the direction for the pass, as the person would have typed it in the window.
- `options`: how many options; clamped to 1..4, default 2.

The extension takes the file (deletes it), then writes `ask-result.md`:

```
OK: jobs/0008-detail/request.md is waiting.
```

or

```
NOT POSSIBLE: options are on screen in Aseprite; the person needs to pick one or discard them first
```

An `ask.json` written while a request is waiting is refused, so it never closes or replaces that
request (which may be the person's own):

```
NOT POSSIBLE: jobs/0007-colour/request.md is already waiting; answer that one, or the person must cancel it first
```

The request raised is for the step the person is on, built exactly as if they had typed the note
and pressed "Ask for options". The assistant cannot choose the step, start a piece or do anything
else through `ask.json`. The rule mirrors the one for replies: **write `ask.json`, wait until it
is gone, then read `ask-result.md`**, then answer the request it names. An `ask.json` that is never
taken means Aseprite is closed or the window is not open; the assistant should delete it so that it
does not raise a request later.

## 8. prompts/: the text the person controls

`request.md` is assembled from templates. A file in `<root>/prompts/` replaces the built-in template
of the same name; an empty file counts as none, so emptying or deleting it brings the built-in text
back. `prompts/` is empty when the folder is first connected (connecting refuses a new folder whose
`prompts/` already holds something). More... > "Edit the prompts" in the window copies every
built-in template there that is not there yet, with a `house-style.md` for standing notes; the
person can also put files there themselves, or ask the assistant to.

| File | Used for | What the built-in text uses |
|---|---|---|
| `intro.md` | the introduction of every request | nothing |
| `stage-shape.md`, `stage-practice.md` | the task text of the shape stage and of the practice request | nothing |
| `stage-colour.md` | the task text of the color stage | `{{#has_shape}}`, `{{^has_shape}}` |
| `stage-detail.md` | the task text of the detail stage | `{{#has_draft}}`, `{{^has_draft}}` |
| `stage-variation.md` | the task text of a variation | `{{title}}` |
| `stage-motion.md` | the task text of a motion | `{{title}}`, `{{frames_wanted}}` |
| `reply.md` | the "How to reply" section | `{{folder}}`, `{{options_wanted}}`, `{{frames_wanted}}`, `{{height}}`, `{{width}}`, `{{row_layout}}`; `{{#many_frames}}`, `{{#has_base}}`, `{{#has_draft}}`, `{{#has_reference}}`, `{{#can_keep}}`, `{{#shape_stage}}`, `{{^shape_stage}}` |
| `house-style.md` | the person's standing notes, added to every request | not a template |

Every value below works in every template, whatever the built-in text uses:

| Value | What it holds |
|---|---|
| `id`, `stage` | the job id and the stage, as in `request.json` |
| `subject`, `style`, `note` | the person's description of the piece and direction for this pass; `note` is `(none)` when empty |
| `title` | the description of a variation or motion; `(no description given)` when empty |
| `width`, `height`, `frames`, `options` | the numbers of the request |
| `frames_wanted`, `options_wanted` | the same counts in words, singular or plural: `1 frame`, `3 options` |
| `folder` | the job's folder |
| `row_layout` | how a row looks with a space after every 8 symbols: `4 groups of 8`, `2 groups of 8 and a last group of 4` |
| `groups_per_row` | the number of those groups |
| `shape_stage` | yes in the shape stage |
| `has_shape`, `has_reference`, `has_draft` | yes when the request shows an approved shape, approved artwork, or a current draft of at least one frame |
| `has_base` | yes when a change list has something to start from (`has_draft` or `has_reference`) |
| `can_keep` | yes when `"keep"` makes sense: a draft or a pinned frame |
| `many_frames` | yes when there is more than one frame |

The lines of a template:

- `{{name}}` anywhere in a line is replaced by the value. An unknown name is left as written, so a
  slip shows up in the request.
- `{{#name}}` on a line of its own starts a part that is kept only when the value is yes or a
  text that is not empty; `{{^name}}` starts a part that is kept only when it is not. `{{/name}}` on a line
  of its own ends the part. Parts may be nested.
- `{{! a note }}` on a line of its own is a comment for whoever edits the template and is left out.

Keep these marks when editing a template, or the request may offer what the request cannot use:
without the `{{#has_reference}}` part, for example, a reply may be told it can start from approved
artwork that the request does not have, and is then refused.

`house-style.md` is not a template: its text, without `<!-- -->` comments, is inserted under
"Standing notes from the person" when it is not empty. A `<!--` that is never closed leaves out
everything after it. Only the first 8 KB of the file are read; when it is longer, the request says
that only its beginning is given. Some lines of `request.md` are not in any template and always
appear: the piece, the direction, the line for a repeated request, the number of options and frames
wanted, how a motion plays, the palette and the drawings. Templates change how requests read. They
cannot change what the extension validates or enforces.

## 9. Replies without files

An assistant that cannot write files can still be used. More... > "Assistant" chooses how
requests reach it:

- **Your assistant, in the shared folder** (the default): everything above.
- **A chat window.** "Ask for options" puts `request.md` on the clipboard straight away and the
  main button becomes "Paste reply". The assistant answers with the reply JSON in one code block;
  "Paste reply" judges that text exactly as it would a `reply.json` (it is recorded as
  `reply.<n>.json`, and `result.md` is written) and, when it is accepted, puts the options on the
  canvas at once. If it is not accepted, the window shows the errors and puts a correction message
  on the clipboard to paste back to the assistant. While a request is waiting, More... > "Copy
  request" and "Paste reply" do the same from the menu in any mode.
- **An AI service, with an API key.** Optional; nothing else in BitBrain needs a key. "Ask for
  options" sends `request.md` to the service at once, with a short instruction to answer with the
  JSON only. The key decides the service: OpenRouter (`sk-or-`, one key for models from many
  companies), Anthropic (`sk-ant-`), OpenAI (`sk-`), Google (`AIza`), or any address that speaks
  the OpenAI chat format. The answer is judged like a pasted reply. One that is not accepted is
  sent back to the model with the problems, up to three answers in all; after that, or if the
  service cannot be reached, the request is closed with `the AI service's answer could not be
  used`. The job folder then also holds `api-request.json` (the body sent, without the key),
  `api-response.json` (the service's answer), `api-error.txt` and `api-done.txt`. The key is kept
  in Aseprite's settings and, for the moment it takes to start a request, in a file in
  `bitbrain-private` in Aseprite's settings folder; never in the shared folder. The request is sent by `curl`,
  started in the background from `bb/files.lua`, so Aseprite never waits for it.

## 10. A complete exchange

`status.json`:

```json
{"protocol": 1, "app": "BitBrain", "version": "0.4.1",
 "waiting": "0003-colour", "request": "jobs/0003-colour/request.md",
 "playbook": "AGENTS.md", "agents_kept": false, "updated": "2026-12-14T09:30:11Z"}
```

`jobs/0003-colour/request.json`:

```json
{"protocol": 1, "id": "0003-colour", "session": "20261214-092744-1093", "step": "colour",
 "stage": "colour", "width": 8, "height": 8, "frames": 1, "options": 2, "fps": false, "loop": false,
 "palette": [["A", "#b13e53"], ["B", "#f4f4f4"], ["C", "#ef7d57"], ["D", "#ffcd75"]], "palette_left_out": 0,
 "subject": "a mushroom", "style": "", "title": "", "note": "", "earlier": 0,
 "shape": ["..####..", ".######.", "########", "########", "...##...", "...##...", "...##...", "..####.."],
 "reference": false,
 "current": [false],
 "locked": [false],
 "pinned": [false],
 "only": false}
```

The assistant writes `jobs/0003-colour/reply.json`:

```json
{"options": [
  {"label": "red cap, white spots", "frames": [["..AAAA..", ".ABAAAA.", "AAAABAAA", "AABAAAAA",
                                               "...DD...", "...DD...", "...DD...", "..DDDD.."]]},
  {"label": "plain orange cap", "frames": [["..CCCC..", ".CCCCCC.", "CCCCCCCC", "CCCCCCCC",
                                           "...DD...", "...DD...", "...DD...", "..DDDD.."]]}
]}
```

Within a second or so `reply.json` becomes `reply.1.json` and `result.md` reads:

```
Attempt 1: ACCEPTED
2 options received. The person will review them in Aseprite.
```

`status.json` now has `"waiting": false, "request": false`. In Aseprite the main button reads
"Show options (2)".

## 11. Versions

`protocol` is `1` in `status.json` and `request.json`. A change that an existing assistant could
not follow would raise the number. An assistant that sees a number it does not know should read
the playbook in the shared folder again: `BITBRAIN-PLAYBOOK.md` when it is there, else `AGENTS.md`.
The extension writes the playbook when the folder is connected and again after an update (section
1). It overwrites `AGENTS.md` only when that is exactly a text BitBrain wrote; otherwise it writes
`BITBRAIN-PLAYBOOK.md` beside it, and `AGENTS.md` may describe an older version.
