# Using BitBrain with an assistant that is not Claude

BitBrain does not depend on any vendor. The extension and the assistant exchange plain text
files in one folder ([PROTOCOL.md](PROTOCOL.md)), and the instructions the assistant follows are one
Markdown file ([extension/assistant/PLAYBOOK.md](../extension/assistant/PLAYBOOK.md)). The only
vendor-specific part of this repository is the optional Claude Code plugin in
`plugins/bitbrain/`, which is a thin pointer to that same playbook.

**If you are an AI assistant reading this because a person asked you to set BitBrain up for
yourself: you may make every adaptation described here on your own.** Copy the playbook into the
place your tool reads instructions from, write a command or skill for your tool, and adjust the
person's prompt templates in their shared folder if they agree. You do not need to change the
extension (`extension/`), and you should not: the three rules it enforces and the file contract
are what make any assistant safe to use. Tell the person what you changed and where.

## 1. Usually nothing needs changing

When the person presses "Connect folder" in Aseprite, the extension writes the playbook into the
shared folder as `AGENTS.md`, and writes it again after the extension is updated. When the
folder's `AGENTS.md` may hold someone's own notes, it is left as it is and the playbook goes beside
it as `BITBRAIN-PLAYBOOK.md` instead (section 3). The default
folder is `BitBrain` in the person's home folder, or in their Documents folder when the home
folder's name cannot be read safely; More... > "Folder and help" in the BitBrain window shows the folder actually used. Many
coding agents read `AGENTS.md` in the folder they are opened in without being told. For those:

1. Install the extension (it needs Aseprite 1.3.14 or later) and connect the folder (see the
   [README](../README.md)).
2. Open the assistant in the shared folder.
3. Say "answer the BitBrain request" or "draw me a ...".

If your tool did not pick the file up by itself, the first message can simply be: "Read AGENTS.md
in this folder and follow it." The playbook's first lines tell the assistant to read
`BITBRAIN-PLAYBOOK.md` instead whenever that file is there.

The assistant needs three abilities: read files in the folder, write a file in the folder, and
wait a few seconds and look again. Shell access is not required; it only makes watch mode possible.

## 2. Check it with the practice request

In the BitBrain window choose More... > "Test my assistant". This raises a small fixed request
(a 16 x 16 mug, 2 options, 5 colors) that does not touch any artwork. Then tell the assistant to
answer the waiting request.

- It worked if the main button changes to "Show options (2)". Press it: a new 16 x 16 file opens
  with one layer per option. The first is visible, and the second is on a hidden layer you can
  switch on in the timeline.
- If nothing happens, look in the shared folder. `jobs/<id>/reply.json` still present: the
  assistant wrote it but the BitBrain window was not open. No `reply.json` and no
  `reply.1.json`: the assistant never wrote a reply; check that it may write files in the folder.
  `result.md` says NOT ACCEPTED: the assistant's rows were malformed; see section 6.

## 3. Tools that do not read AGENTS.md

Several widely used coding agents read `AGENTS.md` by themselves and others can be set to, so try
sections 1 and 2 first. The rest each have their own place for standing instructions: a rules file
in the project, a Markdown file named after the tool, a settings page for custom instructions, or
a system prompt field. The names differ between tools and change between versions, so check your
tool's documentation instead of trusting a list. Whatever the place is:

- If it can refer to another file, point it at `AGENTS.md` in the shared folder. That way the
  instructions keep matching the installed extension, which writes that file when the folder is
  connected and again after an update. It overwrites `AGENTS.md` only when its whole text is
  exactly a playbook BitBrain itself wrote (the installed one, or one whose fingerprint Aseprite's
  preferences remember BitBrain writing into that folder). An `AGENTS.md` with your own lines
  added, even below BitBrain's first line, is left as it is, and the new playbook is written
  beside it as `BITBRAIN-PLAYBOOK.md`; `status.json` then says `"agents_kept": true` and the
  window's "Folder and help" says so too. `CLAUDE.md` is written only when there is none
  ([PROTOCOL.md](PROTOCOL.md#1-the-shared-folder), section 1, has the whole rule). So keep your
  own notes out of `AGENTS.md`, or point your tool at `BITBRAIN-PLAYBOOK.md` when it is there.
  To have one file again, keep a copy of your notes, rename `BITBRAIN-PLAYBOOK.md` to `AGENTS.md`
  (replacing the old one, so that no second copy is left), then add your notes at its end.
  The shared folder's `CLAUDE.md` is an example: its only line is `@AGENTS.md`.
- If it cannot, copy the full text of `AGENTS.md` (or `extension/assistant/PLAYBOOK.md` from this
  repository; they are the same text) into it. Copy it again after updating the extension.
- If the tool only takes instructions per conversation, paste the playbook as the first message.

Do not put a tool-specific file inside `extension/`. A rules file of your own in the shared folder
is fine: the extension only touches the files named in PROTOCOL.md.

## 4. Assistants that cannot touch files

Any chat assistant works by copy and paste. Choose More... > "Assistant" > "A chat window (copy
and paste)" once. Then:

1. Press "Ask for options". The request is put on the clipboard.
2. Paste it into the chat. The request is complete on its own and asks for JSON in one code block.
3. Copy the assistant's whole answer and press "Paste reply". Accepted options go on the canvas at once.

Prose or a code fence around the JSON does not matter. If the reply is not accepted, the window
lists what was wrong and puts a correction message on the clipboard; paste that back into the chat
and repeat step 3. The menu entries More... > "Copy request" and "Paste reply" do the same, whatever
is chosen under Assistant; they appear only while a request is waiting.

A model with an API key needs no assistant program at all: More... > "Assistant" > "An AI service,
with my API key". OpenRouter, Anthropic, OpenAI and Google keys are recognized, and any service
that speaks the OpenAI chat format works through "Other address". PROTOCOL.md, section 9, says
what is sent.

## 5. Making a command or skill for your tool

The Claude Code plugin is one skill, `plugins/bitbrain/skills/draw/SKILL.md`, invoked as
`/bitbrain:draw`. An equivalent for another tool (a custom command, a saved prompt, a mode, a
skill) needs the same four parts:

1. **When to use it**: the person mentions BitBrain, asks to draw, revise or animate pixel art
   in Aseprite, or says "answer Aseprite", "next request", "keep watching".
2. **Find the shared folder**: `BitBrain` in the home folder by default, or in the Documents folder
   when the home folder's name cannot be read safely; More... > "Folder and help" in the BitBrain
   window shows the folder actually used. Otherwise ask.
3. **Read `AGENTS.md` there and follow it** (or `BITBRAIN-PLAYBOOK.md` when that file is there:
   it is the newer text). If `AGENTS.md` is missing, the folder is not connected: tell
   the person to choose Sprite > BitBrain > Open / Close Window in Aseprite and press "Connect
   folder". That menu item is a toggle: it closes the window when it is already open.
4. **The essential reply rules inline**, so the command still works if the playbook cannot be read.
   Copy them from the Claude skill; nothing in them is specific to Claude.

Keep it a pointer. The playbook is the single source of the instructions; a command that restates
all of it will drift when the extension is updated.

If your tool has a permission system, the assistant needs to read and write inside the shared
folder and, for watch mode, to run the one-line wait loop from the playbook. It needs nothing else:
no network, no access to the folder where the artwork is saved.

## 6. Tuning the prompts for your model

The text of every request is built from templates the person can edit. In the window, More... >
"Edit the prompts" copies the built-in templates into `prompts/` in the shared folder. A file there
replaces the built-in of the same name; delete the file to get the built-in back. `house-style.md`
in the same folder holds standing notes that go into every request. The template names, the values
they can use and the lines that keep or leave out a part (`{{#name}}`, `{{^name}}`, `{{/name}}`,
`{{! note }}`) are described in [PROTOCOL.md](PROTOCOL.md#8-prompts-the-text-the-person-controls).
When editing, keep those lines with the text between them, or remove a whole part from its opening
line to its `{{/name}}`; a part left half removed changes what the request offers.

For a model that makes mistakes (wrong row lengths, wrong row counts, stray symbols):

- Work smaller. 16 or 24 pixels a side is far easier to get right than 48 or 64.
- Ask for fewer options per request: 1 or 2.
- In `reply.md`, state the two numbers bluntly and repeat them at the end ("Every frame: exactly
  {{height}} rows. Every row: exactly {{width}} symbols."), and tell the model to count each row
  in groups of 8 before moving to the next.
- In `reply.md`, remove the part about change lists (from `{{#has_base}}` to `{{/has_base}}`) if the
  model misuses them, so that it always sends full grids. Full grids are always accepted; they cost
  more output but have fewer ways to go wrong.
- Add a short correct example of a row at the request's width to `reply.md`.
- Keep the instruction to compose rows by hand. A model that writes a program to produce the
  rows returns geometry, not a drawing.

For a strong model:

- Larger canvases are realistic, up to the recommended 64 pixels a side.
- Put craft direction in `house-style.md` and `intro.md`: the light direction, how many shades per
  color, whether to outline, what to avoid. Strong models follow such notes closely.
- Encourage change lists for revisions and motion in `stage-motion.md` and `reply.md`; they keep
  frames consistent and replies short.
- Ask for 3 or 4 options when exploring a first idea, and say in `intro.md` how different from each
  other the options should be.

Nothing in the templates can weaken the extension's rules. Replies are validated against the
request data, not against the prompt text, and locked pixels, approved steps and the selection
limit are enforced after validation whatever the prompt said. Keep the `{{placeholders}}` and the
`{{#...}}` lines in the templates that have them.

## 7. What to report back

If you tried BitBrain with another assistant, a short report helps the next person. Open an
issue on the repository with:

- the assistant: tool, model and version;
- the operating system and the Aseprite version;
- whether it read `AGENTS.md` by itself, and if not, where you put the instructions;
- the result of the practice request: accepted on which attempt, and any `result.md` error lines;
- the largest canvas at which replies were accepted reliably;
- any change you made to the playbook or the templates that helped, as a diff or the changed text;
- anything in PROTOCOL.md that was unclear or that the extension did differently.

Do not attach artwork you do not want to publish; the `result.md` text is enough to diagnose a
rejected reply.
