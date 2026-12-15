<p align="center">
  <img src="docs/brand/banner.png" width="800" alt="BitBrain. You direct. Your AI assistant drafts. Aseprite keeps every pixel you approve.">
</p>

<p align="center">
  <b>Human-directed, AI-assisted pixel art and animation, inside Aseprite.</b><br>
  No API key. No server. Works with the AI assistant you already use.
</p>

<p align="center">
  <a href="https://github.com/Alexdlc5/BitBrain_for_Aseprite/releases/latest"><img src="https://img.shields.io/github/v/release/Alexdlc5/BitBrain_for_Aseprite?style=flat-square&label=release&color=76428a" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/Aseprite-1.3.14%2B-d77bba?style=flat-square" alt="Aseprite 1.3.14 or later">
  <img src="https://img.shields.io/badge/API%20key-not%20needed-37946e?style=flat-square" alt="No API key needed">
  <a href="https://github.com/Alexdlc5/BitBrain_for_Aseprite/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Alexdlc5/BitBrain_for_Aseprite/ci.yml?branch=main&style=flat-square&label=tests" alt="Tests"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3f3f74?style=flat-square" alt="MIT license"></a>
</p>

<p align="center">
  <a href="#set-up-in-three-steps">Set up</a> ·
  <a href="#how-a-piece-goes">Workflow</a> ·
  <a href="#animation">Animation</a> ·
  <a href="docs/SETUP.md">Setup guide</a> ·
  <a href="docs/WORKFLOW.md">Workflow guide</a> ·
  <a href="docs/PORTING.md">Other assistants</a>
</p>

<p align="center">
  <img src="docs/media/showcase.gif" width="840" alt="A goblin in four steps: a black silhouette, flat colors, shading and detail, then a six-frame run playing."><br>
  <sub>32 by 32 pixels, in four requests. Claude Code drafted every step through BitBrain; the shape, colors and detail were chosen and approved in Aseprite.</sub>
</p>

BitBrain is an [Aseprite](https://www.aseprite.org/) extension for illustrators, designers and
animators. You build a piece in stages and decide at every one of them. Your assistant only ever
offers options; you pick, draw over them, and approve before the next stage starts.

<p align="center"><img src="docs/brand/divider.png" width="800" alt=""></p>

## The three rules

BitBrain enforces these itself, whatever an assistant sends back.

| | Rule | What it means in practice |
|:-:|---|---|
| <img src="docs/brand/rule-1.png" width="48" alt=""> | **Output is a suggestion.** | Drawings from the assistant land on throwaway option layers. Nothing replaces your work until you press "Use this one". |
| <img src="docs/brand/rule-2.png" width="48" alt=""> | **Your edits are constraints.** | Every pixel you change by hand is locked and put back into each later option for that step. |
| <img src="docs/brand/rule-3.png" width="48" alt=""> | **Approved work is preserved.** | BitBrain never writes to a step you approved. Changing one takes an explicit Reopen. |

## What you need

- Aseprite 1.3.14 or later.
- Any AI assistant that can read and write files in a folder (Claude Code, Codex, Gemini CLI,
  Cursor and others), or any chat assistant at all, by copy and paste.

Nothing else. BitBrain never needs a key: your assistant does the drawing, and the two meet in one
ordinary folder on your computer. If you would rather not keep an assistant open, you can give
BitBrain one API key instead. That is optional, and the last row below.

<p align="center"><img src="docs/brand/divider.png" width="800" alt=""></p>

## Set up in three steps

### 1. Install the extension

Download `bitbrain-0.4.1.aseprite-extension` from the
[Releases page](https://github.com/Alexdlc5/BitBrain_for_Aseprite/releases). In Aseprite choose
Edit > Preferences > Extensions > Add Extension and pick the file. The window then opens from
Sprite > BitBrain > Open / Close Window.

### 2. Connect the folder

Press "Connect folder". Aseprite asks twice, once to write and once to read. Each time check
"Don't show this specific alert again for this script", then allow it. Never check
"Give full trust to this script": BitBrain does not need it.

<p align="center">
  <img src="docs/media/connect.gif" width="968" alt="Connecting the folder: press Connect folder, check the box and allow, twice.">
</p>

The prompt names one small file, `bb/files.lua`. It is the only file in the extension that touches
your disk, it refuses to write outside the shared folder, and it is short enough to
[read before you check the box](extension/bb/files.lua). The
[setup guide](docs/SETUP.md#what-the-permission-covers) says exactly what the permission covers.

### 3. Bring your assistant

| You use | Do this |
|---|---|
| **Claude Code or the Claude desktop app** | Run `/plugin marketplace add Alexdlc5/BitBrain_for_Aseprite`, then `/plugin install bitbrain@bitbrain`. After that say "answer Aseprite", "draw me a paper lantern" or "keep watching", or type `/bitbrain:draw`. |
| **Another coding agent** (Codex, Gemini CLI, Cursor, Copilot and others) | Open it in the shared folder (More... > "Folder and help" in the BitBrain window shows where it is; usually `BitBrain` in your home folder) and say "answer the BitBrain request". The folder's `AGENTS.md` (or `BITBRAIN-PLAYBOOK.md`, if you edited `AGENTS.md` yourself) has everything it needs; many agents read that file by themselves, and you can always tell yours to read it first. To have it set itself up properly, open this repository in it and say: *"Read AGENTS.md and docs/PORTING.md, then set BitBrain up for you."* |
| **Any chat window** (ChatGPT, Gemini, Claude.ai and others) | Choose More... > "Assistant" > "A chat window" once. From then on "Ask for options" copies the request for you: paste it into the chat, copy the whole answer, press "Paste reply". The options appear at once. |
| **One API key** (optional) | Choose More... > "Assistant" > "An AI service, with my API key", paste the key and press OK. One [OpenRouter](https://openrouter.ai/keys) key reaches Claude, GPT, Gemini and many more: leave Model empty for Claude Opus, or type any model OpenRouter lists. Anthropic, OpenAI and Google keys work too. "Ask for options" then sends the request itself, and the options arrive on their own. |

Then choose More... > "Test my assistant" and ask your assistant to answer it. When the button
reads "Show options", press it: the practice drawing opens in a small file of its own, and you know
the connection works.

More detail, and what to do when something does not work: [docs/SETUP.md](docs/SETUP.md).

<p align="center"><img src="docs/brand/divider.png" width="800" alt=""></p>

## How a piece goes

Say what you are making, choose a canvas size and a palette, and press "New piece". Or open
something you already drew and press "Use my open artwork".

<p align="center">
  <img src="docs/media/workflow.gif" width="580" alt="Starting a piece and taking it through Shape, Color and Detail: ask for options, look at them on the canvas, use one, approve.">
</p>

<p align="center">
  <img src="docs/media/stages.png" width="800" alt="The same piece after Shape, Color and Detail, and as a four-frame Motion.">
</p>

| Step | What you get |
|---|---|
| **Shape** | one solid outline shape, no detail |
| **Color** | flat color areas inside the approved shape |
| **Detail** | shading, highlights and small features on the approved colors |
| **Variation** (any number) | a new one-frame take on the finished still, in your own words |
| **Motion** (any number) | an animation of the finished still, or of a variation, over a few frames, in your own words |

Every step works the same way, with one main button that changes as you go:

1. **Ask for options.** Type a direction if you have one ("rounder", "warmer light from the left")
   and choose how many options you want.
2. **Show options.** They appear as thumbnails. Click one to see it on the canvas. Nothing of yours
   has changed yet.
3. **Use this one**, or discard them all.
4. **Draw on it** with Aseprite's own tools, as much as you like.
5. **Approve and go on.** The step is now protected and the next one builds on it.

You can also draw any step entirely yourself and approve it, and skip Shape or Color.

### Your pixels are kept

Change a draft by hand and ask again: every pixel you touched comes back exactly as you left it,
in every new option.

<p align="center">
  <img src="docs/media/edits.gif" width="580" alt="Drawing on a draft, asking for changes, and getting options that keep the hand-drawn pixels.">
</p>

### Animation

A Motion step adds frames to the timeline under their own tag, each starting as a copy of your
finished still or of one of its variations. You set the speed and the loop yourself, pin the frames you are happy with, and
export through Aseprite's own dialogs as a GIF, a PNG sequence or a sheet.

<p align="center">
  <img src="docs/media/motion.gif" width="888" alt="Adding a motion, stepping through its frames, approving it, and choosing its tag in Aseprite's export.">
</p>

<p align="center">
  <img src="docs/media/result.gif" width="256" alt="The finished animation, exported from Aseprite."><br>
  <sub>The piece from the recordings above, exported from Aseprite as it came out.</sub>
</p>

The full walk-through, the More... menu and the keyboard commands are in
[docs/WORKFLOW.md](docs/WORKFLOW.md).

<p align="center"><img src="docs/brand/divider.png" width="800" alt=""></p>

## You control the prompts

Every request your assistant receives is a readable text file, and its wording is yours.

- More... > "Edit the prompts" puts the built-in texts into the `prompts` folder inside the shared
  folder. Edit any of them in a text editor; your version is used from the next request. Delete a
  file to get the original back.
- `prompts/house-style.md` holds your standing notes, added to every request: "light from the top
  left", "never pure black", "two shades per color at most".
- Or direct from chat: tell your assistant "draw me three versions with a thicker handle" and it
  raises the request for the step you are on. You still choose and approve in Aseprite.

Changing the prompts changes how the assistant is asked. It cannot weaken the three rules, which
are enforced after the reply comes back.

## Not only Claude

Nothing in BitBrain is tied to one company's model. The exchange is plain files:
a request in Markdown, a reply in JSON, checked by the extension before anything is shown. A chat
window or an API key from any of the services above reaches the same request by a shorter road.

If your assistant is not listed above, open this repository in it and ask it to read
[AGENTS.md](AGENTS.md) and [docs/PORTING.md](docs/PORTING.md) and prepare BitBrain for itself. Those
two files tell it what to adapt (where its instructions live, its own command, prompts tuned to its
model) and what it must leave alone. The contract is in [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Limits

- **Canvas:** up to 64 pixels a side is recommended and 96 is the maximum. Larger grids are slow
  for an assistant to write and more likely to come back malformed.
- **Colors:** the drawings of one step can use up to 62 colors. A larger palette works, but only
  62 of its colors are offered to the assistant at a time, and the request says how many were left out.
- **Quality depends on the assistant.** BitBrain guarantees the three rules and rejects malformed
  replies. It cannot make a weak model draw well. Small canvases and clear directions help most.
- **One request waits at a time,** and a reply takes as long as your assistant takes.
- **Tested on Windows** with Aseprite 1.3.18, by the automated tests and by hand in the real window.
  macOS and Linux are expected to work and are untested.

## Documentation

| | |
|---|---|
| [docs/SETUP.md](docs/SETUP.md) | Installing, connecting the folder, each kind of assistant, troubleshooting |
| [docs/WORKFLOW.md](docs/WORKFLOW.md) | Every step, the More... menu, animation tools, prompts, keyboard commands |
| [docs/PORTING.md](docs/PORTING.md) | Using and adapting BitBrain with any assistant |
| [docs/PROTOCOL.md](docs/PROTOCOL.md) | The file contract between the extension and an assistant |
| [extension/assistant/PLAYBOOK.md](extension/assistant/PLAYBOOK.md) | The instructions the drawing assistant follows |
| [AGENTS.md](AGENTS.md) | Notes for coding agents, and people, changing the code |

## Development

```
python tests/run_all.py
python build.py
```

The first runs the Python unit tests and, when Aseprite is found, a syntax check of every Lua file
and the end-to-end test in Aseprite's batch mode, with a temporary settings folder so your own
Aseprite setup is not touched. The second packs `extension/` into `dist/`. Python is used only for
tests and tools; the extension itself is Lua and needs nothing but Aseprite.

## Credits and license

BitBrain is released under the [MIT license](LICENSE).

The logo uses eight colors of DawnBringer 32, the palette Aseprite starts with. Text in the
images on this page is set in the Aseprite Font by David Capello, licensed
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The recordings show Aseprite's default
theme.

BitBrain is an independent extension. It is not made or endorsed by Igara Studio, the makers of
Aseprite.
