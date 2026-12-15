<p align="center"><img src="brand/logo-64.png" width="64" alt=""></p>

# Working in BitBrain

This is the whole workflow, from an empty canvas to an exported animation. If BitBrain is not
installed and connected yet, start with [SETUP.md](SETUP.md).

- [The idea](#the-idea)
- [Starting a piece](#starting-a-piece)
- [One step, start to finish](#one-step-start-to-finish)
- [Drawing on a draft](#drawing-on-a-draft)
- [The steps of a still](#the-steps-of-a-still)
- [Variations](#variations)
- [Motion](#motion)
- [Exporting](#exporting)
- [Directing from chat](#directing-from-chat)
- [Controlling the prompts](#controlling-the-prompts)
- [The More... menu](#the-more-menu)
- [Keyboard commands](#keyboard-commands)
- [What BitBrain adds to your file](#what-bitbrain-adds-to-your-file)
- [Limits](#limits)

## The idea

You direct and your assistant drafts. A piece is built in steps. At each step your assistant offers
a few options, you pick one, change it by hand as much as you like, and approve it. Only then does
the next step start, building on what you approved.

BitBrain holds three rules itself, whatever an assistant sends back:

1. **Output is a suggestion.** Options land on throwaway layers. Nothing replaces your work until
   you press "Use this one".
2. **Your edits are constraints.** Every pixel you change by hand is locked and put back into each
   later option for that step.
3. **Approved work is preserved.** BitBrain never writes to a step you approved. Changing one takes
   an explicit Reopen.

## Starting a piece

Open the window from Sprite > BitBrain > Open / Close Window.

| Field | What to put there |
|---|---|
| **What is it?** | A few words: "a paper lantern", "a tired robot", "a logo mark for a bakery". |
| **Detailed description (optional)** | More about the piece and the style you are after: "brass top, red paper, soft and rounded", "hard-edged, two-tone". |
| **Size** | 16, 24, 32, 48 or 64 pixels a side, or Custom. 32 is a good start. |
| **Palette** | One of the palettes bundled with Aseprite, or "Keep the current palette". |

Press **New piece** to start on an empty canvas. To continue something you already drew, open it
and press **Use my open artwork**: it becomes the Detail draft, ready to be changed, approved,
varied or animated.

## One step, start to finish

<p align="center">
  <img src="media/workflow.gif" width="580" alt="Starting a piece and taking it through Shape, Color and Detail: ask for options, look at them on the canvas, use one, approve.">
</p>

The window has one main button, and it always says what comes next.

| The button reads | What pressing it does |
|---|---|
| **Ask for options** | Writes a request for the step you are on. Type a direction first if you have one, and choose how many options (1 to 4). |
| *Waiting for your assistant* | Nothing: your assistant is drawing. You can go on working meanwhile. "Cancel request" takes the request back. |
| **Show options (2)** | Puts the options on the canvas and their thumbnails in the window. Nothing of yours has changed. |
| **Use this one** | Makes the option you are looking at your draft. "Discard options" drops them all instead. |
| **Ask again** | Instead of "Show options" when the canvas changed since you asked: the options no longer fit, so ask for new ones. |
| **Approve and go on** | Protects the step and moves to the next one. |
| *Beside it:* **Ask for changes** | On a draft: asks for new options that keep every pixel you drew. |
| *Beside it:* **Approve as it is** | On Detail when it already has a drawing (for example flat colors you are happy with): approves it without asking. |
| **Go to** *a step* | On a finished step: takes you to the next step that still needs you. |
| **Add a motion...** | When every step of the piece is finished: starts an animation. "Add a variation..." beside it starts a new take. Both are also in More... whenever Detail is approved. |

Click a thumbnail to see that option on the canvas. Each action is one undo step, so
Edit > Undo works on showing options, using one, approving and the rest.

## Drawing on a draft

<p align="center">
  <img src="media/edits.gif" width="580" alt="Drawing on a draft, asking for changes, and getting options that keep the hand-drawn pixels.">
</p>

A draft is yours. Draw on it with Aseprite's own tools. From then on:

- **Every pixel you changed is locked.** "Ask for changes" brings new options, and each of them has
  your pixels exactly as you left them. The window tells you how many were kept.
- **More... > "Show my locked pixels"** tints them so you can see what is locked.
  **"Unlock my pixels"** releases them.
- **More... > "Only change inside my selection"** limits the next request to the area you selected
  with Aseprite's selection tools. Everything outside it comes back untouched.

You can also draw a whole step yourself and approve it without asking for anything.

## The steps of a still

<p align="center">
  <img src="media/stages.png" width="800" alt="The same piece after Shape, Color and Detail, and as a four-frame Motion.">
</p>

| Step | What you get | Good directions |
|---|---|---|
| **Shape** | One solid outline shape, no detail. | "taller", "a wider base", "seen slightly from above" |
| **Color** | Flat color areas inside the approved shape. | "warm paper, dark frame", "only three colors" |
| **Detail** | Shading, highlights and small features on the approved colors. | "light from the top left", "less noise in the middle" |

Shape and Color can be skipped (More... > "Skip this step"). The Step list at the top of the window
shows where each step stands and lets you look at any of them.

To change a step you already approved, choose More... > "Reopen this step". Later steps that were
built on it are marked "check again", so you can see what may no longer fit.

If you change an approved layer by hand, BitBrain notices and asks which you want: More... offers
"Keep my changes" and "Put back the approved" version.

## Variations

Once the Detail step is approved, More... > "Add a variation..." adds a new one-frame take on your
finished still, described in your own words: "lit from inside", "winter colors", "seen from
behind". It starts as a copy of the still and goes through the same ask, show, use, approve loop.
Add as many as you like.

## Motion

<p align="center">
  <img src="media/motion.gif" width="888" alt="Adding a motion, stepping through its frames, approving it, and choosing its tag in Aseprite's export.">
</p>

More... > "Add a motion..." asks three things:

| Field | Meaning |
|---|---|
| **What moves?** | "sways gently in the wind", "the flame flickers", "blinks twice". |
| **Start from** | The still, or one of your approved variations. |
| **Frames** | 2 to 24. Four to eight is a good start. |

The frames are added to the timeline under their own tag, each starting as a copy of the artwork
you chose. On a Motion step the window also shows:

- **Speed (fps)** and **Loop** (Forward, Reverse, Ping-pong). You set these; the assistant never
  does. They apply at once.
- **Play / Stop.**
- **More... > "Pin this frame"**: a pinned frame is kept exactly as it is in every later option.
  Pin the frames you are happy with and ask again for the rest.
- **More... > "Turn onion skin on"**, to see the neighboring frames through the one you are on.

Hand-drawn pixels are kept frame by frame, just as in a still.

## Exporting

More... > "Export..." and "Export as a sheet..." open Aseprite's own export dialogs, so you choose
the format and every option there: an animated GIF, a PNG sequence, or a sheet of frames. Aseprite
exports the visible layers, so BitBrain's hidden bookkeeping layers stay out of the result.
Whichever step you are looking at, the export shows the whole piece, and afterwards the canvas looks
as it did before. While options are on screen, export is refused: pick one or discard them first.

<p align="center">
  <img src="media/result.gif" width="256" alt="The finished animation, exported from Aseprite.">
</p>

## Directing from chat

With an assistant that works in the shared folder, you do not have to press "Ask for options" each
time. Talk to it instead:

- **"Draw me three versions with a thicker handle."** The assistant asks BitBrain to raise a
  request for the step you are on, answers it, and tells you the options are waiting. You still
  press "Show options" and choose.
- **"Keep watching."** The assistant waits for requests and answers each one as you press "Ask for
  options", until you tell it to stop.

The assistant cannot start a piece, change step, use an option or approve anything. Those stay in
the window. The BitBrain window has to be open for replies to be picked up.

## Controlling the prompts

Every request your assistant receives is a readable text file in the shared folder, under
`jobs/`. Its wording is yours to change.

- **More... > "Edit the prompts"** puts the built-in texts into the `prompts` folder inside the
  shared folder. There is one for the introduction, one for each kind of step and one for the reply
  format. Edit any of them in a text editor; your version is used from the next request. Delete a
  file to get the original back.
- **`prompts/house-style.md`** holds your standing notes, added to every request: "light from the
  top left", "never pure black", "two shades per color at most". You can also ask your assistant
  to add a note there for you.

Changing the prompts changes how the assistant is asked. It cannot weaken the three rules: those
are enforced after the reply comes back, whatever the request said.

## The More... menu

The menu shows only what applies at the moment.

| Entry | When it shows | What it does |
|---|---|---|
| Keep my changes to ... / Put back the approved ... | an approved layer was changed by hand | Accepts your change as the approved version, or restores the approved one. |
| Skip this step | on Shape or Color, before approval | Moves on without that step. |
| Reopen this step | on an approved or skipped step | Makes it changeable again and marks later steps "check again". |
| Add a variation... / Add a motion... | after Detail is approved | Adds a new step. |
| Remove this step | on a variation or a motion | Removes the step and its frames. Edit > Undo brings it back. It is refused while one of those frames holds another step's work (which can happen after a timeline tag was moved or made again), and while a motion starts from this variation: remove that motion first. |
| Show / Hide my locked pixels | the step has locked pixels | Tints the pixels you drew by hand. |
| Unlock my pixels | the step has locked pixels and is not finished | Lets new options change them again. |
| Pin / Unpin this frame | on a motion that is not finished, on one of its frames | Keeps the frame you are on exactly as it is. |
| Only change inside my selection | on a step that is not finished | Limits the next request to your selection. |
| Turn onion skin on / off | a piece is open | Shows the neighboring frames. |
| Export... / Export as a sheet... | a file is open | Opens Aseprite's export dialogs. |
| Cancel the waiting request | a request is waiting | Takes the request back; your assistant is told not to answer it. |
| Copy request / Paste reply | a request is waiting | For working through a chat window from the menu. |
| Assistant: ... | always | Where requests go: your assistant in the shared folder, a chat window (Ask copies, Paste reply shows), or an AI service with your API key. |
| Edit the prompts | always | Puts the request texts where you can edit them. |
| Test my assistant | always | Raises a small practice request. |
| Folder and help | always | Shows the shared folder; copy its path or choose another. |

## Keyboard commands

The most used actions are also commands under Sprite > BitBrain, so you can give them keys in
Edit > Keyboard Shortcuts:

- Open / Close Window
- Ask for Options
- Preview Next Option, Preview Previous Option
- Use Previewed Option
- Approve Step

## What BitBrain adds to your file

Your piece is an ordinary `.aseprite` file. BitBrain adds one layer group to it, named
**BitBrain**, holding:

- **1 Shape**, **2 Color**, **3 Artwork**: the layers you and your assistant work on.
- **Options (pick one)**: where options sit while you choose. It appears when you press Show
  options and goes away when you use one or discard them.
- **BitBrain memory (leave as is)**: a hidden group of memory layers. This is how BitBrain knows
  which pixels are yours, which frames are pinned, and what you approved.

Variations and motions also add frames to the timeline, each with its own tag. A tag can be renamed
freely. Moving one over another step's frames, or deleting one, pauses the steps on that layer until
you move it back or use Edit > Undo; the window names the tag. "Put back the approved ..." is
refused when a step's tag no longer covers the frames that were approved, so it never paints over
other drawing.

The piece's progress is stored inside the file and comes back when you reopen it. Layers of your
own, outside that group, are never touched.

## Limits

- **Canvas:** up to 64 pixels a side is recommended and 96 is the maximum.
- **Colors:** the drawings of one step can use up to 62 colors. A larger palette works, but only
  62 of its colors are offered to the assistant at a time.
- **Color mode:** RGB.
- **One request waits at a time,** and a reply takes as long as your assistant takes.
- **Quality depends on the assistant.** BitBrain guarantees the three rules and rejects malformed
  replies. It cannot make a weak model draw well.
