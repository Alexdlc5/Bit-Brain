# BitBrain: notes for coding agents working in this repository

## What this repository is

BitBrain is an Aseprite extension for human-directed, AI-assisted pixel art and pixel
animation. A person builds a piece in stages (Shape, Color, Detail, then Variations and Motions)
and reviews, edits and approves each stage. The drawing is done by the person's own AI assistant,
which talks to the extension only through plain files in a shared folder, or through a chat window
by copy and paste. No API key is needed. As an option, a person can give BitBrain one API key; then
it sends requests itself with `curl` (see PROTOCOL.md, section 9). There is no Python at runtime.

The extension enforces three rules itself, whatever an assistant returns:

1. Output is a suggestion. Drawings only ever land on throwaway option layers.
2. Hand edits are constraints. Pixels the person changed by hand are locked and re-applied.
3. Approved work is preserved. An approved step is never written to without an explicit Reopen.

## Where things are

```
extension/                  the Aseprite extension (Lua only)
  package.json  plugin.lua  manifest; init, exit and menu commands
  bb/loader.lua             module loader (dofile based; no require)
  bb/files.lua              the ONLY file that makes permission-gated calls
  bb/grid.lua               text grids <-> images; reply parsing and validation
  bb/prompts.lua            builds request.md from templates
  bb/exchange.lua           the shared-folder protocol
  bb/api.lua                the optional API key: builds the request body, reads the answer
  bb/state.lua  bb/canvas.lua  bb/pipeline.lua   the staged workflow; pipeline enforces the rules
  bb/presets.lua            canvas sizes and palettes
  bb/ui.lua                 the window
  prompts/*.md              built-in prompt templates
  assistant/PLAYBOOK.md     instructions for the drawing assistant (copied into the shared
                            folder as AGENTS.md on connecting, and again after an update;
                            an AGENTS.md that is not exactly a text BitBrain wrote is
                            kept, and the playbook goes beside it as BITBRAIN-PLAYBOOK.md)
plugins/bitbrain/           Claude Code plugin: one skill that points at the playbook
.claude-plugin/marketplace.json
docs/SETUP.md               for people: installing, connecting, each kind of assistant, troubleshooting
docs/WORKFLOW.md            for people: the whole workflow, the More... menu, keyboard commands
docs/PROTOCOL.md            the file contract between extension and assistant
docs/PORTING.md             using and adapting this for any assistant
docs/brand/                 logo, banner and other images used by the documents
docs/media/                 screen recordings and pictures used by the documents
tools/bb_check.py           Python mirror of the reply validator (development only)
tools/fake_assistant.py     rule-based stand-in assistant for tests and demos
tools/make_brand.py         draws the logo and banner in docs/brand/ (development only)
tests/                      e2e.lua (Aseprite batch mode), test_tools.py, fixtures/, run_all.py,
                            fake_service.py (a stand-in AI service on 127.0.0.1 for the API tests)
build.py                    packs extension/ into dist/*.aseprite-extension
.github/workflows/          ci.yml (tests and build on every push), release.yml (a "v" tag makes a
                            GitHub release with the package)
```

## If the person wants you to draw

Then you are the drawing assistant, not a developer of this repository. Read
[extension/assistant/PLAYBOOK.md](extension/assistant/PLAYBOOK.md) and follow it. The work happens
in the person's shared folder, not here. By default that is `BitBrain` in their home folder, or in
their Documents folder when the home folder's name cannot be read safely; More... > "Folder and
help" in the BitBrain window shows which. That folder has the same playbook as its `AGENTS.md`. Do
not edit anything in this repository to draw.

## If the person wants you to set this up for your own tool

Read [docs/PORTING.md](docs/PORTING.md). You may make the adaptations it describes yourself:
putting the playbook where your tool reads instructions, writing a command or skill equivalent to
`plugins/bitbrain/skills/draw/SKILL.md`, and tuning the person's prompt templates. None of
that requires changing `extension/`. Installing the extension in Aseprite and pressing "Connect
folder" are steps only the person can do; the [README](README.md) describes them.

## Running the tests

```
python tests/run_all.py
```

runs everything that can run on the machine: the Python unit tests, and, when Aseprite is found
(environment variable `ASEPRITE`, else the usual install paths), a syntax check of every Lua file
and the end-to-end test `tests/e2e.lua` in Aseprite's batch mode. The parts on their own:

```
python -m unittest discover -s tests -p "test_*.py"
python build.py
```

When you run Aseprite yourself, always use batch mode (`-b`) and set `ASEPRITE_USER_FOLDER` to a
temporary folder, so the person's real Aseprite settings are never touched. Never open the Aseprite
window from a script. The end-to-end test takes a temporary shared folder and the extension folder
as parameters; it must never be pointed at the person's real shared folder:

```
aseprite -b --script-param root=<temporary folder> --script-param ext=<path to extension/> --script tests/e2e.lua
```

Aseprite reads its arguments in order, so every `--script-param` must come before `--script`. A
parameter given after it does not reach the script.

Dialogs, timers and security prompts do not exist in batch mode. The window logic is therefore
written as a model (`UI.model()`, `UI.act()`) that works without a dialog, and the tests drive that.

## Rules for changing the code

- **All gated calls stay in `extension/bb/files.lua`.** Aseprite asks the person for permission per
  script file, so `io.open`, `os.rename`, `os.remove`, `app.fs.makeDirectory`,
  `app.fs.makeAllDirectories`, `Image:saveAs`, `Image{fromFile=}`, `Sprite:saveAs`,
  `Sprite:saveCopyAs`, `Palette{fromResource=}`, `Palette{fromFile=}`, `app.clipboard`,
  `os.execute` and `WebSocket` may appear in that one file and nowhere else. `os.execute` is used
  for one thing only: starting the private script that sends a request when the person gave a key.
  People read that file before trusting it: keep it short and plain, and keep its refusal of paths
  outside the shared folder, the extension folder and `bitbrain-private` in Aseprite's settings.
- **The three rules are enforced in `extension/bb/pipeline.lua` and must stay there.** Never move
  that enforcement into the prompts, the playbook, the validator or the window, and never make it
  depend on what a reply says. A reply is untrusted input.
- **The API key stays optional and contained.** Nothing may need a key; the shared folder and the
  chat window must keep working without one. Network traffic happens only through `curl`, started
  from `bb/files.lua` when the person chose "An AI service" under More... > Assistant. The key never
  goes into the shared folder or a log, and its connection file is deleted before `curl` sends.
  No sockets or HTTP in Lua. Python is for tests and development tools only.
- No timer may touch the artwork. Options are placed on the canvas only by the person's own
  "Show options" action.
- Load modules with the loader (`dofile`), not `require` or `loadfile`. Module shape:
  `return function(import) local M = {} ... return M end`. Keep the import graph free of cycles.
- Values that get JSON-encoded use `false` for "absent", never `nil`.
- The file contract is [docs/PROTOCOL.md](docs/PROTOCOL.md). If you change the validator, change
  `extension/bb/grid.lua`, `tools/bb_check.py` and the fixtures in `tests/fixtures/` together, and
  update PROTOCOL.md and the playbook in the same change.
- The first line of `extension/assistant/PLAYBOOK.md` lets connecting accept a folder whose
  `AGENTS.md` came from BitBrain (together with BitBrain's `status.json` or one of its requests);
  an `AGENTS.md` is only ever overwritten when its whole text is one BitBrain wrote. If you
  change that line, add the new one to `OUR_FIRST_LINES` in `extension/bb/exchange.lua` and keep
  the old one.
- The minimum Aseprite version is 1.3.14 (`os.rename` and `os.remove` came with it). Say so
  wherever a document names a version.
- Text shown to people: plain sentences in American English ("color"), no jargon, no exclamation
  marks. Data names keep their first spelling so that older pieces and folders keep working: the
  step and stage id `colour`, job ids such as `0003-colour` and the template `stage-colour.md`. The
  audience is illustrators, designers and animators; do not assume characters, facings or sheets.
- Lua style: 2-space indent, locals, short functions, comments that explain why.
- No personal names, email addresses or machine-specific paths anywhere in the repository, except
  the credit a license requires (see README.md, Credits).
