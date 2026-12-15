-- The BitBrain window.
--
-- The logic is a model that needs no window: UI.model() says what the window
-- should show right now, and UI.act() does what pressing something would do.
-- The Dialog further down is a thin skin over those two, which is why the whole
-- flow can be driven in batch mode, where there are no dialogs and no timers.
--
-- Nothing here touches a file or the clipboard itself: that goes through
-- exchange.lua and files.lua. The timer only looks into the shared folder and
-- refreshes the window. Options reach the canvas only when the person presses
-- "Show options", and replace nothing until they press "Use this one".
return function(import)
  local F, X = import("files"), import("exchange")
  local S, C, P = import("state"), import("canvas"), import("pipeline")
  local presets = import("presets")
  local A = import("api")
  local UI = {}

  local TITLE = "BitBrain"
  local MIN_SIDE = 8
  local POLL_SECONDS = 0.7
  -- The window is a narrow column beside the canvas. Aseprite fixes its width
  -- when it opens and afterwards only lets the height follow what is shown, so
  -- the width is claimed up front and text is broken into lines that fit it.
  -- Text sits to the right of the field names, whose column is wider in some
  -- sections than in others: the thumbnails keep to a width that always fits.
  local CONTENT_WIDTH, THUMBS_WIDTH, LINE = 240, 200, 38
  -- The hint and the option's name always take the same rows, so the buttons
  -- below them never move between two clicks. The status line is last and may grow.
  local HINT_LINES, LABEL_LINES, STATUS_LINES = 3, 2, 4
  -- A list or a button sizes itself to its longest text, which would widen the
  -- window: step names and button texts are cut to this many characters.
  local LIST = 34
  local WAITING = "Waiting for your assistant"
  local BUSY = "Aseprite is waiting for an answer in another window. Answer it, then try again."
  local EXPLAIN = "BitBrain and your assistant work through one shared folder."
  local GUIDE = "Aseprite will ask twice: once to write, once to read. Each time check 'Don't show this "
    .. "specific alert again for this script', then Allow. It names one small file, bb/files.lua, "
    .. "which writes only inside this folder."
  local HELP = {
    "Your assistant works in the folder below. Its instructions are in AGENTS.md there: ask it to read "
      .. "that file, then to answer the request that is waiting.",
    "With a chat window instead, or an API key: choose More... > Assistant. With a chat window, Ask for options "
      .. "copies the request; paste it into the chat, copy the whole answer, then press Paste reply. With a key, "
      .. "BitBrain sends the request itself.",
    "Whatever your assistant draws arrives as options. Nothing replaces your work until you press Use this one.",
  }
  -- In place of HELP's first paragraph when the folder's AGENTS.md is the
  -- person's own (see exchange.lua, writeInstructions).
  local KEPT_HELP = "Your assistant works in the folder below. BitBrain did not overwrite the AGENTS.md there, "
    .. "because it may hold your own notes: its instructions are beside it, in BITBRAIN-PLAYBOOK.md. Ask your "
    .. "assistant to read that file, then to answer the request that is waiting. To have one file again, "
    .. "keep a copy of any notes of yours from AGENTS.md, delete AGENTS.md, rename BITBRAIN-PLAYBOOK.md to "
    .. "AGENTS.md (so that no second copy is left), then add your notes at the end of AGENTS.md."
  local STATUS_WORD = { pending = "to do", draft = "draft", approved = "approved", skipped = "skipped" }
  local LOOPS = {
    { id = "forward", label = "Forward" },
    { id = "reverse", label = "Reverse" },
    { id = "pingpong", label = "Ping-pong" },
  }

  local prefs = {}
  local lastStatus = ""     -- the last result or problem, one sentence
  local folderText          -- what was last typed as the folder to connect
  local onlySelection = false
  local picked = {}         -- option being previewed, per piece and step (view state only)
  local jobOf = {}          -- the request last raised for a piece and step (also kept in the preferences)
  local practice            -- id of the practice request raised from here (also kept in the preferences)
  local unreadable = {}     -- requests whose file could not be read; left alone until the person acts
  local viewing = {}        -- the step looked at, per file, when it is not the file's own (view state only)
  local raisedIn = {}       -- request id -> the open sprite it was raised in (a copy shares the session)
  local looked = {}         -- piece -> steps the window showed in place of the file's own (view state only)
  local runCommand          -- runs one of Aseprite's own windows; see actions.export
  local tries = {}          -- request id -> answers asked of the AI service so far (with an API key)
  local assistantEntry, assistantDialog -- defined further down

  -- Window state; all of it stays nil in batch mode.
  local dlg, timer, siteCode, watched, watchCode
  local quiet, refreshing = false, false
  local applied = {}        -- what each widget was last told, so nothing is set twice
  local handlers = {}       -- button id -> what pressing it does
  local stepIds = {}        -- step label in the list -> step id
  local thumbs, cells = {}, {}
  local customSize = false
  local noteFor, timingFor, modeShown

  -- Small helpers ---------------------------------------------------------------
  -- Space, tab and line ends are spelled out: Lua's own "%s" follows the
  -- system's language settings and would also bite into characters outside ASCII.
  -- Found from both ends without a pattern that backtracks, so a long run of
  -- spaces inside a text costs no more than the text itself.
  local function trim(text)
    text = tostring(text or "")
    local first = text:find("[^ \t\r\n\v\f]")
    if not first then return "" end
    local last = #text
    while text:find("^[ \t\r\n\v\f]", last) do last = last - 1 end
    return text:sub(first, last)
  end

  local function whole(v)
    v = tonumber(v)
    if not v or v % 1 ~= 0 then return nil end
    return math.floor(v)
  end

  local function plural(n, word)
    return n .. " " .. word .. (n == 1 and "" or "s")
  end

  -- The problems in a list from the reply checker, and how many more it found:
  -- a long list ends with one line that counts the ones it left out.
  local function problems(lines)
    local beyond = tonumber(tostring(lines[#lines] or ""):match("^and (%d+) more problem"))
    if not beyond then return lines, 0 end
    local listed = {}
    for i = 1, #lines - 1 do listed[i] = lines[i] end
    return listed, beyond
  end

  -- In batch mode Aseprite has no window: Dialog {} gives nothing there, so no
  -- dialog, alert or timer is ever asked for.
  local function windowed()
    return app.isUIAvailable == true and Dialog ~= nil
  end

  -- Lengths and cuts count whole characters, also outside ASCII.
  local function chars(text)
    return utf8.len(text) or #text
  end

  local function cut(text, n)
    local at = utf8.len(text) and utf8.offset(text, n + 1) or n + 1
    if not at then return text, "" end
    return text:sub(1, at - 1), text:sub(at)
  end

  -- A text of at most n characters, cut with "..." when it is longer.
  local function short(text, n)
    text = tostring(text or "")
    if chars(text) <= n then return text end
    return ((cut(text, n - 3)):gsub(" +$", "")) .. "..."
  end

  -- Break a sentence into lines that fit the window. A word longer than a line
  -- is cut into pieces in one pass along it, so a very long one costs no more
  -- than its length.
  local function wrap(text, width)
    local lines, line, used = {}, "", 0
    for word in tostring(text or ""):gmatch("[^ \t\r\n\v\f]+") do
      local n = chars(word)
      if n > width then
        if line ~= "" then lines[#lines + 1], line, used = line, "", 0 end
        local whole, at = utf8.len(word) ~= nil, 1
        while n > width do
          local stop = whole and utf8.offset(word, width + 1, at) or at + width
          lines[#lines + 1] = word:sub(at, stop - 1)
          at, n = stop, n - width
        end
        word = word:sub(at)
      end
      if line == "" then
        line, used = word, n
      elseif used + 1 + n <= width then
        line, used = line .. " " .. word, used + 1 + n
      else
        lines[#lines + 1], line, used = line, word, n
      end
    end
    if line ~= "" then lines[#lines + 1] = line end
    return lines
  end

  -- Which request belongs to which step is kept in the extension's preferences
  -- as well, so an answer that arrived is found again after Aseprite restarts,
  -- also when the request was raised for the assistant and not from the window.
  local function keepJobs()
    prefs.jobs = next(jobOf) and json.encode(jobOf) or nil
    prefs.practice = practice
  end

  local function keptPractice()
    return type(prefs.practice) == "string" and prefs.practice or nil
  end

  local function keptJobs()
    local kept, out = type(prefs.jobs) == "string" and S.decode(prefs.jobs) or nil, {}
    for k, id in pairs(type(kept) == "table" and kept or {}) do
      if type(k) == "string" and type(id) == "string" then out[k] = id end
    end
    return out
  end

  -- Open files are told apart by comparing them (==), never by name: a file
  -- keeps what the window knows of it through a first save or Save As, and a
  -- copy open beside it is another file. One that is no longer open is
  -- forgotten without being read.
  local function isOpen(spr)
    for _, open in ipairs(app.sprites) do
      if open == spr then return true end
    end
    return false
  end

  local function viewOf(spr)
    local found
    for i = #viewing, 1, -1 do
      local v = viewing[i]
      if not isOpen(v.spr) then
        table.remove(viewing, i)
      elseif v.spr == spr then
        found = v
      end
    end
    return found
  end

  -- What the window shows of an open file: the step looked at (false for the
  -- file's own), the step the file pointed at then, and the step shown.
  local function view(spr, st, active, id)
    local v = viewOf(spr)
    if not v then
      v = { spr = spr }
      viewing[#viewing + 1] = v
    end
    v.session, v.id, v.against, v.shown = st.session, id ~= active and id or false, active, id
    if v.id then
      looked[st.session] = looked[st.session] or {}
      looked[st.session][id] = true
    end
  end

  -- Which stage layers show for a step, as canvas.showStep shows them: those
  -- up to the step's own, without its own while options are on screen.
  local STAGES = { "shape", "colour", "art" }
  local function stageView(step)
    local mine, words, reached = S.KIND_ROLE[step.kind], {}, false
    for i, role in ipairs(STAGES) do
      words[i] = tostring(not reached and not (step.options ~= nil and role == mine))
      if role == mine then reached = true end
    end
    return table.concat(words, ",")
  end

  local function stagesShown(spr)
    local words = {}
    for i, role in ipairs(STAGES) do
      local layer = C.layer(spr, role)
      words[i] = tostring(layer ~= nil and layer.isVisible)
    end
    return table.concat(words, ",")
  end

  -- A file the window sees for the first time (opened, reopened, a copy) is
  -- never changed: the person may have hidden layers with their eye icons, and
  -- the file may have been saved or copied while another step was looked at.
  -- The window follows the canvas instead. When the canvas shows exactly the
  -- layers of one other step of the piece, and not those of the file's own,
  -- that step is the one looked at; when several steps would show the same,
  -- only one the window looked at in this session counts. Otherwise the file's
  -- own step is shown, with the canvas as it is.
  local function canvasStep(spr, st, step)
    local shown = stagesShown(spr)
    if shown == stageView(step) then return nil end
    local matches, seen = {}, {}
    for _, other in ipairs(st.steps) do
      if other.id ~= step.id and stageView(other) == shown then
        matches[#matches + 1] = other
        if (looked[st.session] or {})[other.id] then seen[#seen + 1] = other end
      end
    end
    if #matches == 1 then return matches[1] end
    if #seen == 1 then return seen[1] end
    return nil
  end

  -- The step in front. Looking at another step is not an undo step: it is
  -- remembered here, against the step the file itself points at, and dropped
  -- as soon as that changes (undo, redo, approve, ...). The table returned
  -- points at the step looked at, so an action that saves the piece writes it
  -- into the file along with its own change.
  -- When the step the window shows changes other than by looking (the file's
  -- own step undone or redone, a look dropped), the canvas is put on that
  -- step, so that the window and the canvas never disagree. That changes only
  -- which layers show, never a pixel, and is left to the next repaint while
  -- the timer is running. A file seen for the first time is the other way
  -- round: its canvas stays exactly as it is (layers, active layer, frame) and
  -- the window shows the step the canvas shows (canvasStep).
  local ticking = false
  local function current()
    local spr = app.sprite
    if not spr then return nil end
    local st, why = S.load(spr)
    if not st then return spr, nil, nil, why end
    local v = viewOf(spr)
    local same = v and v.session == st.session
    local step = same and v.id and v.against == st.active and S.step(st, v.id)
    if not step then
      step = S.active(st)
      if ticking then
        -- Left to the next repaint outside the timer.
      elseif same then
        local follow = v.shown ~= step.id
        if follow or v.id then view(spr, st, st.active, step.id) end
        -- Set first, so that this only shows the step and never writes the file.
        st.active = step.id
        if follow then P.setActive(spr, st, step.id) end
      else
        local shown = canvasStep(spr, st, step)
        view(spr, st, st.active, shown and shown.id or step.id)
        step = shown or step
      end
    end
    st.active = step.id
    return spr, st, step
  end

  local function frameNumber()
    local ok, n = pcall(function() return app.frame.frameNumber end)
    return ok and n or nil
  end

  local function key(st, step)
    return st.session .. ":" .. step.id
  end

  -- The option being previewed. The canvas is the truth: the person may have
  -- switched layers with the eye icons, undone a pick, or reopened the file.
  -- Only when it does not show exactly one does the window's memory count.
  local function pickedOption(spr, st, step)
    if not step.options then return 1 end
    local shown, count = nil, 0
    for k, layer in pairs(C.candidates(spr, step.id)) do
      if layer.isVisible then shown, count = k, count + 1 end
    end
    local k = count == 1 and math.tointeger(shown) or picked[key(st, step)] or 1
    return math.max(1, math.min(step.options.n, k))
  end

  local function layerName(spr, step)
    local layer = C.workLayer(spr, step)
    return layer and layer.name or "this step's"
  end

  local function onionOn(spr)
    local ok, on = pcall(function() return app.preferences.document(spr).onionskin.active end)
    return ok and on == true
  end

  -- Requests ------------------------------------------------------------------------
  -- A request as it was raised. After a restart it is read back from the shared
  -- folder; if that fails (Aseprite was told not to allow it) it is not tried
  -- again on every repaint, only once the person does something.
  local function requestOf(id)
    if unreadable[id] then return nil end
    local req = X.request(id)
    if not req and not F.busy then unreadable[id] = true end
    return req
  end

  -- Was request `id` raised in this sprite? A copy of a file carries the same
  -- piece, so while the sprite that raised it is open, only that one counts.
  -- Once it is closed (or after a restart) the piece and step decide alone.
  -- A remembered sprite is only compared, never read: it may be closed.
  local function raisedHere(id, spr)
    local by = raisedIn[id]
    if by == nil then return true end
    for _, open in ipairs(app.sprites) do
      if open == by then return spr ~= nil and open == spr end
    end
    raisedIn[id] = nil
    return true
  end

  -- The request that waits for an answer, and whose it is. The request itself
  -- says which piece and step it was raised for, so this holds after a restart.
  local function waitingJob(spr, st, step)
    local id = X.waiting()
    if not id then return nil end
    local req = requestOf(id)
    return {
      id = id, req = req,
      practice = req ~= nil and req.stage == "practice",
      mine = req ~= nil and st ~= nil and req.session == st.session and req.step == step.id and raisedHere(id, spr),
    }
  end

  -- An accepted reply that is held for this step until the person asks to see it.
  local function heldJob(spr, st, step)
    for _, id in ipairs({ jobOf[key(st, step)] or false, step.job or false }) do
      if type(id) == "string" and id ~= X.waiting() and raisedHere(id, spr) then
        local req = requestOf(id)
        local result = req and req.session == st.session and req.step == step.id and X.ready(id)
        if result then return id, result, req end
      end
    end
    return nil
  end

  -- The answer to the practice request. After a restart the remembered id is
  -- checked once through requestOf; one that cannot be found is dropped, so a
  -- missing folder is not looked for on every repaint.
  local function practiceReady()
    if not practice then return nil end
    if not requestOf(practice) then
      if not F.busy then practice = nil end
      return nil
    end
    local result = X.ready(practice)
    if not result then return nil end
    return #result.options, result
  end

  local function forget(id)
    X.close(id)
    raisedIn[id] = nil
    if practice == id then practice = nil end
    for k, held in pairs(jobOf) do
      if held == id then jobOf[k] = nil end
    end
  end

  -- What a step has outstanding: a request that waits, a reply that is held.
  local function requestsOf(spr, st, step)
    local w = waitingJob(spr, st, step)
    return { waiting = w and w.mine and w.id or nil, held = heldJob(spr, st, step) }
  end

  -- A step that was approved, skipped or removed has no use for them any more.
  local function retire(st, step, requests, reason)
    if requests.waiting and X.waiting() == requests.waiting then
      X.cancel(reason)
      forget(requests.waiting)
    end
    if requests.held then forget(requests.held) end
    jobOf[key(st, step)] = nil
  end

  -- Build the request for a step and put it in the shared folder.
  local function raise(spr, st, step, note, count)
    local req, err = P.request(spr, st, step, { note = trim(note), count = count, onlySelection = onlySelection })
    if not req then return nil, err end
    local superseded = heldJob(spr, st, step)
    local id
    id, err = X.post(req, step.kind)
    if not id then return nil, err end
    if superseded then forget(superseded) end
    jobOf[key(st, step)], raisedIn[id] = id, spr
    return id
  end

  local function jobPaths(id)
    return function(name) return X.jobPath(id, name) end
  end

  -- How a new request reaches the assistant, by the person's choice in More... >
  -- Assistant. An assistant in the folder needs nothing (false is returned); for
  -- a chat window the request goes on the clipboard; with an API key it is sent
  -- at once. Returns the sentence to show, or nil and why not.
  local function deliver(id)
    local mode = A.mode()
    if mode == "chat" then
      local text = X.requestText(id)
      if not text then return nil, "The request could not be read from the shared folder." end
      local ok, err = F.clipSet(text)
      if not ok then return nil, err end
      return "Copied. Paste it into your chat, copy the whole answer, then press Paste reply."
    elseif mode == "api" then
      local ok, use = A.send(id, X.jobDir(id), jobPaths(id), X.requestText(id) or "")
      if not ok then return nil, use end
      tries[id] = 1
      return "Sent to " .. use.model .. ". Options usually arrive within a minute or two."
    end
    return false
  end

  -- A reply was accepted: remember whose it is, and say so in one sentence.
  local function accepted(id, count)
    local req = X.request(id)
    local options = plural(count, "option")
    if req and req.stage == "practice" then
      practice = id
      return "Your assistant answered the practice request. Press Show options (" .. count .. ")."
    end
    if not req then return options .. " arrived." end
    jobOf[req.session .. ":" .. req.step] = id
    local spr, st, step = current()
    if st and req.session == st.session and raisedHere(id, spr) then
      if req.step == step.id then
        return options .. " arrived. Press Show options (" .. count .. ") when you are ready."
      end
      local other = S.step(st, req.step)
      if other then return options .. " arrived for '" .. S.title(other) .. "'. Go to that step to see them." end
    end
    return options .. " arrived for another file. Open it to see them."
  end

  -- The model -----------------------------------------------------------------------
  -- Which of the main button's faces applies, most pressing first.
  local function situation(spr, st, step)
    local s = { waiting = waitingJob(spr, st, step) }
    if st and step.options then
      s.kind = "options"
      return s
    end
    s.practice = practiceReady()
    if s.practice then
      s.kind = "practice"
    elseif s.waiting and (s.waiting.practice or s.waiting.mine) then
      s.kind = "waiting"
    elseif not st then
      s.kind = "start"
    else
      s.id, s.result, s.req = heldJob(spr, st, step)
      if s.id then
        s.kind = "held"
      else
        s.kind = P.hasDraft(spr, st, step) and "draft" or "empty"
      end
    end
    return s
  end

  -- A face of a button: what it says, what pressing it does, and what it passes.
  local function face(text, action, enabled, args)
    return { text = text, action = action, enabled = enabled ~= false, args = args or false }
  end

  -- Options drawn for another canvas size or number of frames cannot be shown.
  -- They are kept all the same: Edit > Undo may bring the old size back.
  local function outdated(spr, step, req)
    if req.width ~= spr.width or req.height ~= spr.height then return true end
    local frames = P.frames(spr, step)
    return frames ~= nil and req.frames ~= #frames
  end

  -- Approved or skipped, and not flagged for a second look: nothing to do here.
  local function finished(step)
    return S.done(step) and step.stale ~= true
  end

  -- Where to go from a finished step: the next step that still wants the
  -- person (one that can be worked on first), or nil when the piece is done.
  local function onward(st, step)
    local _, index = S.step(st, step.id)
    local fallback
    for i = 1, #st.steps - 1 do
      local s = st.steps[(index + i - 1) % #st.steps + 1]
      if not finished(s) then
        if S.available(st, s) then return s end
        fallback = fallback or s
      end
    end
    return fallback
  end

  -- Does the step's layer hold anything on its frames? Detail starts as a copy
  -- of the approved flat colors: no draft of its own, but it may be all the
  -- person wants.
  local function drawn(spr, step)
    local frames, work = P.frames(spr, step), C.workLayer(spr, step)
    for _, f in ipairs(frames or {}) do
      if not C.read(spr, work, f):isEmpty() then return true end
    end
    return false
  end

  local function buttons(spr, st, step, s)
    if s.kind == "options" then
      return face("Use this one", "use"), face("Discard options", "discard")
    elseif s.kind == "practice" then
      return face("Show options (" .. s.practice .. ")", "show"), face("Discard options", "discard")
    elseif s.kind == "waiting" then
      if A.mode() == "chat" then return face("Paste reply", "pasteReply"), face("Cancel request", "cancel") end
      local use = A.current()
      return face(use and short("Waiting for " .. use.model, LIST) or WAITING, false, false), face("Cancel request", "cancel")
    elseif s.kind == "start" then
      return face("New piece", "new"), face("Use my open artwork", "import", spr ~= nil)
    elseif s.kind == "held" then
      local open = S.available(st, step) and true or false
      if open and outdated(spr, step, s.req) then return face("Ask again", "ask"), face("Discard options", "discard") end
      return face("Show options (" .. #s.result.options .. ")", "show", open), face("Discard options", "discard")
    end
    -- A finished step offers the way forward instead of a button that does nothing.
    if finished(step) then
      local other = onward(st, step)
      if other then return face(short("Go to " .. S.title(other), LIST), "step", true, { id = other.id }), false end
      return face("Add a motion...", "addMotion"), face("Add a variation...", "addVariation")
    end
    local open = S.available(st, step) and P.frames(spr, step) ~= nil
    if s.kind == "draft" then
      return face("Approve and go on", "approve", open), open and not S.done(step) and face("Ask for changes", "ask") or false
    end
    local asIs = open and step.kind == "detail" and drawn(spr, step)
    return face("Ask for options", "ask", open), asIs and face("Approve as it is", "approve") or false
  end

  -- Does a text fit the rows kept for the hint?
  local function fits(text)
    return #wrap(text, LINE) <= HINT_LINES
  end

  -- `text` and the first piece of news that still fits after it. News that does
  -- not fit is left out: the step list shows it as well.
  local function withNews(text, news)
    for _, item in ipairs(news or {}) do
      if fits(text .. " " .. item) then return text .. " " .. item end
    end
    return text
  end

  -- A sentence `say(name)` that names something the person named (a layer,
  -- a step, a tag): the name is cut to at most `most` characters, and further,
  -- as little as it takes, so the sentence fits the hint's rows.
  local function named(name, say, most)
    name = tostring(name or "")
    for n = math.min(chars(name), most or LINE * HINT_LINES), 4, -1 do
      local text = say(short(name, n))
      if fits(text) then return text end
    end
    return say(short(name, 4))
  end

  -- A copy of the file shares the piece, but the request is the other one's.
  local function whose(spr, st, waiting)
    local req = waiting.req
    if not (req and st and req.session == st.session) then return "file" end
    if not raisedHere(waiting.id, spr) then return "copy" end
    return S.step(st, req.step) and "step" or "gone"
  end

  -- A request for something other than what is on screen is still waiting:
  -- the news, longest first.
  local function elsewhere(spr, st, waiting)
    local of = whose(spr, st, waiting)
    if of == "step" then
      return { "Your assistant is working on '" .. S.title(S.step(st, waiting.req.step)) .. "'.",
               "Your assistant is working on another step." }
    elseif of == "copy" then
      return { "Your assistant is working on a request for the other open copy of this file.",
               "A request for the other open copy waits." }
    elseif of == "gone" then
      return { "Your assistant is working on a request for a step that is gone.",
               "A request for a step that is gone waits." }
    end
    return { "Your assistant is working on a request from another file.", "A request from another file waits." }
  end

  -- Options that arrived and have not been seen, for another step of this
  -- piece or for another file that is open: the step list shows only the first.
  -- A request stays known while its options are on screen (so that undoing
  -- "Show options" brings the button back), but those are no news.
  local function unseenIn(open, req)
    local theirs = S.load(open)
    local step = theirs and theirs.session == req.session and S.step(theirs, req.step)
    return step and not step.options and true or false
  end

  local function otherFileHolds(spr, st)
    for _, id in pairs(jobOf) do
      local req = id ~= X.waiting() and requestOf(id)
      if req and X.ready(id) then
        local by = raisedIn[id]
        if by ~= nil and isOpen(by) then
          if by ~= spr and unseenIn(by, req) then return true end
        elseif not (st and req.session == st.session) then
          -- After a restart only the piece tells whose it is.
          for _, open in ipairs(app.sprites) do
            if open ~= spr and unseenIn(open, req) then return true end
          end
        end
      end
    end
    return false
  end

  local function heldElsewhere(spr, st, step)
    for _, other in ipairs(st and st.steps or {}) do
      if other.id ~= step.id and not other.options and heldJob(spr, st, other) then
        return { "Options for '" .. S.title(other) .. "' are ready to show.", "Another step has options ready to show." }
      end
    end
    if otherFileHolds(spr, st) then
      return { "Options for another open file are ready to show.", "Another file has options ready." }
    end
    return nil
  end

  -- The step's timeline tag was deleted, or dragged over another step's frames.
  -- A step is also left alone while another step on its layer has lost its
  -- tag, or while its tag covers a frame another approved step marked as its
  -- own (pipeline frameList; P.approvedOwner names that step exactly as the
  -- refusal does): the hint names what to mend. overlapsTag gives the first
  -- step on the same layer whose tag covers one of these frames.
  local TAG = 20
  local function overlapsTag(spr, st, step, frames)
    local mine = {}
    for _, f in ipairs(frames) do mine[f] = true end
    for _, other in ipairs(st.steps) do
      if other.id ~= step.id and S.KIND_ROLE[other.kind] == S.KIND_ROLE[step.kind] then
        for _, f in ipairs(C.frames(spr, other) or {}) do
          if mine[f] then return other end
        end
      end
    end
    return nil
  end

  -- A tag over another step's approved frame, said within the hint's rows.
  -- As in the status, the step's name is cut first but keeps TITLE_LEAST
  -- characters ("Variat..." says nothing), then the tag, then the name again.
  local TITLE_LEAST = 16 -- "Variation: ab..." still says which kind of step
  local function ownerHint(tag, title)
    local function say(t, g)
      return "The tag '" .. g .. "' now covers the approved drawing of '" .. t .. "'. Move it back to carry on."
    end
    local least, most = math.min(chars(title), TITLE_LEAST), math.min(chars(title), LIST)
    for n = most, least, -1 do
      local text = say(short(title, n), short(tag, TAG))
      if fits(text) then return text end
    end
    local text = named(tag, function(g) return say(short(title, least), g) end, TAG)
    if fits(text) then return text end
    return named(title, function(t) return say(t, short(tag, 4)) end, least)
  end

  local function lostFrames(spr, st, step)
    local frames = C.frames(spr, step)
    -- A tag to make again is named whole when the sentence allows it: the
    -- person has to type that exact name.
    if not frames then
      return named(step.tag, function(tag)
        return "The tag '" .. tag .. "' is gone from the timeline. Use Edit > Undo, or add a tag of that name."
      end)
    end
    for _, other in ipairs(st.steps) do
      if other.id ~= step.id and S.KIND_ROLE[other.kind] == S.KIND_ROLE[step.kind] and not C.frames(spr, other) then
        return named(other.tag, function(tag)
          return "The tag '" .. tag .. "' of another step is gone. Use Edit > Undo, or add it again."
        end)
      end
    end
    local owner = not overlapsTag(spr, st, step, frames) and P.approvedOwner(spr, st, step, frames)
    if owner then
      return ownerHint(tostring(step.tag), S.title(owner))
    end
    return named(step.tag, function(tag)
      return "The tag '" .. tag .. "' now overlaps another tag in the timeline. Move it back to carry on."
    end, TAG)
  end

  -- The status's rows --------------------------------------------------------------
  -- A status sentence names steps and timeline tags as the person wrote them
  -- and ends with what to do about it, so a long one is made to fit by cutting
  -- names, never the end.
  local function fitsStatus(text)
    return #wrap(text, LINE) <= STATUS_LINES
  end

  -- `say(show)`, where `show(name)` gives a name as the sentence shows it. The
  -- names in `groups` are cut, as little as it takes, so the sentence fits the
  -- status's rows: those of the first group (all to the same length, and to
  -- no fewer than its `least` characters, else 4) before those of the next
  -- are touched. Also says whether it fits.
  local function fitStatus(say, groups)
    local most = {}
    local function show(name)
      return most[name] and short(name, most[name]) or name
    end
    local text = say(show)
    if fitsStatus(text) then return text, true end
    for _, group in ipairs(groups) do
      local longest = 0
      for _, name in ipairs(group) do longest = math.max(longest, chars(name)) end
      for n = longest, math.min(longest, group.least or 4), -1 do
        for _, name in ipairs(group) do most[name] = n end
        text = say(show)
        if fitsStatus(text) then return text, true end
      end
    end
    return text, false
  end

  -- The pipeline's refusal for a step's frames (frameList), said again so
  -- that it fits: step names are cut before tags, since the tag is what the
  -- person looks for in the timeline, and a tag to make again keeps its
  -- whole name. The cases are told apart in the pipeline's own order.
  local function framesStatus(spr, st, step)
    local tag = tostring(step.tag)
    local frames = C.frames(spr, step)
    if not frames then
      return (fitStatus(function(show)
        return "The timeline tag '" .. show(tag) .. "' is gone. Use Edit > Undo, or put a tag named '" .. tag
          .. "' over its frames again."
      end, { { tag } }))
    end
    for _, other in ipairs(st.steps) do
      if other.id ~= step.id and S.KIND_ROLE[other.kind] == S.KIND_ROLE[step.kind] then
        local theirs, title = tostring(other.tag), S.title(other)
        if not C.frames(spr, other) then
          local text, fitted = fitStatus(function(show)
            return "The timeline tag '" .. theirs .. "' of '" .. show(title) .. "' is gone, so this step is "
              .. "left alone. Use Edit > Undo, or put that tag back over its frames."
          end, { { title, least = TITLE_LEAST } })
          if fitted then return text end
          return (fitStatus(function(show)
            return "Another step's timeline tag '" .. show(theirs) .. "' is gone, so this one is left alone. "
              .. "Use Edit > Undo, or put that tag back."
          end, { { theirs } }))
        end
        if overlapsTag(spr, st, step, frames) == other then
          return (fitStatus(function(show)
            return "The timeline tags '" .. show(tag) .. "' and '" .. show(theirs) .. "' now overlap. "
              .. "Move one back so each covers only its own frames."
          end, { { tag, theirs } }))
        end
      end
    end
    local owner, at = P.approvedOwner(spr, st, step, frames)
    if not owner then return nil end
    local title = S.title(owner)
    return (fitStatus(function(show)
      return "Frame " .. at .. " holds the approved drawing of '" .. show(title) .. "'. Move the timeline tag '"
        .. show(tag) .. "' off that frame, or use Edit > Undo."
    end, { { title, least = TITLE_LEAST }, { tag }, { title } }))
  end

  -- Every occurrence of `name` in `text`, compared as it is (no pattern).
  local function replaceAll(text, name, by)
    local out, at = {}, 1
    while true do
      local i, j = text:find(name, at, true)
      if not i then break end
      out[#out + 1] = text:sub(at, i - 1) .. by
      at = j + 1
    end
    out[#out + 1] = text:sub(at)
    return table.concat(out)
  end

  -- The names of this piece's steps, then of their tags, cut where they
  -- appear in `message`, as named() does for hints. Also says whether it fits.
  local MARK = "\1"
  local TAG_LEAST = 12
  local function namesCut(st, message)
    if message:find(MARK, 1, true) then return message, false end
    -- A short name cut to "S..." says nothing: titles keep as many characters
    -- as framesStatus keeps, tags enough to find them in the timeline. If
    -- that is not enough, a refusal puts its remedy first instead.
    local names, groups, known = {}, { { least = TITLE_LEAST }, { least = TAG_LEAST } }, {}
    for _, step in ipairs(st.steps) do
      for g, name in ipairs({ S.title(step), tostring(step.tag or "") }) do
        if chars(name) > 4 and not known[name] and not name:find(MARK, 1, true) then
          known[name], names[#names + 1] = true, name
          table.insert(groups[g], name)
        end
      end
    end
    -- Longest first, so a name inside a longer one is not taken on its own.
    table.sort(names, function(a, b) return chars(a) > chars(b) end)
    local marked = message
    for i, name in ipairs(names) do marked = replaceAll(marked, name, MARK .. i .. MARK) end
    if marked == message then return message, false end
    return fitStatus(function(show)
      return (marked:gsub(MARK .. "(%d+)" .. MARK, function(i) return show(names[tonumber(i)]) end))
    end, groups)
  end

  -- A text that is still too long: its last sentence, which says what to do,
  -- goes first, so the rows the status shows hold it. The window also puts
  -- the whole text in front of the person (tell).
  local function remedyFirst(text)
    local at, from = nil, 1
    while true do
      local i = text:find(". ", from, true)
      if not i then break end
      at, from = i, i + 2
    end
    if not at then return text end
    return trim(text:sub(at + 2)) .. " " .. text:sub(1, at)
  end

  -- A status sentence within the status's rows. A refusal of a step's frames
  -- is said again by framesStatus; in any other text, names are cut
  -- (namesCut), and if that is not enough a refusal, which ends with what to
  -- do, has that put first instead. The piece is read from the open file as
  -- it is.
  local function statusText(message, refusal)
    message = tostring(message or "")
    if fitsStatus(message) then return message end
    local spr = app.sprite
    local st = spr and S.load(spr)
    if not st then return refusal and remedyFirst(message) or message end
    for _, step in ipairs(st.steps) do
      local frames, why = P.frames(spr, step)
      if not frames and why == message then
        local said = framesStatus(spr, st, step)
        if said and fitsStatus(said) then return said end
      end
    end
    local text, fitted = namesCut(st, message)
    if fitted or not refusal then return text end
    -- Names are kept whole then: the rows shown hold the remedy, and the
    -- remedy may name the tag to look for.
    return remedyFirst(message)
  end

  -- Why a step cannot be worked on yet, within the hint's rows: a step it
  -- starts from is named, cut as it takes.
  local function blockedText(st, step, blocked)
    if fits(blocked) then return blocked end
    local src = S.sourceOf(st, step)
    if src then
      return named(S.title(src), function(title) return "Approve '" .. title .. "' first: this step starts from it." end)
    end
    return blocked
  end

  local function hintFor(spr, st, step, s, why)
    if st and spr.colorMode ~= ColorMode.RGB then return P.NOT_RGB end
    if s.kind == "options" then
      return "Click an option to see it on the canvas, then use it or discard them all."
    elseif s.kind == "practice" then
      return "Your assistant answered the practice request. Show the options to see what it drew."
    elseif s.kind == "waiting" then
      if s.waiting.practice then
        return "The practice request is waiting. Ask your assistant to look in the shared folder."
      end
      return "Your assistant has the request. You can go on drawing meanwhile: your pixels are kept."
    elseif s.kind == "start" then
      if why then return why end
      if s.waiting then return "Your assistant is working on a request from another file. More... can cancel it." end
      if otherFileHolds(spr, nil) then
        return "Options for another open file are ready to show. Bring it to the front to see them."
      end
      if spr then return "Say what you are making, then start a new piece or use the artwork you have open." end
      return "Say what you are making, then press New piece."
    end
    -- Where nothing can be asked, the reason comes first and the news second.
    local open, blocked = S.available(st, step)
    if not open then blocked = blockedText(st, step, blocked) end
    if s.kind == "held" then
      local sent = "Your assistant sent " .. plural(#s.result.options, "option") .. "."
      if not open then return withNews(blocked, { sent }) end
      if outdated(spr, step, s.req) then
        return sent .. " The canvas changed since you asked: ask again, or use Edit > Undo."
      end
      return sent .. " Nothing on the canvas changes until you show them and pick one."
    end
    local changed = P.integrity(spr, st)[1]
    if changed then
      return named(S.title(changed), function(title)
        return "'" .. title .. "' changed after you approved it. More... can keep or undo that."
      end, LIST)
    end
    local news = s.waiting and elsewhere(spr, st, s.waiting) or heldElsewhere(spr, st, step)
    -- Before "Approved and protected": an approved step whose tag is lost or
    -- moved cannot be put back or kept until the tag is mended (P.integrity
    -- leaves it out then), so this is the one thing to say about it.
    if not P.frames(spr, step) then return lostFrames(spr, st, step) end
    if finished(step) then
      if step.status == "approved" then
        return withNews("Approved and protected. To change it, reopen it from More...", news)
      end
      return withNews("Skipped. To do this step after all, reopen it from More...", news)
    end
    if not open then return withNews(blocked, news) end
    if step.stale then
      return withNews("An earlier step was reopened. Check that this still fits, then approve it again.", news)
    end
    if s.waiting then
      for _, busy in ipairs(news) do
        for _, replaces in ipairs({ " Asking here replaces that request.", " Asking here replaces it." }) do
          if fits(busy .. replaces) then return busy .. replaces end
        end
      end
      return "Another request is waiting. Asking here replaces it."
    end
    local say
    if s.kind == "draft" then
      say = function(layer) return "Draw on '" .. layer .. "' freely: your changes are kept. Approve when you are happy." end
    elseif step.kind == "detail" and drawn(spr, step) then
      say = function(layer) return "Draw on '" .. layer .. "', ask for options, or approve it as it is." end
    else
      say = function(layer) return "Ask for options, or draw on the '" .. layer .. "' layer yourself." end
    end
    return withNews(named(layerName(spr, step), say), news)
  end

  -- The step list. Each name is cut so the list never widens the window; what
  -- a step is waiting for shows here too, so it is not lost with the status line.
  local function stepLabels(spr, st)
    local list, seen = {}, {}
    for i, step in ipairs(st.steps) do
      local word = STATUS_WORD[step.status] or tostring(step.status)
      local waiting = waitingJob(spr, st, step)
      if step.options then
        word = "pick an option"
      elseif heldJob(spr, st, step) then
        word = "options ready"
      elseif waiting and waiting.mine then
        word = "asked"
      elseif step.id == st.active and not S.done(step) then
        word = "now"
      end
      if step.stale then word = step.status == "approved" and "check again" or (word .. ", check again") end
      local label = short(S.title(step), LIST - 3 - chars(word)) .. " - " .. word
      -- Two steps may carry the same words; the list needs to tell them apart.
      while seen[label] do label = label .. " " end
      seen[label] = true
      list[i] = { id = step.id, label = label }
    end
    return list
  end

  -- The menu entry names the choice in force, so it is seen without opening it.
  function assistantEntry()
    local mode = A.mode()
    if mode == "chat" then return "Assistant: a chat window..." end
    if mode == "api" then
      local use = A.current()
      return short("Assistant: " .. (use and use.model or "API key"), LIST - 3) .. "..."
    end
    return "Assistant: in the shared folder..."
  end

  local function entry(list, id, text)
    list[#list + 1] = { id = id, text = text }
  end

  -- The More... entries that apply right now, in a fixed order.
  local function menuFor(spr, st, step)
    local list = {}
    if st then
      local changed = P.integrity(spr, st)[1]
      if changed then
        entry(list, "keepEdits", "Keep my changes to " .. S.title(changed))
        entry(list, "restore", "Put back the approved " .. S.title(changed))
      end
      local done = S.done(step)
      if (step.kind == "shape" or step.kind == "colour") and not done then entry(list, "skip", "Skip this step") end
      if done then entry(list, "reopen", "Reopen this step") end
      local detail = S.step(st, "detail")
      if detail and detail.status == "approved" then
        entry(list, "addVariation", "Add a variation...")
        entry(list, "addMotion", "Add a motion...")
      end
      if step.kind == "variation" or step.kind == "motion" then entry(list, "remove", "Remove this step") end
      local locked = P.lockCount(spr, step)
      if C.layer(spr, "lockview") then
        entry(list, "locks", "Hide my locked pixels")
      elseif locked > 0 then
        entry(list, "locks", "Show my locked pixels")
      end
      if locked > 0 and not done then entry(list, "unlock", "Unlock my pixels") end
      -- Pins and the selection only shape the next request, and a step that is
      -- approved or skipped takes none.
      if step.kind == "motion" and not done then
        local index = P.frameIndex(spr, step, frameNumber())
        if index then entry(list, "pin", P.isPinned(spr, step, index) and "Unpin this frame" or "Pin this frame") end
      end
      if not done then
        entry(list, "onlySelection", (onlySelection and "[x] " or "") .. "Only change inside my selection")
      end
      entry(list, "onion", onionOn(spr) and "Turn onion skin off" or "Turn onion skin on")
    end
    if spr then
      entry(list, "export", "Export...")
      entry(list, "sheet", "Export as a sheet...")
    end
    -- Offered wherever the window is, also when the request belongs to a file
    -- or a step that is not in front.
    if X.waiting() then entry(list, "cancel", "Cancel the waiting request") end
    if X.waiting() then
      entry(list, "copyRequest", "Copy request (for a chat window)")
      entry(list, "pasteReply", "Paste reply (from a chat window)")
    end
    entry(list, "assistant", assistantEntry())
    entry(list, "editPrompts", "Edit the prompts")
    entry(list, "practice", "Test my assistant")
    entry(list, "help", "Folder and help")
    return list
  end

  -- `full` adds the menu, which costs a pass over the step's pixels and is only
  -- needed when the menu is about to open.
  local function model(full)
    local m = {
      mode = "connect", folder = folderText or X.root() or X.defaultRoot(),
      steps = {}, active = false, hint = "", status = lastStatus,
      main = face("Connect folder", "connect"), second = false,
      gallery = false, motion = false, menu = {}, waiting = false, ready = false,
    }
    if not X.connected() then
      m.hint = "Choose the folder that BitBrain and your assistant will share."
      return m
    end
    local spr, st, step, why = current()
    local s = situation(spr, st, step)
    m.mode = st and "work" or "start"
    m.folder = X.root() or m.folder
    m.waiting = X.waiting() or false
    m.main, m.second = buttons(spr, st, step, s)
    m.hint = hintFor(spr, st, step, s, why)
    if s.kind == "practice" then m.ready = s.practice end
    if s.kind == "held" then m.ready = #s.result.options end
    if st then
      m.active = step.id
      m.steps = stepLabels(spr, st)
      if step.options then
        local labels = {}
        for k = 1, step.options.n do labels[k] = tostring(step.options.labels[k] or ("option " .. k)) end
        m.gallery = { n = step.options.n, labels = labels, selected = pickedOption(spr, st, step) }
      end
      if step.kind == "motion" then
        local fps, loop = P.timing(spr, step)
        m.motion = { fps = fps, loop = loop }
      end
    end
    if full then m.menu = menuFor(spr, st, step) end
    return m
  end

  -- Actions -------------------------------------------------------------------------
  -- Each returns true and a sentence, or nil and why not. A missing sentence
  -- leaves the status line as it was.
  local actions = {}

  local function piece()
    local spr, st, step, why = current()
    if not st then return nil, why or "Start a piece first." end
    return spr, st, step
  end

  local function confirm(lines, yes)
    if not windowed() then return false end
    return app.alert { title = TITLE, text = lines, buttons = { yes, "Cancel" } } == 1
  end

  function actions.connect(args)
    local folder = trim(args.folder)
    if folder == "" then folder = folderText or X.root() or X.defaultRoot() end
    folderText = folder
    local ok, err = X.connect(folder)
    if not ok then return nil, err end
    folderText, jobOf, practice = nil, {}, nil
    if X.agentsKept() then
      return true, "Connected. BitBrain did not overwrite the AGENTS.md there; your assistant's instructions "
        .. "are in BITBRAIN-PLAYBOOK.md."
    end
    return true, "Connected. Your assistant's instructions are in that folder, in AGENTS.md."
  end

  function actions.disconnect()
    X.disconnect()
    jobOf, practice = {}, nil
    return true, "Disconnected. Connect a folder to go on."
  end

  local function newDocument(w, h)
    local before = app.sprite
    app.command.NewFile { ui = false, width = w, height = h, colorMode = ColorMode.RGB, fromClipboard = false }
    local spr = app.sprite
    if not spr or spr == before or spr.width ~= w or spr.height ~= h then
      spr = Sprite(w, h, ColorMode.RGB)
      app.sprite = spr
    end
    return spr
  end

  local function side(v)
    if v == nil then return 32 end
    v = whole(v)
    return v and v >= MIN_SIDE and v <= P.MAX_SIDE and v or nil
  end

  function actions.new(args)
    local subject = trim(args.subject)
    if subject == "" then return nil, "Say what it is first, in a few words." end
    local w, h = side(args.w), side(args.h)
    if not (w and h) then
      return nil, "Choose a size between " .. MIN_SIDE .. " and " .. P.MAX_SIDE .. " pixels a side."
    end
    -- The palette is fetched before the file is made, so a refusal leaves nothing behind.
    local palette, err
    if type(args.palette) == "string" and args.palette ~= "" then
      palette, err = F.loadPalette(args.palette)
      if not palette then return nil, err end
    end
    local spr = newDocument(w, h)
    if palette then spr:setPalette(palette) end
    local st
    st, err = P.start(spr, { subject = subject, style = trim(args.style) })
    if not st then return nil, err end
    -- A small canvas opens at 100 percent and is hard to see: fit it to the editor, then one
    -- step smaller, so that this window, at the right edge, does not cover the canvas.
    if windowed() then
      pcall(function()
        app.command.FitScreen()
        app.command.Zoom { action = "out", focus = "center" }
      end)
    end
    local big = math.max(w, h) > P.RECOMMENDED_SIDE
    return true, "The first step is the shape. Ask for options, or draw it yourself."
      .. (big and " At this size your assistant will be slow." or "")
  end

  function actions.import(args)
    local spr = app.sprite
    if not spr then return nil, "Open the artwork you want to use first." end
    local subject = trim(args.subject)
    if subject == "" then return nil, "Say what it is first, in a few words." end
    -- Said before anything is converted: a file that is too large stays as it is.
    if spr.width > P.MAX_SIDE or spr.height > P.MAX_SIDE then
      return nil, "BitBrain works on canvases up to " .. P.MAX_SIDE .. " pixels a side. This one is "
        .. spr.width .. " x " .. spr.height .. "."
    end
    if spr.colorMode ~= ColorMode.RGB and not S.load(spr) then
      local agreed = args.convert == true or confirm({
        "BitBrain works in RGB color and this file is not.",
        "Convert it? Edit > Undo brings the old color mode back.",
      }, "Convert")
      if not agreed then return nil, "Left as it is. BitBrain needs the file in RGB color." end
      app.command.ChangePixelFormat { format = "rgb" }
    end
    local st, err = P.import(spr, { subject = subject, style = trim(args.style) })
    if not st then return nil, err end
    return true, "Your artwork is now the Detail draft. Draw on, ask for changes, or approve it."
  end

  -- Looking at a step changes what shows, not the file, so it is no undo step
  -- of its own: Edit > Undo goes straight to the last stroke.
  function actions.step(args)
    local spr, st, step = piece()
    if not spr then return nil, st end
    local target = S.step(st, args.id)
    if not target then return nil, "That step is not part of this piece." end
    if step.options then picked[key(st, step)] = pickedOption(spr, st, step) end
    view(spr, st, S.load(spr).active, target.id)
    C.focus(spr, target, target.options ~= nil)
    if target.options then P.select(spr, target, pickedOption(spr, st, target)) end
    return true
  end

  function actions.ask(args)
    local spr, st, step = piece()
    if not spr then return nil, st end
    local before = waitingJob(spr, st, step)
    local id, err = raise(spr, st, step, args.note, args.count)
    if not id then return nil, err end
    -- Kept in the file too, so a held answer is found again after a restart.
    local req = X.request(id)
    P.asked(spr, st, step, id, req)
    -- Within the status rows: what was left out, and how to reach the
    -- assistant, always; the request this one replaced when there is room.
    local left = req and tonumber(req.palette_left_out) or 0
    local lostColors = left > 0 and (" " .. plural(left, "color") .. " of your palette did not fit and "
      .. (left == 1 and "was" or "were") .. " left out.") or ""
    local sent, problem = deliver(id)
    if sent == nil then return true, "Asked. " .. tostring(problem) .. lostColors end
    if sent then return true, sent .. lostColors end
    local tail = lostColors .. " If your assistant is not watching the folder, tell it a request is waiting."
    if before and not before.mine then
      local replaced = whose(spr, st, before) == "copy" and "Asked, replacing the other open file's request."
        or "Asked, replacing the request that was waiting."
      if #wrap(replaced .. tail, LINE) <= STATUS_LINES then return true, replaced .. tail end
    end
    return true, "Asked." .. tail
  end

  function actions.approve()
    local spr, st, step = piece()
    if not spr then return nil, st end
    local requests = requestsOf(spr, st, step)
    step.job = nil
    local ok, nxt = P.approve(spr, st, step)
    if not ok then return nil, nxt end
    retire(st, step, requests, "the person approved this step")
    if not nxt then return true, "Approved: " .. S.title(step) .. ". Add a variation or a motion, or export it." end
    local again = nxt.status == "approved" and nxt.stale == true
    return true, "Approved: " .. S.title(step) .. ". Next: " .. (again and ("check " .. S.title(nxt) .. " again.")
      or (S.title(nxt) .. "."))
  end

  function actions.cancel()
    local id = X.waiting()
    if not id then return nil, "Nothing is waiting, so there is nothing to cancel." end
    X.cancel("the person canceled this request")
    forget(id)
    return true, "Canceled. Your assistant is told not to answer it."
  end

  local function showPractice()
    local id = practice
    local req, result = X.request(id), X.ready(id)
    local spr, err = P.showPractice(req, result)
    if not spr then return nil, err end
    forget(id)
    -- Only the first option is on screen; the others are on hidden layers.
    return true, "Your assistant is connected. Its drawing is a new " .. spr.width .. " x " .. spr.height
      .. " file with one layer per option, the first one shown."
  end

  function actions.show()
    local spr, st, step = current()
    if practiceReady() and not (st and step.options) then return showPractice() end
    if not st then return nil, "There are no options to show." end
    local id, result, req = heldJob(spr, st, step)
    if not id then return nil, "No options are waiting to be shown for this step." end
    local summary, err = P.receive(spr, st, step, req, result)
    if not summary then return nil, err end
    -- The request stays known until an option is used or all are discarded, so
    -- undoing "Show options" brings the button back.
    jobOf[key(st, step)], picked[key(st, step)] = id, 1
    return true, summary
  end

  function actions.select(args)
    local spr, st, step = piece()
    if not spr then return nil, st end
    if not step.options then return nil, "There are no options on screen for this step." end
    local k = whole(args.k)
    if not k or k < 1 or k > step.options.n then return nil, "There is no such option." end
    if not P.select(spr, step, k) then
      return nil, "That option's layer is gone. Discard the options and ask again."
    end
    picked[key(st, step)] = k
    return true, "Option " .. k .. " of " .. step.options.n .. ": " .. tostring(step.options.labels[k] or "")
  end

  function actions.use(args)
    local spr, st, step = piece()
    if not spr then return nil, st end
    local k = whole(args.k) or pickedOption(spr, st, step)
    local ok, err = P.adopt(spr, st, step, k)
    if not ok then return nil, err end
    local id = jobOf[key(st, step)]
    if id then forget(id) end
    return true, "Option " .. k .. " is now your draft. Draw on it, ask for changes, or approve."
  end

  function actions.discard()
    local spr, st, step = current()
    if st and step.options then
      local ok, err = P.discard(spr, st, step)
      if not ok then return nil, err end
      local id = jobOf[key(st, step)]
      if id then forget(id) end
      return true, "Options discarded. Your draft is unchanged."
    end
    if practiceReady() then
      forget(practice)
      return true, "The practice drawing was dropped."
    end
    local id = st and heldJob(spr, st, step)
    if not id then return nil, "There are no options to discard." end
    forget(id)
    if step.job == id then
      step.job = nil
      app.transaction("Discard options", function() S.save(spr, st) end)
    end
    return true, "Options discarded unseen. Your draft is unchanged."
  end

  function actions.skip()
    local spr, st, step = piece()
    if not spr then return nil, st end
    local requests = requestsOf(spr, st, step)
    step.job = nil
    local ok, nxt = P.skip(spr, st, step)
    if not ok then return nil, nxt end
    retire(st, step, requests, "the person skipped this step")
    return true, "Skipped." .. (nxt and (" Next: " .. S.title(nxt) .. ".") or "")
  end

  function actions.reopen()
    local spr, st, step = piece()
    if not spr then return nil, st end
    local ok, flagged = P.reopen(spr, st, step)
    if not ok then return nil, flagged end
    return true, "Reopened." .. (flagged > 0
      and (" " .. plural(flagged, "later step") .. " may need a second look.") or "")
  end

  -- A new step may take the id of one that Edit > Undo took away. Whatever was
  -- asked for that one describes something else, so it is closed.
  local function fresh(spr, st, step)
    retire(st, step, requestsOf(spr, st, step), "the step this request was raised for is gone")
  end

  function actions.addVariation(args)
    local spr, st = piece()
    if not spr then return nil, st end
    local step, err = P.addVariation(spr, st, args.text)
    if not step then return nil, err end
    fresh(spr, st, step)
    return true, "Added a frame for it, starting as a copy of your still. Ask for options or draw."
  end

  function actions.addMotion(args)
    local spr, st = piece()
    if not spr then return nil, st end
    local frames = args.frames == nil and 4 or tonumber(args.frames)
    local step, err = P.addMotion(spr, st, args.text, args.from or "detail", frames)
    if not step then return nil, err end
    fresh(spr, st, step)
    return true, "Added " .. step.frames .. " frames, each starting as a copy. Ask for options or draw them."
  end

  function actions.remove()
    local spr, st, step = piece()
    if not spr then return nil, st end
    local requests = requestsOf(spr, st, step)
    local ok, err = P.removeStep(spr, st, step)
    if not ok then return nil, err end
    retire(st, step, requests, "the person removed this step")
    return true, "Removed. Edit > Undo brings it back."
  end

  function actions.locks()
    local spr, st, step = piece()
    if not spr then return nil, st end
    -- The tint shows the step afresh, which puts option 1 back in front.
    local k = pickedOption(spr, st, step)
    local on, err = P.toggleLockOverlay(spr, st, step)
    if on == nil then return nil, err end
    if step.options then P.select(spr, step, k) end
    return true, on and "Your locked pixels are tinted. Choose this again to hide the tint." or "Tint hidden."
  end

  function actions.unlock()
    local spr, st, step = piece()
    if not spr then return nil, st end
    local ok, err = P.clearLocks(spr, st, step)
    if not ok then return nil, err end
    return true, "Unlocked. New options may now change those pixels."
  end

  function actions.pin(args)
    local spr, st, step = piece()
    if not spr then return nil, st end
    local index = whole(args.frame) or P.frameIndex(spr, step, frameNumber())
    local on = args.on
    if on == nil then on = not P.isPinned(spr, step, index) end
    local ok, err = P.pin(spr, st, step, index, on)
    if not ok then return nil, err end
    return true, on and ("Frame " .. index .. " is pinned: new options leave it exactly as it is.")
      or ("Frame " .. index .. " is no longer pinned.")
  end

  function actions.onlySelection(args)
    if args.on == nil then onlySelection = not onlySelection else onlySelection = args.on == true end
    if not onlySelection then return true, "Requests may change the whole canvas again." end
    local spr = app.sprite
    if spr and C.selectionMask(spr) then
      return true, "Your next request only changes what is inside your selection."
    end
    return true, "On. Select an area before you ask; with nothing selected the whole canvas may change."
  end

  function actions.onion()
    local spr = app.sprite
    if not spr then return nil, "Open a file first." end
    local ok, on = pcall(function()
      local skin = app.preferences.document(spr).onionskin
      skin.active = not skin.active
      return skin.active
    end)
    if not ok then return nil, "Onion skin could not be switched here. Use View > Show > Onion Skin." end
    return true, on and "Onion skin is on: the frames beside this one show through." or "Onion skin is off."
  end

  -- Exporting is left to Aseprite's own windows: the person chooses everything.
  -- Aseprite exports what is visible, and the canvas shows only the step in
  -- front, so the whole piece is shown around that window and the view put
  -- back afterwards exactly as it was, with any layer the person hid with its
  -- eye icon still hidden. Neither is an undo step.
  local function runAseprite(name)
    if windowed() then app.command[name] { ui = true } end
  end
  runCommand = runAseprite

  local function visibilityOf(layers, out)
    for _, layer in ipairs(layers) do
      out[#out + 1] = { layer = layer, visible = layer.isVisible }
      if layer.isGroup then visibilityOf(layer.layers, out) end
    end
    return out
  end

  local function exportWith(command)
    local spr, st, step = current()
    if st and step.options then
      return nil, "Pick an option or discard them before exporting."
    end
    if not st then
      runCommand(command)
      return true
    end
    local before = visibilityOf(spr.layers, {})
    P.showFinished(spr)
    local ran, err = pcall(runCommand, command)
    for _, was in ipairs(before) do
      pcall(function()
        if was.layer.isVisible ~= was.visible then was.layer.isVisible = was.visible end
      end)
    end
    if not ran then return nil, "Aseprite could not export: " .. tostring(err) end
    return true
  end

  function actions.export()
    return exportWith("SaveFileCopyAs")
  end

  function actions.sheet()
    return exportWith("ExportSpriteSheet")
  end

  function actions.play()
    if windowed() then app.command.PlayAnimation() end
    return true
  end

  function actions.copyRequest()
    local id = X.waiting()
    if not id then return nil, "Nothing is waiting. Ask for options first, then copy the request." end
    local text = X.requestText(id)
    if not text then return nil, "The request could not be read from the shared folder." end
    local ok, err = F.clipSet(text)
    if not ok then return nil, err end
    return true, "The request is on the clipboard. Paste it into your chat."
  end

  function actions.pasteReply(args)
    local id = X.waiting()
    if not id then return nil, "Nothing is waiting for a reply. Ask for options first." end
    local text, err = args.text, nil
    if type(text) ~= "string" then
      text, err = F.clipGet()
      if not text then return nil, err end
    end
    if not text:find("{", 1, true) then
      return nil, "That is not a reply: copy your assistant's whole answer, then choose Paste reply again."
    end
    local ok, result, judged = X.submitText(id, text)
    if ok then
      local said = accepted(id, #result.options)
      -- With a chat window chosen, pasting is the person's own "show me": the
      -- options go on screen at once when they belong to the step in front.
      if A.mode() == "chat" then
        local face = model(false).main
        if face and face.action == "show" and face.enabled then
          local shown, showSaid = actions.show()
          if shown then return true, showSaid end
        end
      end
      return true, said
    end
    -- A reply that was never looked at (it could not be saved, say) has no
    -- mistakes to send back, and the person's copied answer stays on the clipboard.
    if not judged then return nil, tostring(result[1]) end
    local lines = result
    local note = "Your reply was not accepted:\n- " .. table.concat(lines, "\n- ") .. "\nSend the corrected JSON."
    local copied = F.clipSet(note)
    local listed, beyond = problems(lines)
    local n = #listed - 1 + beyond
    local more = n > 0 and (" (and " .. n .. " more)") or ""
    return nil, "The reply was not accepted: " .. tostring(lines[1]) .. more .. "."
      .. (copied and " A note to send back is on the clipboard." or ""), lines
  end

  function actions.editPrompts()
    local folder, err = X.editPrompts()
    if not folder then return nil, err end
    return true, "The texts sent to your assistant are in 'prompts' in the shared folder. Edit them in any text "
      .. "editor; delete one to get the original back."
  end

  function actions.practice()
    -- Raising the practice request would close the one that waits.
    local w = waitingJob()
    if w and not w.practice then
      return nil, "A request is waiting for your assistant. Cancel it or wait for the answer, then test."
    end
    local id, err = X.practice()
    if not id then return nil, err end
    practice = id
    local sent, problem = deliver(id)
    if sent == nil then return true, "Practice request raised. " .. tostring(problem) end
    if sent then return true, "Practice request raised. " .. sent end
    return true, "Practice request raised. Ask your assistant to look in the shared folder."
  end

  function actions.assistant(args)
    if args.mode == nil then return true end
    return A.save(args.mode, args.key, args.model, args.address)
  end

  function actions.copyFolder()
    local root = X.root()
    if not root then return nil, "No folder is connected yet." end
    local ok, err = F.clipSet(root)
    if not ok then return nil, err end
    return true, "The folder's path is on the clipboard."
  end

  local helpDialog

  function actions.help()
    if not windowed() then return true end
    local choice = helpDialog()
    if choice == "copy" then return actions.copyFolder() end
    if choice == "change" then return actions.disconnect() end
    return true
  end

  function actions.timing(args)
    local spr, st, step = piece()
    if not spr then return nil, st end
    local ok, err = P.setTiming(spr, st, step, args.fps, args.loop)
    if not ok then return nil, err end
    local fps, loop = P.timing(spr, step)
    return true, "Plays at " .. fps .. " frames a second, " .. (loop == "pingpong" and "back and forth" or loop) .. "."
  end

  function actions.keepEdits()
    local spr, st = piece()
    if not spr then return nil, st end
    local changed = P.integrity(spr, st)[1]
    if not changed then return nil, "Nothing approved has been changed." end
    local ok, flagged = P.acceptEdits(spr, st, changed)
    if not ok then return nil, flagged end
    return true, "Your changes are now the approved " .. S.title(changed) .. "."
      .. (flagged > 0 and (" " .. plural(flagged, "later step") .. " may need a second look.") or "")
  end

  function actions.restore()
    local spr, st = piece()
    if not spr then return nil, st end
    local changed = P.integrity(spr, st)[1]
    if not changed then return nil, "Nothing approved has been changed." end
    local ok, err = P.restoreApproved(spr, st, changed)
    if not ok then return nil, err end
    return true, "Put back the approved " .. S.title(changed) .. "."
  end

  -- The window: painting -----------------------------------------------------------
  local refresh

  local function rebuildThumbs(m)
    thumbs = {}
    local spr, st, step = current()
    if not (m.gallery and st and step.options) then return end
    local frames = C.frames(spr, step) or { 1 }
    local frame, shown = frames[1], frameNumber()
    for _, f in ipairs(frames) do
      if f == shown then frame = f end
    end
    local layers = C.candidates(spr, step.id)
    for k = 1, step.options.n do
      if layers[k] then
        thumbs[#thumbs + 1] = { k = k, image = C.read(spr, layers[k], frame), selected = k == m.gallery.selected }
      end
    end
  end

  local function paintGallery(ev)
    local gc = ev.context
    local w, h = math.min(gc.width, THUMBS_WIDTH), gc.height
    cells = {}
    if #thumbs == 0 then return end
    local pad = 4
    local cell = math.min(h - pad * 2, (w - pad) // #thumbs - pad)
    for i, t in ipairs(thumbs) do
      local x, y = pad + (i - 1) * (cell + pad), pad
      local iw, ih = t.image.width, t.image.height
      local scale = math.min(cell / iw, cell / ih)
      if scale >= 1 then scale = math.floor(scale) end
      local dw, dh = math.max(1, math.floor(iw * scale)), math.max(1, math.floor(ih * scale))
      gc.color = Color { r = 58, g = 58, b = 66 }
      gc:fillRect(Rectangle(x, y, cell, cell))
      gc:drawImage(t.image, 0, 0, iw, ih, x + (cell - dw) // 2, y + (cell - dh) // 2, dw, dh)
      if t.selected then
        gc.color = Color { r = 255, g = 196, b = 0 }
        gc.strokeWidth = 2
        gc:strokeRect(Rectangle(x, y, cell, cell))
      end
      cells[i] = { x = x, y = y, size = cell, k = t.k }
    end
  end

  local function set(id, prop, value)
    local slot = id .. "." .. prop
    if applied[slot] == value then return end
    applied[slot] = value
    dlg:modify { id = id, [prop] = value }
  end

  -- A sentence is shown as a few labels, one per line: "hint", "hint2", ...
  local function lineId(base, i)
    return i == 1 and base or (base .. i)
  end

  local GUIDE_LINES, EXPLAIN_LINES = wrap(GUIDE, LINE), wrap(EXPLAIN, LINE)
  local SECTION = {
    connect = { "folder", "connect" },
    start = { "subject", "styleLabel", "style", "size", "palette", "new", "import" },
    work = { "step", "note", "count" },
  }
  for i = 1, #EXPLAIN_LINES do table.insert(SECTION.connect, lineId("explain", i)) end
  for i = 1, #GUIDE_LINES do table.insert(SECTION.connect, lineId("guide", i)) end

  local FORWARD = { step = true, addMotion = true }

  -- Which widgets the window shows for a model. Everything else is hidden.
  local function visibility(m, hintLines, statusLines)
    local v = {}
    for mode, ids in pairs(SECTION) do
      for _, id in ipairs(ids) do v[id] = m.mode == mode end
    end
    local connected = m.mode ~= "connect"
    v.customW = m.mode == "start" and customSize
    v.customH = v.customW
    -- While a practice drawing is on its way the two buttons are needed even
    -- though no piece is open.
    v.main = m.mode == "work" or (m.mode == "start" and m.main.action ~= "new")
    -- While a step is on screen the second button's row is always kept, so
    -- More... and the status do not move when there is a second choice and
    -- when there is none (see secondFace).
    v.second = v.main and (m.mode == "work" or m.second ~= false)
    -- A finished step offers the way on, and has nothing to ask with.
    if FORWARD[m.main.action] then v.note, v.count = false, false end
    v.gallery = m.gallery ~= false
    for i = 1, LABEL_LINES do v[lineId("optLabel", i)] = v.gallery end
    v.fps = m.motion ~= false
    v.loop, v.play = v.fps, v.fps
    v.more = connected
    for i = 1, HINT_LINES do v[lineId("hint", i)] = connected end
    for i = 1, STATUS_LINES do v[lineId("status", i)] = i == 1 or i <= #statusLines end
    return v
  end

  -- What the second button shows. A hidden widget gives up its row in
  -- Aseprite's dialogs, so where there is no second choice the button stays,
  -- grayed out and blank: a space keeps a line's height, and no word on it can
  -- be mistaken for something to press.
  local BLANK = " "
  local function secondFace(m)
    if m.second then return m.second.text, m.second.enabled end
    return BLANK, false
  end

  local function fit(text, n)
    local lines = wrap(text, LINE)
    if #lines > n then
      lines[n] = cut(lines[n], LINE - 3) .. "..."
      for i = #lines, n + 1, -1 do lines[i] = nil end
    end
    return lines
  end

  local function setLines(base, n, lines)
    for i = 1, n do set(lineId(base, i), "text", lines[i] or "") end
  end

  local function loopLabel(id)
    for _, l in ipairs(LOOPS) do
      if l.id == id then return l.label end
    end
    return LOOPS[1].label
  end

  local function paintWork(m)
    local labels, chosen = {}, nil
    stepIds = {}
    for i, s in ipairs(m.steps) do
      labels[i], stepIds[s.label] = s.label, s.id
      if s.id == m.active then chosen = s.label end
    end
    local signature = table.concat(labels, "\n")
    if applied["step.options"] ~= signature then
      applied["step.options"] = signature
      dlg:modify { id = "step", options = labels }
    end
    -- The person moves this list themselves, so ask it what it shows.
    if chosen and dlg.data.step ~= chosen then dlg:modify { id = "step", option = chosen } end
    -- A direction belongs to the step it was written for.
    if noteFor ~= m.active then
      if noteFor then dlg:modify { id = "note", text = "" } end
      noteFor = m.active
    end
    if m.gallery then
      local k = m.gallery.selected
      -- Two rows at most, whatever the assistant called it.
      setLines("optLabel", LABEL_LINES,
        fit("Option " .. k .. " of " .. m.gallery.n .. ": " .. (m.gallery.labels[k] or ""), LABEL_LINES))
    end
    if m.motion then
      -- The speed is only written into its field when it changed elsewhere, so
      -- it never fights with what is being typed.
      local now = m.active .. ":" .. m.motion.fps
      if timingFor ~= now then
        timingFor = now
        if whole(dlg.data.fps) ~= m.motion.fps then dlg:modify { id = "fps", text = tostring(m.motion.fps) } end
      end
      local label = loopLabel(m.motion.loop)
      if dlg.data.loop ~= label then dlg:modify { id = "loop", option = label } end
    end
  end

  local ORDER -- every widget id, top to bottom; filled in when the window is built

  local function paint()
    local m = model(false)
    local hintLines, statusLines = fit(m.hint, HINT_LINES), fit(m.status, STATUS_LINES)
    local v = visibility(m, hintLines, statusLines)
    -- Hide before showing, so the window never has to hold two sections at once.
    for _, id in ipairs(ORDER) do
      if not v[id] then set(id, "visible", false) end
    end
    for _, id in ipairs(ORDER) do
      if v[id] then set(id, "visible", true) end
    end
    -- Coming back to the connect section, the field offers the folder again.
    if m.mode == "connect" and modeShown ~= "connect" and dlg.data.folder ~= m.folder then
      dlg:modify { id = "folder", text = m.folder }
    end
    modeShown = m.mode
    setLines("hint", HINT_LINES, hintLines)
    setLines("status", STATUS_LINES, statusLines)
    if v.main then
      set("main", "text", m.main.text)
      set("main", "enabled", m.main.enabled)
    end
    if v.second then
      local text, enabled = secondFace(m)
      set("second", "text", text)
      set("second", "enabled", enabled)
    end
    if m.mode == "start" then set("import", "enabled", app.sprite ~= nil) end
    if m.mode == "work" then paintWork(m) end
    rebuildThumbs(m)
    dlg:repaint()
  end

  function refresh()
    if not dlg or refreshing or quiet then return end
    refreshing = true
    local ok, err = pcall(paint)
    refreshing = false
    if not ok then pcall(function() dlg:modify { id = "status", text = "Display problem: " .. tostring(err) } end) end
  end

  -- Running an action -----------------------------------------------------------------
  -- A problem too long for the status line even with its names cut, or one
  -- that comes with a list, is also put in front of the person, in full.
  local function tell(message, detail, full)
    if not dlg then return end
    local lines = {}
    if detail then
      local listed, beyond = problems(detail)
      local shown = math.min(#listed, 10)
      lines = { "The reply was not accepted:" }
      for i = 1, shown do lines[#lines + 1] = "- " .. tostring(listed[i]) end
      if #listed - shown + beyond > 0 then lines[#lines + 1] = "(and " .. (#listed - shown + beyond) .. " more)" end
    elseif #wrap(message, LINE) > STATUS_LINES then
      lines = wrap(full or message, 60)
    end
    if #lines > 0 then app.alert { title = TITLE, text = lines } end
  end

  function UI.act(action, args)
    local fn = actions[action]
    if not fn then return nil, "BitBrain has no action called '" .. tostring(action) .. "'." end
    if F.busy then return nil, BUSY end
    -- The person is doing something: whatever could not be read is tried again.
    unreadable, F.denied = {}, false
    quiet = true
    local ran, ok, message, detail = pcall(fn, type(args) == "table" and args or {})
    quiet = false
    keepJobs()
    if not ran then ok, message, detail = nil, "Something went wrong: " .. tostring(ok), nil end
    if not ok and not message then message = "That could not be done." end
    if message then lastStatus = statusText(message, ran and not ok) end
    refresh()
    if dlg then app.refresh() end
    if not ok then
      tell(lastStatus, detail, tostring(message))
      return nil, lastStatus
    end
    return true, message and lastStatus or ""
  end

  -- The shared folder -----------------------------------------------------------------
  -- The assistant asked for a request to be raised for the step the person is on.
  local function onAsk(ev)
    local function refuse(why, said)
      X.answerAsk(false, why)
      return said
    end
    local spr, st, step = current()
    if not st then
      return refuse("no piece is open in Aseprite; the person needs to start or open one first",
        "Your assistant asked to draw, but no piece is open here.")
    end
    if step.options then
      return refuse("options are on screen in Aseprite; the person needs to pick one or discard them first",
        "Your assistant asked to draw again. Pick an option or discard them first.")
    end
    if heldJob(spr, st, step) then
      return refuse("options are waiting to be shown in Aseprite; the person needs to look at them first",
        "Your assistant asked to draw again. Show the options it already sent first.")
    end
    -- Raising another would close the one that waits, which may be the person's own.
    local waiting = X.waiting()
    if waiting then
      return refuse("jobs/" .. waiting .. "/request.md is already waiting; answer that one, or the person must "
        .. "cancel it first", "Your assistant asked to draw, but a request is already waiting.")
    end
    local id, err = raise(spr, st, step, ev.note, ev.options)
    if not id then
      return refuse("the step the person is on cannot take a request (" .. tostring(err) .. ")",
        "Your assistant asked to draw, but this step cannot take a request now.")
    end
    X.answerAsk(true, id)
    return "Your assistant raised a request for '" .. S.title(step) .. "'"
      .. (ev.note ~= "" and (": " .. ev.note) or "") .. "."
  end

  -- A request that waited when Aseprite stopped without keeping it was closed
  -- on the first look into the folder (see exchange.lua, syncWaiting). The
  -- person is told what to ask again for: the step, when the request names one
  -- of a piece that is open, else the practice request, else just "it".
  local function lostText(id, said)
    local req = type(id) == "string" and requestOf(id)
    if req and req.stage == "practice" then
      return "Aseprite did not keep the practice request, so your assistant will not answer it. "
        .. "To ask again, choose More... > Test my assistant."
    end
    for _, open in ipairs(req and app.sprites or {}) do
      local st = S.load(open)
      local step = st and st.session == req.session and S.step(st, req.step)
      if step then
        local title = S.title(step)
        return (fitStatus(function(show)
          return "Aseprite did not keep the request for '" .. show(title)
            .. "', so your assistant will not answer it. Ask for it again."
        end, { { title } }))
      end
    end
    return statusText(said)
  end

  -- An answer from the AI service, when the request that waits was sent with
  -- an API key. It is judged like any pasted reply; one with mistakes goes back
  -- to the model with the problems, up to A.ATTEMPTS answers in all.
  local function pollService(events)
    local id = X.waiting()
    if not id or F.busy or F.denied or not F.exists(X.jobPath(id, "api-done.txt")) then return end
    local got = A.collect(jobPaths(id))
    if not got then return end
    local function stop(said)
      X.cancel("the AI service's answer could not be used")
      forget(id)
      if id == practice then practice = nil end
      events[#events + 1] = { kind = "service" }
      lastStatus = statusText(said)
    end
    if got.problem then return stop(got.problem) end
    local ok, result, judged = X.submitText(id, got.text)
    if ok then
      events[#events + 1] = { kind = "reply", id = id, ok = true, count = #result.options }
      return
    end
    if not judged then return stop(tostring(result[1])) end
    local n = (tries[id] or 1) + 1
    if n > A.ATTEMPTS then
      return stop("The model's answer was not accepted " .. A.ATTEMPTS .. " times (" .. tostring(result[1])
        .. "). Ask again, or try another model in More... > Assistant.")
    end
    local sent, err = A.retry(id, X.jobDir(id), jobPaths(id), got.text, result)
    if not sent then return stop("The model's answer had mistakes and could not be sent back: " .. tostring(err)) end
    tries[id] = n
    events[#events + 1] = { kind = "service" }
    lastStatus = "The model's answer had mistakes. It is correcting them (answer " .. n .. " of " .. A.ATTEMPTS .. ")."
  end

  local function poll()
    local events = X.poll()
    if A.mode() == "api" then pollService(events) end
    for _, ev in ipairs(events) do
      if ev.kind == "ask" then
        lastStatus = onAsk(ev)
      elseif ev.kind == "reply" and ev.ok then
        lastStatus = accepted(ev.id, ev.count)
      elseif ev.kind == "reply" then
        lastStatus = "Your assistant's reply had mistakes. It has been told what to fix."
      elseif ev.kind == "problem" and ev.lost then
        lastStatus = lostText(ev.lost, ev.message)
      elseif ev.kind == "problem" then
        lastStatus = statusText(ev.message)
      end
    end
    if #events > 0 then keepJobs() end
    return events
  end

  -- One look into the shared folder. The timer calls this; it never touches the
  -- artwork, and does nothing before a folder is connected or while Aseprite
  -- may be showing one of its permission windows.
  function UI.tick()
    if quiet or F.busy or not X.connected() then return {} end
    ticking = true
    local ok, events = pcall(poll)
    if not ok then
      lastStatus = "The shared folder could not be checked: " .. tostring(events)
      events = {}
    end
    if #events > 0 or not ok then refresh() end
    ticking = false
    return events
  end

  -- The window: collecting what an action needs ------------------------------------------
  local sizeOf, paletteOf = {}, {}

  local function describe(title, lines, fields)
    local d = Dialog { title = title }
    for _, line in ipairs(lines) do
      d:label { text = line }
      d:newrow()
    end
    fields(d)
    d:button { id = "ok", text = "Add" }
    d:button { id = "cancel", text = "Cancel" }
    d:show()
    return d.data.ok and d.data or nil
  end

  local function askVariation()
    local data = describe("Add a variation", { "A new one-frame take on your finished still." }, function(d)
      d:entry { id = "text", label = "What changes?", text = "", focus = true }
    end)
    return data and { text = data.text } or nil
  end

  local function askMotion()
    local _, st, step = current()
    if not st then return {} end
    local labels, ids, chosen = { "The still" }, { ["The still"] = "detail" }, "The still"
    for _, s in ipairs(st.steps) do
      if s.kind == "variation" and s.status == "approved" then
        local label = S.title(s)
        while ids[label] do label = label .. " " end
        labels[#labels + 1], ids[label] = label, s.id
        if s.id == step.id then chosen = label end
      end
    end
    local data = describe("Add a motion", { "An animation of your still, a few frames long." }, function(d)
      d:entry { id = "text", label = "What moves?", text = "", focus = true }
      d:combobox { id = "from", label = "Start from", options = labels, option = chosen }
      d:number { id = "frames", label = "Frames", text = "4", decimals = 0 }
    end)
    return data and { text = data.text, from = ids[data.from], frames = data.frames } or nil
  end

  -- More... > Assistant: how requests reach the assistant. The key fields show
  -- only when they are wanted.
  local MODES = { "Your assistant, in the shared folder", "A chat window (copy and paste)",
                  "An AI service, with my API key" }
  local MODE_IDS = { folder = 1, chat = 2, api = 3 }

  function assistantDialog()
    local now = A.settings()
    local d = Dialog { title = TITLE .. ": assistant" }
    local KEYED = { "key", "model", "address", "note1", "note2" }
    local function keyed(on)
      for _, id in ipairs(KEYED) do d:modify { id = id, visible = on } end
    end
    d:combobox { id = "mode", label = "Requests go to", options = MODES, option = MODES[MODE_IDS[now.mode]],
                 onchange = function() keyed(d.data.mode == MODES[3]) end }
    d:entry { id = "key", label = "API key", text = now.key }
    d:entry { id = "model", label = "Model", text = now.model }
    d:entry { id = "address", label = "Other address", text = now.address }
    d:label { id = "note1", text = "One OpenRouter key reaches Claude, GPT, Gemini and more." }
    d:newrow()
    d:label { id = "note2", text = "Leave Model empty for Claude Opus. Other address: optional." }
    d:button { id = "ok", text = "OK" }
    d:button { id = "cancel", text = "Cancel" }
    keyed(now.mode == "api")
    d:show()
    local data = d.data
    if not data.ok then return nil end
    local mode = data.mode == MODES[2] and "chat" or data.mode == MODES[3] and "api" or "folder"
    return { mode = mode, key = data.key, model = data.model, address = data.address }
  end

  -- The paragraphs of "Folder and help" for the folder now connected.
  local function helpText()
    local paragraphs = {}
    for i, paragraph in ipairs(HELP) do paragraphs[i] = paragraph end
    if X.agentsKept() then paragraphs[1] = KEPT_HELP end
    return paragraphs
  end

  function helpDialog()
    local d = Dialog { title = TITLE .. ": folder and help" }
    for _, paragraph in ipairs(helpText()) do
      for _, line in ipairs(wrap(paragraph, 60)) do
        d:label { text = line }
        d:newrow()
      end
    end
    d:entry { id = "root", label = "Folder", text = X.root() or "" }
    d:button { id = "copy", text = "Copy folder path" }
    d:button { id = "change", text = "Use another folder" }
    d:button { id = "close", text = "Close" }
    d:show()
    local data = d.data
    return data.copy and "copy" or data.change and "change" or nil
  end

  local function loopId(label)
    for _, l in ipairs(LOOPS) do
      if l.label == label then return l.id end
    end
    return nil
  end

  -- What the window would pass to an action; nil when the person backed out.
  local function collect(action)
    if not dlg then return {} end
    local d = dlg.data
    if action == "connect" then
      return { folder = d.folder }
    elseif action == "new" then
      local size = sizeOf[d.size]
      local custom = not size or size.custom
      return { subject = d.subject, style = d.style, palette = paletteOf[d.palette] or false,
               w = custom and d.customW or size.w, h = custom and d.customH or size.h }
    elseif action == "import" then
      return { subject = d.subject, style = d.style }
    elseif action == "ask" then
      prefs.count = whole(d.count) or 2
      return { note = d.note, count = prefs.count }
    elseif action == "timing" then
      return { fps = d.fps, loop = loopId(d.loop) }
    elseif action == "addVariation" then
      return askVariation()
    elseif action == "addMotion" then
      return askMotion()
    elseif action == "assistant" then
      return assistantDialog()
    end
    return {}
  end

  -- `given` is what a button's face carries itself (the step to go to, say).
  local function run(action, given)
    local args = collect(action)
    if not args then return nil end
    for k, value in pairs(type(given) == "table" and given or {}) do args[k] = value end
    return UI.act(action, args)
  end

  local function cycle(delta)
    local spr, st, step = current()
    if not (st and step.options) then return nil, "There are no options on screen." end
    return UI.act("select", { k = (pickedOption(spr, st, step) - 1 + delta) % step.options.n + 1 })
  end

  -- The window: events ----------------------------------------------------------------
  -- Edit > Undo and Redo make a layer they bring back the active one, which can
  -- be a layer the extension keeps for itself. The person is put back on the
  -- working layer of the step the window shows before the next stroke.
  local function changed(ev)
    local ok, fromUndo = pcall(function() return ev.fromUndo end)
    if ok and fromUndo then
      local spr, _, step = current()
      if step then P.leaveMemory(spr, step, true) end
    end
    refresh()
  end

  local function watch(spr)
    if watched == spr then return end
    if watched and watchCode then pcall(function() watched.events:off(watchCode) end) end
    watched, watchCode = spr, nil
    if spr then watchCode = spr.events:on("change", changed) end
  end

  local function onSiteChange()
    watch(app.sprite)
    refresh()
  end

  local function pressFace(which)
    return function()
      local f = model(false)[which]
      if f and f.enabled and f.action then run(f.action, f.args) end
    end
  end

  -- The entries are built when the menu opens, so they always fit the moment.
  -- The choice is acted on once the menu has gone, whichever way round
  -- Aseprite reports the two.
  local function openMenu()
    local entries = model(true).menu
    if #entries == 0 then return end
    local menu = Dialog {}
    local chosen, gone = nil, false
    local function go()
      local id = chosen
      chosen = nil
      if id then run(id) end
    end
    for _, item in ipairs(entries) do
      menu:menuItem { text = item.text, onclick = function()
        chosen = item.id
        if gone then go() end
      end }
    end
    menu:showMenu()
    gone = true
    go()
  end

  local function onStep()
    if refreshing then return end
    local id = stepIds[dlg.data.step]
    if id then UI.act("step", { id = id }) end
  end

  local function onSize()
    if refreshing then return end
    local size = sizeOf[dlg.data.size]
    customSize = size ~= nil and size.custom == true
    refresh()
  end

  local function onTiming()
    if refreshing then return end
    local args = collect("timing")
    local fps = whole(args.fps)
    local m = model(false)
    if not (m.motion and fps and fps >= 1 and fps <= 60 and args.loop) then return end
    if fps ~= m.motion.fps or args.loop ~= m.motion.loop then UI.act("timing", args) end
  end

  local function clickGallery(ev)
    for _, c in ipairs(cells) do
      if ev.x >= c.x and ev.x < c.x + c.size and ev.y >= c.y and ev.y < c.y + c.size then
        return UI.act("select", { k = c.k })
      end
    end
  end

  -- Where the window opens. Where the person last put it, as long as it still
  -- fits inside Aseprite's window; else at the right edge of Aseprite's
  -- window, below its menu, tool options and tabs and left of its tool bar, so
  -- it does not open over the artwork or the tools. Everything is in the units
  -- of Aseprite's interface; `scale` is its "UI Elements Scaling".
  local BARS_HIGH, EDGE = 60, 36
  local function place(screenW, screenH, scale, w, h, keptX, keptY)
    local x, y = whole(keptX), whole(keptY)
    if x and y and x >= 0 and y >= 0 and x + w <= screenW and y + h <= screenH then return x, y end
    return math.max(0, screenW - w - EDGE * scale), math.max(0, math.min(BARS_HIGH * scale, screenH - h))
  end

  -- Each of these may be missing from Aseprite or refuse, so each is guarded:
  -- the window then opens wherever Aseprite puts it.
  local placedAt
  local function moveToPlace()
    placedAt = nil
    pcall(function()
      local screen, now = app.window, dlg.bounds
      local x, y = place(screen.width, screen.height, app.uiScale or 1, now.width, now.height,
        prefs.windowX, prefs.windowY)
      dlg.bounds = Rectangle(x, y, now.width, now.height)
      placedAt = { x = x, y = y }
    end)
  end

  -- Only a place the person chose is kept, so a window left where it opened
  -- goes on opening at the edge, also of a larger Aseprite window.
  local function keepPlace()
    pcall(function()
      local now = dlg.bounds
      if placedAt and now.x == placedAt.x and now.y == placedAt.y then return end
      prefs.windowX, prefs.windowY = now.x, now.y
    end)
  end

  local function closed()
    keepPlace()
    if timer then timer:stop() end
    if siteCode then app.events:off(siteCode) end
    watch(nil)
    timer, siteCode, dlg = nil, nil, nil
    applied, handlers, stepIds, thumbs, cells = {}, {}, {}, {}, {}
    noteFor, timingFor, modeShown, customSize = nil, nil, nil, false
  end

  -- The window: building ----------------------------------------------------------------
  local function build()
    local m = model(false)
    local hintLines, statusLines = fit(m.hint, HINT_LINES), fit(m.status, STATUS_LINES)
    local v = visibility(m, hintLines, statusLines)
    ORDER = {}
    dlg = Dialog { title = TITLE, onclose = closed }

    -- Every widget starts out shown or hidden as the first paint wants it.
    local function add(kind, opts)
      opts.visible = v[opts.id] == true
      applied[opts.id .. ".visible"] = opts.visible
      ORDER[#ORDER + 1] = opts.id
      dlg[kind](dlg, opts)
    end
    local function button(opts)
      handlers[opts.id] = opts.onclick
      add("button", opts)
    end
    local function text(base, lines, n)
      for i = 1, n do
        applied[lineId(base, i) .. ".text"] = lines[i] or ""
        add("label", { id = lineId(base, i), text = lines[i] or "" })
        dlg:newrow()
      end
    end

    -- Claims the window's width, whichever section it opens with.
    dlg:canvas { id = "ruler", width = CONTENT_WIDTH, height = 1 }

    text("explain", EXPLAIN_LINES, #EXPLAIN_LINES)
    add("entry", { id = "folder", label = "Folder", text = m.folder })
    button { id = "connect", text = "Connect folder", onclick = function() run("connect") end }
    text("guide", GUIDE_LINES, #GUIDE_LINES)

    local sizes, defaultSize = {}, nil
    for i, size in ipairs(presets.sizes) do
      sizes[i], sizeOf[size.label] = size.label, size
      if size.default then defaultSize = size.label end
    end
    local palettes = {}
    for i, palette in ipairs(presets.palettes) do
      palettes[i], paletteOf[palette.label] = palette.label, palette.id
    end
    add("entry", { id = "subject", label = "What is it?", text = "" })
    -- Above its field rather than beside it, so this long label does not
    -- make the window wider than in its other sections.
    dlg:newrow()
    add("label", { id = "styleLabel", text = "Detailed description (optional)" })
    dlg:newrow()
    add("entry", { id = "style", text = "" })
    add("combobox", { id = "size", label = "Size", options = sizes, option = defaultSize or sizes[1],
                      onchange = onSize })
    add("number", { id = "customW", label = "Wide, high", text = "32", decimals = 0 })
    add("number", { id = "customH", text = "32", decimals = 0 })
    add("combobox", { id = "palette", label = "Palette", options = palettes, option = palettes[1] })
    button { id = "new", text = "New piece", onclick = function() run("new") end }
    dlg:newrow()
    button { id = "import", text = "Use my open artwork", onclick = function() run("import") end }

    add("combobox", { id = "step", label = "Step", options = { " " }, option = " ", onchange = onStep })
    text("hint", hintLines, HINT_LINES)
    add("entry", { id = "note", label = "Direction", text = "" })
    local count = tostring(math.max(1, math.min(4, whole(prefs.count) or 2)))
    add("combobox", { id = "count", label = "Options", options = { "1", "2", "3", "4" }, option = count })
    button { id = "main", text = m.main.text, onclick = pressFace("main") }
    dlg:newrow()
    local secondText, secondOn = secondFace(m)
    applied["second.text"], applied["second.enabled"] = secondText, secondOn
    button { id = "second", text = secondText, enabled = secondOn, onclick = pressFace("second") }
    add("canvas", { id = "gallery", width = CONTENT_WIDTH, height = 72, onpaint = paintGallery,
                    onmousedown = clickGallery })
    text("optLabel", {}, LABEL_LINES)
    add("number", { id = "fps", label = "Speed (fps)", text = "8", decimals = 0, onchange = onTiming })
    add("combobox", { id = "loop", label = "Loop", options = { LOOPS[1].label, LOOPS[2].label, LOOPS[3].label },
                      option = LOOPS[1].label, onchange = onTiming })
    button { id = "play", text = "Play / Stop", onclick = function() run("play") end }
    dlg:newrow()
    button { id = "more", text = "More...", onclick = openMenu }
    dlg:separator {}
    text("status", statusLines, STATUS_LINES)
  end

  -- Public ------------------------------------------------------------------------------
  function UI.setup(plugin)
    prefs = plugin.preferences
    lastStatus, folderText, onlySelection = "", nil, false
    picked, jobOf, unreadable, viewing, raisedIn, looked = {}, keptJobs(), {}, {}, {}, {}
    X.setup(plugin, plugin.path)
    A.setup(prefs)
    practice = keptPractice()
  end

  function UI.model()
    return model(true)
  end

  -- The hint and the status line as the window shows them.
  function UI.status()
    local m = model(false)
    return m.hint, m.status
  end

  function UI.dialog()
    return dlg
  end

  -- Writing a file safely needs renaming and removing files, which scripts may
  -- do from Aseprite 1.3.14 on (before, the calls exist but refuse). The
  -- version is what is tested: those calls may only be named in files.lua.
  local OLDEST = "1.3.14"
  local function tooOld(version)
    if not json or version < Version(OLDEST) then return TITLE .. " needs Aseprite " .. OLDEST .. " or newer." end
    return nil
  end

  function UI.open()
    if dlg or not windowed() then return end
    local old = tooOld(app.version)
    if old then return app.alert(old) end
    build()
    dlg:show { wait = false }
    moveToPlace()
    siteCode = app.events:on("sitechange", onSiteChange)
    watch(app.sprite)
    timer = Timer { interval = POLL_SECONDS, ontick = function() UI.tick() end }
    timer:start()
    refresh()
    -- The first look into the folder comes with opening the window, not a
    -- tick later: a request lost when Aseprite stopped is closed before the
    -- person can do anything else (see exchange.lua, started).
    UI.tick()
  end

  function UI.close()
    if dlg then dlg:close() end
  end

  function UI.toggle()
    if dlg then UI.close() else UI.open() end
  end

  -- Press a button of the window by id, or run an action by name with what the
  -- window's fields hold. The menu commands use this, so the common actions can
  -- be given keyboard shortcuts. "next" and "prev" step through the options.
  function UI.press(id)
    if windowed() and not dlg then UI.open() end
    if handlers[id] then return handlers[id]() end
    if id == "next" or id == "prev" then return cycle(id == "next" and 1 or -1) end
    return run(id)
  end

  -- For scripts that drive the window from outside.
  UI.testHooks = {
    -- The More... > Assistant dialog itself, for a look in the real window.
    assistantDialog = function() return assistantDialog() end,
    -- Set fields of the window (same keys as the widgets' ids).
    fill = function(values)
      if not dlg then return end
      local data = dlg.data
      for k, value in pairs(values) do data[k] = value end
      dlg.data = data
      onSize()
      refresh()
    end,
    read = function() return dlg and dlg.data or nil end,
    refresh = function() refresh() end,
    collect = collect,
    wrap = wrap,
    -- A text as the window shows it in n rows, cut with "..." when longer.
    fit = fit,
    view = function()
      return { onlySelection = onlySelection, practice = practice or false, folder = folderText or false }
    end,
    -- Forget everything a restart of Aseprite would forget.
    restart = function()
      picked, jobOf, practice, unreadable, lastStatus = {}, keptJobs(), keptPractice(), {}, ""
      viewing, raisedIn, looked = {}, {}, {}
    end,
    -- The sentence UI.open gives on this version of Aseprite, or nil.
    tooOld = tooOld,
    help = HELP,
    -- The help paragraphs as "Folder and help" shows them for the folder connected.
    helpText = function() return helpText() end,
    guide = GUIDE,
    layout = { line = LINE, hint = HINT_LINES, label = LABEL_LINES, list = LIST, status = STATUS_LINES },
    -- Stands in for Aseprite's export windows, which batch mode does not have.
    command = function(fn) runCommand = fn or runAseprite end,
    -- Where the window would open: x, y for a screen and window size.
    place = place,
    -- What the window does when the sprite changes (ev.fromUndo for Undo and Redo).
    changed = changed,
    -- Which widgets the window shows for a model, and the second button's face.
    shown = function(m)
      return visibility(m, fit(m.hint, HINT_LINES), fit(m.status, STATUS_LINES))
    end,
    second = secondFace,
  }

  return UI
end
