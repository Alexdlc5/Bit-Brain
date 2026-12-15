<p align="center"><img src="brand/logo-64.png" width="64" alt=""></p>

# Setting BitBrain up

Three things, once: install the extension, connect the folder, and bring your assistant.
It takes a few minutes. Nothing here needs an API key or an account.

- [1. Install the extension](#1-install-the-extension)
- [2. Connect the folder](#2-connect-the-folder)
- [3. Bring your assistant](#3-bring-your-assistant)
- [4. Check that it works](#4-check-that-it-works)
- [When something does not work](#when-something-does-not-work)
- [Removing BitBrain](#removing-bitbrain)

## 1. Install the extension

1. Download `bitbrain-0.4.0.aseprite-extension` from the
   [Releases page](https://github.com/Alexdlc5/BitBrain_for_Aseprite/releases). To build it yourself instead, run
   `python build.py` in this repository; the file is written to `dist/`.
2. In Aseprite choose Edit > Preferences > Extensions > Add Extension and pick the file.
3. Open the window from Sprite > BitBrain > Open / Close Window.

BitBrain needs Aseprite 1.3.14 or later.

## 2. Connect the folder

BitBrain and your assistant never talk to each other directly. They share one ordinary folder:
BitBrain writes a request there as a text file, your assistant writes its reply there, and BitBrain
checks the reply before showing you anything. The window suggests a folder named `BitBrain`,
usually in your home folder (in your Documents folder when the home folder's name cannot be used
safely). You can type another one. An empty folder works, and so does one BitBrain made before,
as long as you have not changed its `CLAUDE.md` or the first line of its `AGENTS.md`. A folder that
already holds an `AGENTS.md`, `CLAUDE.md`, `status.json`, `ask.json` or `ask-result.md` of your own,
or a `prompts` or `jobs` folder with something in it, is refused, so nothing of yours is used or
overwritten.

<p align="center">
  <img src="media/connect.gif" width="968" alt="Connecting the folder: press Connect folder, check the box and allow, twice.">
</p>

1. Keep the folder shown, or type another, and press "Connect folder".
2. Aseprite shows its own "Security" prompt, saying a script wants to **write** a file. Check
   "Don't show this specific alert again for this script", then press "Allow Write Access".
3. A second prompt says the script wants to **read** that file. Check the same box, then press
   "Allow Read Access".

That is all. If you decline a prompt nothing is connected, and you can press the button again.

### What the permission covers

Aseprite protects your files from scripts by asking before a script touches them, and it names the
script that is asking. For BitBrain that is always the same small file, `bb/files.lua`.

- Aseprite grants the permission to that script file, not to a folder. After you check the box
  twice, `bb/files.lua` can read and write files without Aseprite asking again, including after a
  restart. The same permission lets it use the clipboard (for a chat window) and load Aseprite's
  bundled palettes.
- The limit to the shared folder is enforced by the code in that file. It refuses to write anywhere
  outside the shared folder, and it reads only there and in the extension's own folder.
- It is the only file in the extension that makes such calls, and it is short and written to be
  read: [extension/bb/files.lua](../extension/bb/files.lua).
- Never check "Give full trust to this script": BitBrain does not need it.
- BitBrain itself goes online only if you give it an API key (see "One API key" below). Then
  `bb/files.lua` starts `curl` in the background to send each request to the service you chose,
  and nothing else. Without a key it never runs a program or opens a connection.

## 3. Bring your assistant

BitBrain works with whichever AI assistant you already use. Pick the row that fits.

### Claude Code, or a Code session in the Claude desktop app

Install the plugin once:

```
/plugin marketplace add Alexdlc5/BitBrain_for_Aseprite
/plugin install bitbrain@bitbrain
```

Then, in any session, type `/bitbrain:draw`, or simply say what you want:

| Say | What happens |
|---|---|
| "answer Aseprite" | It answers the request that is waiting. |
| "draw me a paper lantern, three versions" | It raises a request for the step you are on and answers it. |
| "keep watching" | It waits for requests and answers each one as you press "Ask for options", until you tell it to stop. |

The plugin is a convenience, not a requirement. If you open Claude with the shared folder as its
working folder, it reads the instructions BitBrain placed there and you can say the same things.

### Another coding agent (Codex, Gemini CLI, Cursor, Copilot and others)

The shared folder contains a file named `AGENTS.md` with everything a drawing assistant needs to
know. Many coding agents read that file by themselves; if yours does not, tell it to read
`AGENTS.md` first. If you have edited that `AGENTS.md` yourself, BitBrain never overwrites it:
after an update it puts its new instructions beside it as `BITBRAIN-PLAYBOOK.md`, and "Folder and
help" says so. Tell your assistant to read that file instead, or rename it to `AGENTS.md` and add
your own notes at the end.

1. Open your assistant in the shared folder.
2. Say "answer the BitBrain request", or "draw me a paper lantern", or "keep watching".

To have your assistant prepare itself properly (its own command, its own rules file, prompts tuned
to its model), clone this repository, open it in your assistant and say:

> Read AGENTS.md and docs/PORTING.md, then set BitBrain up for you.

[PORTING.md](PORTING.md) tells the assistant what it may adapt and what it must leave alone.
Nothing in the exchange is specific to one company's model.

### Any chat window

No file access needed. Once, choose More... > "Assistant" > "A chat window (copy and paste)" and
press OK. Then, for every request:

1. Press "Ask for options". The request is copied for you.
2. Paste it into the chat and copy the whole answer.
3. Press "Paste reply". The options appear on the canvas at once.

If the answer is malformed, BitBrain says what was wrong and puts a short correction on the
clipboard to paste back into the chat.

### One API key (optional)

BitBrain needs no key. If you would rather not keep an assistant open at all, it can send each
request to an AI service itself:

1. Choose More... > "Assistant" > "An AI service, with my API key".
2. Paste the key. The service is recognized from how the key starts:

   | Key starts with | Service | Model when the field is empty |
   |---|---|---|
   | `sk-or-` | [OpenRouter](https://openrouter.ai/keys): one key for Claude, GPT, Gemini, Llama and many more | Claude Opus 5.5 |
   | `sk-ant-` | [Anthropic](https://console.anthropic.com/) | Claude Opus 5.5 |
   | `sk-` | OpenAI | type a model name |
   | `AIza` | Google | type a model name |

   Any other service that speaks the OpenAI chat format works too: put its address in
   "Other address".
3. Press OK. The first time a request is sent, Aseprite asks once more, this time whether
   `bb/files.lua` may run a program (it starts `curl`): check "Don't show this specific alert again
   for this script" and allow it. "Ask for options" now sends the request, the button reads "Waiting for" the model,
   and "Show options" appears when the drawings arrive. An answer with mistakes is sent back to the
   model with the list of problems, up to three answers in all.

The service charges your account for each request, at its own prices. The key is kept in Aseprite's settings on this computer and is never written to the shared folder.
To stop using it, choose another option in the same window.

## 4. Check that it works

Choose More... > "Test my assistant" and ask your assistant to answer it. This raises a small
practice request that has nothing to do with your artwork. When the button reads "Show options (2)",
press it: a 16 x 16 file opens with one layer per option. The first is visible; switch on the
second layer in the timeline to see the other. Now you know the whole loop works. Close that file and start a piece.

## When something does not work

| What you see | What to do |
|---|---|
| The button stays on "Waiting for your assistant" | Your assistant has not answered. Tell it a request is waiting, or say "keep watching" so it answers by itself from now on. "Cancel request" takes the request back. |
| Your assistant says its file is not being picked up | The BitBrain window has to be open in Aseprite for replies to be picked up. Open it from Sprite > BitBrain > Open / Close Window (the same item closes it). If the window is open and its status line says Aseprite did not allow something, press any button in the window: BitBrain pauses until you act. |
| "The reply was not accepted" | The reply broke a rule of the format, for example a row with too many symbols. Your assistant is told exactly what to fix and tries again by itself; in a chat window, paste the correction that is on the clipboard. |
| Aseprite's Security prompt comes back | The box "Don't show this specific alert again for this script" was not checked. Check it this time. |
| You pressed "Stop Script" by mistake | Press the button again. If Aseprite no longer asks, open Edit > Preferences > Extensions, select BitBrain, and remove and add it again. |
| "BitBrain works in RGB color" | Choose Sprite > Color Mode > RGB Color. "Use my open artwork" offers to convert for you. |
| Your assistant draws badly | Use a smaller canvas, give a clearer direction, ask for fewer options, or add standing notes in `prompts/house-style.md`. BitBrain cannot make a weak model draw well. |
| You want another folder | When nothing is waiting: More... > "Folder and help" > "Use another folder". A request that is waiting is closed when you change folder. |

## Removing BitBrain

In Aseprite choose Edit > Preferences > Extensions, select BitBrain and press Uninstall. Delete the
shared folder if you no longer want it. Your `.aseprite` files stay as they are; BitBrain's layers
in them are ordinary layers.
