-- The staged workflow: what each step may read, what it may change, and the
-- three rules the extension holds itself to, whatever a reply says.
--
--   1. Output is a suggestion. Drawings from the assistant only ever land on
--      option layers; nothing replaces the person's work until they pick one.
--      Option layers belong to one step and cannot be used on another.
--   2. Hand edits are constraints. Any pixel that differs from what the
--      extension last put down is the person's. It is locked, and re-applied to
--      every later option for that step.
--   3. Approved work is preserved. The extension never draws on an approved
--      step. Changing one takes an explicit Reopen, which flags what was built
--      on top of it for a second look.
--
-- A request is described by a plain table (P.request) and answered with
-- validated grids (P.receive); how they travel is not this file's business.
-- Nothing here opens a dialog or touches a file, so the whole flow can be
-- driven without a window. Every change to the sprite is one named undo step.
return function(import)
  local State = import("state")
  local Canvas = import("canvas")
  local G = import("grid")
  local P = {}

  P.MAX_SIDE = G.MAX_SIDE
  P.RECOMMENDED_SIDE = 64

  local MAX_OPTIONS, DEFAULT_OPTIONS = 4, 2
  local DEFAULT_FPS, MIN_FPS, MAX_FPS = 8, 1, 60
  local LOOPS = { forward = true, reverse = true, pingpong = true }

  -- One undo step on `spr`. Aseprite records a transaction against the active
  -- document, so the sprite is brought to the front first. Afterwards, outside
  -- the transaction, the memory layers are locked: a lock set inside one would
  -- be undone with it, and a lock outside one is not an undo step at all.
  local depth = 0
  local function txn(spr, name, fn)
    if app.sprite ~= spr then app.sprite = spr end
    local result
    depth = depth + 1
    local ok, err = pcall(app.transaction, name, function() result = fn() end)
    depth = depth - 1
    if not ok then error(err, 0) end
    if depth == 0 then Canvas.lockMemory(spr) end
    return result
  end

  local function plural(n, word)
    return n .. " " .. word .. (n == 1 and "" or "s")
  end

  -- Another step on the same layer that owns one of these frames, if any, and
  -- whether it is one whose tag is gone. A tag dragged over a neighbour's
  -- frames would let one step write over the other (an approved still, say).
  -- A neighbour without a tag has frames nobody can name any more, so they
  -- could be any of these: every action refuses until the tag is back.
  local function overlapping(spr, st, step, frames)
    local mine = {}
    for _, f in ipairs(frames) do mine[f] = true end
    for _, other in ipairs(st and st.steps or {}) do
      if other.id ~= step.id and State.KIND_ROLE[other.kind] == State.KIND_ROLE[step.kind] then
        local theirs = Canvas.frames(spr, other)
        if not theirs then return other, true end
        for _, f in ipairs(theirs) do
          if mine[f] then return other, false end
        end
      end
    end
    return nil
  end

  -- The frames (a set) whose approved copy belongs to `step`, found through
  -- the marks Canvas.markApproved left on them. Marks move with their frames,
  -- so these are known even while the step's tag is gone or was moved. A
  -- frame copied with Frame > New Frame carries a copy of its mark: while the
  -- tag still covers a frame marked with the same place, the copy is not one.
  local function markedFrames(spr, step)
    local marks, out = Canvas.approvedMarks(spr, step), {}
    if not marks then return out end
    local own, covered = {}, {}
    for _, f in ipairs(Canvas.frames(spr, step) or {}) do
      own[f] = true
      if marks[f] then covered[marks[f]] = true end
    end
    for f, place in pairs(marks) do
      if own[f] or not covered[place] then out[f] = true end
    end
    return out
  end

  -- A frame holding the approved copy of another approved step on the same
  -- working layer, if any. This holds wherever the tags are now: a tag
  -- deleted and made again elsewhere, then another tag dragged over the real
  -- frame, cannot hand that frame to another step.
  local function approvedElsewhere(spr, st, step, frames)
    for _, f in ipairs(frames) do
      local id = Canvas.markAt(spr, step, f)
      local other = id ~= nil and id ~= step.id and st and State.step(st, id)
      if other and other.status == "approved" and markedFrames(spr, other)[f] then return other, f end
    end
    return nil
  end

  -- For the window: the approved step (and the frame) that makes frameList
  -- refuse `step`'s frames, worked out exactly as frameList does, so a hint
  -- and a refusal always name the same step. nil when there is none.
  -- `frames` defaults to the frames under the step's tag.
  function P.approvedOwner(spr, st, step, frames)
    if type(frames) ~= "table" then frames = Canvas.frames(spr, step) end
    if not frames then return nil end
    return approvedElsewhere(spr, st, step, frames)
  end

  -- Another step with work on one of these frames on ANY working layer, and
  -- the frame: deleting the frame would take that work with it.
  -- A step with marks is found through markedFrames (a copy made with New
  -- Frame does not count while the step's tag covers the real frame), approved
  -- or not: a reopened step keeps its marks, and its draft is the person's work.
  -- A step approved before marks were kept is found through its approved copy
  -- on the frame. That copy layer is shared by every step on a working layer,
  -- so a copy on a frame a step has marked is that step's own (found in its
  -- own turn, or `step`'s). An unmarked copy on `step`'s own layer can be
  -- `step`'s only if `step` is approved and was approved before marks were
  -- kept; only then is it not counted. A step not approved now and with no
  -- marks was never approved since marks are kept, so the copy is another's.
  local function approvedOnFrames(spr, st, step, frames)
    local role, mine = State.KIND_ROLE[step.kind], Canvas.approvedMarks(spr, step)
    local ownsUnmarked = mine == nil and step.status == "approved"
    for _, f in ipairs(frames) do
      for _, other in ipairs(st.steps) do
        if other.id ~= step.id then
          local hit
          if Canvas.approvedMarks(spr, other) then
            hit = markedFrames(spr, other)[f] == true
          elseif other.status == "approved" then
            local copy = Canvas.memory(spr, "approved", other, false)
            hit = copy ~= nil and copy:cel(f) ~= nil
            local id = hit and Canvas.markAt(spr, other, f)
            if id and State.step(st, id) then
              hit = false
            elseif hit and State.KIND_ROLE[other.kind] == role then
              hit = not ownsUnmarked
            end
          end
          if hit then return other, f end
        end
      end
    end
    return nil
  end

  -- The frames a step owns, or nil and a sentence saying how to mend them.
  -- The sentences are kept short: the window's status shows four rows.
  local function frameList(spr, step)
    local tag = tostring(step.tag)
    local frames = Canvas.frames(spr, step)
    if not frames then
      return nil, "The timeline tag '" .. tag .. "' is gone, so this step has lost its frames. "
        .. "Use Edit > Undo, or put a tag named '" .. tag .. "' over its frames again."
    end
    local st = State.load(spr)
    local other, lost = overlapping(spr, st, step, frames)
    if other and lost then
      local theirs = tostring(other.tag)
      return nil, "The timeline tag '" .. theirs .. "' of " .. State.title(other)
        .. " is gone, so this step is left alone. Use Edit > Undo, or put that tag back over its frames."
    elseif other then
      return nil, "The timeline tags '" .. tag .. "' and '" .. tostring(other.tag) .. "' now overlap. "
        .. "Move one back so each covers only its own frames."
    end
    local approved, at = approvedElsewhere(spr, st, step, frames)
    if approved then
      return nil, "Frame " .. at .. " holds the approved drawing of " .. State.title(approved)
        .. ". Move the timeline tag '" .. tag .. "' off that frame, or use Edit > Undo."
    end
    return frames
  end
  -- For the window: the frames, or why the step cannot be worked on.
  P.frames = frameList

  -- Reading the extension's memory --------------------------------------------
  local function remembered(spr, kind, step, frame)
    return Canvas.read(spr, Canvas.memory(spr, kind, step, false), frame)
  end

  local function remember(spr, kind, step, frame, img)
    Canvas.write(spr, Canvas.memory(spr, kind, step, true), frame, img)
  end

  -- The approved picture of a step (its first frame), or nil if it is not approved.
  local function approvedImage(spr, st, id)
    local s = State.step(st, id)
    if not s or s.status ~= "approved" then return nil end
    local frames = Canvas.frames(spr, s)
    if not frames then return nil end
    return remembered(spr, "approved", s, frames[1])
  end

  -- Current images, lock masks (including edits not yet recorded) and the number
  -- of locked pixels for a step. Does not change the sprite.
  function P.locks(spr, step)
    local frames = frameList(spr, step)
    if not frames then return {}, 0, {}, {} end
    local work = Canvas.workLayer(spr, step)
    local masks, current, total = {}, {}, 0
    for i, f in ipairs(frames) do
      current[i] = Canvas.read(spr, work, f)
      masks[i] = remembered(spr, "locks", step, f)
      total = total + Canvas.markEdits(masks[i], current[i], remembered(spr, "base", step, f))
    end
    return masks, total, current, frames
  end

  function P.lockCount(spr, step)
    local _, total = P.locks(spr, step)
    return total
  end

  local function hideLockOverlay(spr)
    local layer = Canvas.layer(spr, "lockview")
    if layer then spr:deleteLayer(layer) end
  end

  -- Is there something of this step's own to approve or revise? True once an
  -- option was taken, and also when the person drew on the step by hand. A
  -- frame that only holds what the step started from does not count.
  function P.hasDraft(spr, st, step)
    if step.status == "draft" or step.status == "approved" then return true end
    local frames = Canvas.frames(spr, step)
    if not frames then return false end
    local work = Canvas.workLayer(spr, step)
    for _, f in ipairs(frames) do
      if not Canvas.equal(Canvas.read(spr, work, f), remembered(spr, "base", step, f)) then return true end
    end
    return false
  end

  -- Pinned frames -------------------------------------------------------------
  -- A pin is a mark on the frame itself, so it stays with the drawing when the
  -- person inserts or deletes frames. Files from before that kept pins by
  -- position in step.pinned; those are read as they were until the next pin.
  function P.isPinned(spr, step, frameIndex)
    if type(step.pinned) == "table" then return step.pinned[tostring(frameIndex)] == true end
    local frames = Canvas.frames(spr, step)
    local f = frames and frames[frameIndex]
    local layer = f and Canvas.memory(spr, "pinned", step, false)
    return layer ~= nil and layer:cel(f) ~= nil
  end

  -- Which of a step's frames a timeline frame number is (1 for its first), or nil.
  function P.frameIndex(spr, step, frameNumber)
    for i, f in ipairs(Canvas.frames(spr, step) or {}) do
      if f == frameNumber then return i end
    end
    return nil
  end

  -- Starting ------------------------------------------------------------------
  local function startable(spr)
    if not spr then return nil, "Open or create a file first." end
    if spr.colorMode ~= ColorMode.RGB then
      return nil, "BitBrain works in RGB colour. Use Sprite > Color Mode > RGB Color first."
    end
    if spr.width > P.MAX_SIDE or spr.height > P.MAX_SIDE then
      return nil, "BitBrain works on canvases up to " .. P.MAX_SIDE .. " pixels a side. This one is "
        .. spr.width .. " x " .. spr.height .. "."
    end
    local st, other = State.load(spr)
    if st then return nil, "This file already has a piece in progress." end
    if other then return nil, other end
    return true
  end

  -- The still lives on frame 1 under a tag of its own. A tag the person already
  -- has is left alone, whatever it is called.
  local function tagStill(spr, st)
    local name, n = "Still", 1
    while Canvas.tagInUse(spr, name) do
      n = n + 1
      name = "Still " .. n
    end
    Canvas.newTag(spr, 1, 1, name)
    for _, s in ipairs(st.steps) do s.tag = name end
  end

  function P.start(spr, brief)
    local ok, why = startable(spr)
    if not ok then return nil, why end
    local st = State.new(brief)
    txn(spr, "Start a piece", function()
      Canvas.ensureLayers(spr)
      tagStill(spr, st)
      State.save(spr, st)
      Canvas.focus(spr, State.active(st))
    end)
    return st
  end

  -- "Use my open artwork": carry on from a picture the person already has. It
  -- becomes the detail draft; their own layers are hidden, never deleted.
  function P.import(spr, brief)
    local ok, why = startable(spr)
    if not ok then return nil, why end
    local art = Canvas.flatten(spr, 1)
    if art:isEmpty() then
      return nil, "There is nothing visible on the first frame to use. Show the layers you want and try again."
    end
    local colours = Canvas.distinctColours({ art })
    if #colours > G.MAX_COLOURS then
      return nil, "This artwork uses " .. #colours .. " colours and BitBrain can work with up to "
        .. G.MAX_COLOURS .. ". Reduce them first (Sprite > Color Mode > Indexed with a smaller palette, "
        .. "then back to RGB Color) and try again."
    end
    local st = State.new(brief)
    txn(spr, "Use my open artwork", function()
      local originals = {}
      for _, layer in ipairs(spr.layers) do originals[#originals + 1] = layer end
      Canvas.addColours(spr, colours)
      Canvas.ensureLayers(spr)
      tagStill(spr, st)
      for _, layer in ipairs(originals) do layer.isVisible = false end
      State.step(st, "shape").status = "skipped"
      State.step(st, "colour").status = "skipped"
      local detail = State.step(st, "detail")
      detail.status = "draft"
      st.active = detail.id
      Canvas.write(spr, Canvas.workLayer(spr, detail), 1, art)
      -- The picture is where the step starts, not a set of locked pixels:
      -- only what the person changes from here on is locked.
      remember(spr, "base", detail, 1, art)
      State.save(spr, st)
      Canvas.focus(spr, detail)
    end)
    return st
  end

  -- The option in front: the one shown when exactly one is (the person may have
  -- switched with the eye icons), else option 1.
  local function inFront(spr, step)
    local shown, count = 1, 0
    for k, layer in pairs(Canvas.candidates(spr, step.id)) do
      if layer.isVisible then shown, count = k, count + 1 end
    end
    return count == 1 and shown or 1
  end

  -- Show the step, keeping the option in front unless `k` names another.
  local function show(spr, step, k)
    k = step.options and (k or inFront(spr, step))
    Canvas.focus(spr, step, step.options ~= nil)
    if k then Canvas.showCandidate(spr, step.id, k) end
  end

  function P.setActive(spr, st, id)
    local step = State.step(st, id)
    if not step then return nil, "That step is not part of this piece." end
    if st.active ~= id then
      st.active = id
      txn(spr, "Go to " .. State.title(step), function()
        State.save(spr, st)
        show(spr, step)
      end)
    else
      show(spr, step)
    end
    return step
  end

  -- Is `layer` one of the options of `step` that are on screen now? Read from
  -- the file, so an undo that took the options away counts.
  local function onScreen(spr, step, layer)
    local st = State.load(spr)
    local live = st and State.step(st, step.id)
    if not (live and live.options) then return false end
    for _, option in pairs(Canvas.candidates(spr, step.id)) do
      if option == layer then return true end
    end
    return false
  end

  -- An undo or redo makes a layer it brings back the active one: a memory
  -- layer, the locked-pixel tint or an option layer. The extension's own
  -- actions always end on the step's working layer, but Aseprite does not
  -- keep that. Move the person back to the working layer of `step` from a
  -- memory layer or the tint. When `afterUndo`, also from an option layer
  -- that is not one of this step's options on screen (one an undo left
  -- behind, or another step's). An option of this step on screen is a fair
  -- place to touch up an option before using it, and the working layer is
  -- hidden while options show, so the person is never moved off one. Only
  -- the active layer changes, which is not an undo step. Also locks the
  -- memory layers again, outside any transaction (an undo can unlock one
  -- that an older version locked inside a transaction).
  -- Returns true when it moved.
  function P.leaveMemory(spr, step, afterUndo)
    if not spr or not step or app.sprite ~= spr then return false end
    Canvas.lockMemory(spr)
    local kind = Canvas.kindOf(app.layer)
    if not kind or (kind == "option" and (not afterUndo or onScreen(spr, step, app.layer))) then
      return false
    end
    local work = Canvas.workLayer(spr, step)
    if not work then return false end
    app.layer = work
    return true
  end

  function P.updateBrief(spr, st, fields)
    local changed = false
    for _, key in ipairs({ "subject", "style" }) do
      local value = fields[key]
      if type(value) == "string" and st.brief[key] ~= value then
        st.brief[key] = value
        changed = true
      end
    end
    if changed then txn(spr, "Edit the description", function() State.save(spr, st) end) end
    return changed
  end

  -- Asking for options --------------------------------------------------------
  local function workable(st, step)
    if step.status == "approved" then
      return nil, "This step is approved. Reopen it if you want to change it."
    end
    if step.status == "skipped" then
      return nil, "This step was skipped. Reopen it to work on it."
    end
    local ok, why = State.available(st, step)
    if not ok then return nil, why end
    return true
  end

  -- Drawings travel as RGB colours. A file that was switched to another colour
  -- mode after the piece was started is left alone until it is switched back.
  P.NOT_RGB = "This file is no longer in RGB colour. Use Sprite > Color Mode > RGB Color to carry on."

  local function inRgb(spr)
    if spr.colorMode == ColorMode.RGB then return true end
    return nil, P.NOT_RGB
  end

  local function optionCount(wanted)
    local n = math.floor(tonumber(wanted) or DEFAULT_OPTIONS)
    return math.max(1, math.min(MAX_OPTIONS, n))
  end

  -- The symbols a request is written in: the sprite's palette in its own
  -- order, plus any colour the pictures being sent use that it lacks. When
  -- that is more than there are symbols, colours in use win over spare ones.
  -- Returns the palette, how many colours in use found no place, and how many
  -- of the sprite's palette colours were left out.
  local function requestPalette(spr, images)
    local used, inUse = Canvas.distinctColours(images), {}
    for _, hex in ipairs(used) do inUse[hex] = true end
    local spare, list, leftOut = G.MAX_COLOURS - #used, {}, 0
    for _, hex in ipairs(Canvas.palette(spr)) do
      if inUse[hex] then
        list[#list + 1] = hex
      elseif spare > 0 then
        list[#list + 1] = hex
        spare = spare - 1
      else
        leftOut = leftOut + 1
      end
    end
    local pal = G.palette(list)
    local _, dropped = G.extend(pal, images)
    return pal, dropped, leftOut
  end

  -- Describe what the assistant should draw for a step, as the table that
  -- becomes request.json (the id and protocol number are added when it is
  -- posted). Reads the sprite; never changes it.
  -- opts: note, count (1 to 4), onlySelection (limit changes to the selection)
  -- req.palette_left_out says how many of the sprite's palette colours had no
  -- symbol to spare and so cannot be drawn with in this request. req.fps and
  -- req.loop say how a motion plays (false for every other step). req.earlier
  -- is how many requests this step had since its draft last changed hands
  -- (P.asked), 0 when none.
  function P.request(spr, st, step, opts)
    opts = opts or {}
    local ok, why = workable(st, step)
    if ok then ok, why = inRgb(spr) end
    if not ok then return nil, why end
    if step.options then
      return nil, "Options are on screen for this step. Pick one or discard them first."
    end
    if spr.width > P.MAX_SIDE or spr.height > P.MAX_SIDE then
      return nil, "The canvas is now larger than " .. P.MAX_SIDE .. " pixels a side, which is too big to describe."
    end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end

    local masks, _, current = P.locks(spr, step)
    local free = 0
    for i = 1, #frames do
      if not P.isPinned(spr, step, i) then free = free + 1 end
    end
    if free == 0 then return nil, "Every frame of this step is pinned. Unpin one so there is something to draw." end

    local shape, reference = nil, nil
    if step.kind == "colour" or step.kind == "detail" then shape = approvedImage(spr, st, "shape") end
    local source = State.sourceOf(st, step)
    if source then reference = approvedImage(spr, st, source.id) end

    local sent = { reference }
    for _, img in ipairs(current) do sent[#sent + 1] = img end
    local pal, dropped, leftOut = requestPalette(spr, sent)
    if #pal.list == 0 then return nil, "The palette is empty. Add some colours to it first." end
    if dropped > 0 then
      return nil, "This step uses more than " .. G.MAX_COLOURS .. " colours, which is more than a request can "
        .. "describe. Reduce the colours in the drawing and try again."
    end

    local shapeStage = step.kind == "shape"
    local req = {
      session = st.session, step = step.id, stage = step.kind,
      width = spr.width, height = spr.height, frames = #frames,
      options = optionCount(opts.count),
      palette = G.pairs(pal), palette_left_out = shapeStage and 0 or leftOut,
      subject = st.brief.subject or "", style = st.brief.style or "",
      title = step.title or "", note = tostring(opts.note or ""),
      earlier = math.tointeger(step.asked) or 0,
      shape = shape and G.maskRows(shape) or false,
      reference = reference and G.rows(reference, pal) or false,
      current = {}, locked = {}, pinned = {}, only = false,
    }
    -- How a motion plays, as the timeline has it now (false for a still).
    local fps, loop = P.timing(spr, step)
    req.fps, req.loop = fps or false, loop or false
    for i = 1, #frames do
      if current[i]:isEmpty() then
        req.current[i] = false
      else
        req.current[i] = shapeStage and G.maskRows(current[i]) or G.rows(current[i], pal)
      end
      req.locked[i] = not masks[i]:isEmpty() and G.maskRows(masks[i]) or false
      req.pinned[i] = P.isPinned(spr, step, i)
    end
    -- The selection is captured now: it may be gone by the time options arrive.
    local selection = opts.onlySelection and Canvas.selectionMask(spr)
    if selection then req.only = G.maskRows(selection) end
    return req
  end

  -- The person raised request `id` (built by P.request) for this step. Kept in
  -- the file, with the selection it may change, in one undo step: request.json
  -- lies in the shared folder, which the assistant can rewrite, so what is
  -- enforced must not be read back from there.
  -- step.asked counts the requests since the draft last changed hands (an
  -- option used, the step approved or reopened), so the next
  -- request can say that the options before it were not used.
  function P.asked(spr, st, step, id, req)
    step.job = id
    step.only = type(req) == "table" and type(req.only) == "table" and req.only or nil
    step.palette = type(req) == "table" and type(req.palette) == "table" and req.palette or nil
    step.asked = (math.tointeger(step.asked) or 0) + 1
    txn(spr, "Ask for options", function() State.save(spr, st) end)
    return true
  end

  -- The selection a reply may change, as a mask, or nil for the whole canvas.
  -- For a request the person raised it comes from the file (P.asked). Only a
  -- request with no record there (one the assistant raised from ask.json, which
  -- may not write to the file) falls back on the request's own.
  local function onlyMask(step, req, w, h)
    local rows = req.only
    if type(step.job) == "string" and step.job == req.id then rows = step.only end
    return type(rows) == "table" and G.maskImage(rows, w, h) or nil
  end

  -- The symbols the reply is read with, from the file too where it has them,
  -- so a request.json rewritten in the shared folder cannot change the colours.
  local function paletteOf(step, req)
    if type(step.job) == "string" and step.job == req.id and type(step.palette) == "table" then
      return step.palette
    end
    return req.palette
  end

  -- Is this request on record as raised for a different step?
  local function raisedElsewhere(st, step, req)
    for _, s in ipairs(st.steps) do
      if s.id ~= step.id and type(s.job) == "string" and s.job == req.id then return true end
    end
    return false
  end

  -- Turn validated options (G.validate's result for `req`) into option layers
  -- for this step, enforcing the rules on every picture first. Called only from
  -- the person's own "Show options" action. Returns a one-sentence summary.
  function P.receive(spr, st, step, req, result)
    local list = type(result) == "table" and result.options
    if type(req) ~= "table" or type(list) ~= "table" or #list == 0 then
      return nil, "No options came back."
    end
    -- A step added after an undo can reuse an old step's id; its description
    -- (set once, when the step is made) tells the two apart.
    if req.session ~= st.session or req.step ~= step.id or req.title ~= (step.title or "")
      or raisedElsewhere(st, step, req) then
      return nil, "These options were drawn for another step, so they cannot be shown here."
    end
    if step.status == "approved" then
      return nil, "This step was approved while the options were being drawn, so they were not shown."
    end
    local ok, why = workable(st, step)
    if ok then ok, why = inRgb(spr) end
    if not ok then return nil, why end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    local w, h = spr.width, spr.height
    if req.width ~= w or req.height ~= h then
      return nil, "The canvas size changed since these options were asked for. Ask again."
    end
    if req.frames ~= #frames then
      return nil, "The number of frames changed since these options were asked for. Ask again."
    end

    local pal = G.fromPairs(paletteOf(step, req))
    local hexes = {}
    for i, entry in ipairs(pal.list) do hexes[i] = entry.hex end
    local fill = step.kind == "shape" and Canvas.pixel(Canvas.darkest(hexes)) or nil
    local shape = step.kind == "colour" and approvedImage(spr, st, "shape") or nil
    local only = onlyMask(step, req, w, h)
    -- Recomputed now, so anything drawn while waiting is protected too.
    local masks, locked, current = P.locks(spr, step)
    -- A see-through pixel keeps its own value where the option kept its colour.
    local unchanged = function(px, got)
      local colour = pal.bySym[G.nearest(pal, px)]
      return colour ~= nil and colour == got
    end

    local pinned, pinnedCount = {}, 0
    for i = 1, #frames do
      -- The pins are the file's; the request can only add to them.
      pinned[i] = P.isPinned(spr, step, i) or (type(req.pinned) == "table" and req.pinned[i] == true)
      if pinned[i] then pinnedCount = pinnedCount + 1 end
    end

    local options, trimmed = {}, 0
    for k = 1, math.min(#list, MAX_OPTIONS) do
      local option, images = list[k], {}
      for i = 1, #frames do
        local rows = type(option) == "table" and type(option.frames) == "table" and option.frames[i]
        if type(rows) ~= "table" then return nil, "Option " .. k .. " came back incomplete, so nothing was shown." end
        if pinned[i] then
          images[i] = current[i]:clone()
        else
          local img = G.image(rows, pal, w, h, fill)
          if not fill then Canvas.keepTranslucent(img, current[i], unchanged) end
          if shape then trimmed = trimmed + Canvas.clip(img, shape) end
          if only then Canvas.keepMask(img, current[i], only) end
          Canvas.keepWhere(img, current[i], masks[i])
          images[i] = img
        end
      end
      options[k] = { label = tostring(option.label or ("option " .. k)), images = images }
    end

    txn(spr, "Show options", function()
      hideLockOverlay(spr)
      Canvas.ensureLayers(spr)
      Canvas.clearCandidates(spr, step.id)
      step.options = { n = #options, labels = {} }
      for k, o in ipairs(options) do
        Canvas.addCandidate(spr, step.id, k, o.label, frames, o.images)
        step.options.labels[k] = o.label
      end
      -- Record the locks just enforced, so they survive picking an option.
      for i, f in ipairs(frames) do remember(spr, "locks", step, f, masks[i]) end
      step.job, step.only, step.palette = nil, nil, nil
      st.active = step.id
      State.save(spr, st)
      show(spr, step, 1)
    end)

    local parts = { plural(#options, "option") .. " ready" }
    if locked > 0 then parts[#parts + 1] = "your " .. locked .. " locked px kept in each" end
    if only then parts[#parts + 1] = "changes limited to your selection" end
    if pinnedCount > 0 then
      parts[#parts + 1] = plural(pinnedCount, "pinned frame") .. " kept as " .. (pinnedCount == 1 and "it is" or "they are")
    end
    if trimmed > 0 then parts[#parts + 1] = trimmed .. " px outside the shape trimmed" end
    return table.concat(parts, "; ") .. "."
  end

  function P.select(spr, step, k)
    if not step.options or not Canvas.candidates(spr, step.id)[k] then return nil end
    Canvas.showCandidate(spr, step.id, k)
    return true
  end

  -- Take one option as the new draft.
  function P.adopt(spr, st, step, k)
    if not step.options then return nil, "There are no options to pick from on this step." end
    if step.status == "approved" then return nil, "This step is approved. Reopen it if you want to change it." end
    local rgb, why = inRgb(spr)
    if not rgb then return nil, why end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    -- Only an option layer raised for this very step will do.
    local layer = Canvas.candidates(spr, step.id)[k]
    if not layer then
      return nil, "That option is not on screen for this step. Discard the options and ask again."
    end
    local delivered = Canvas.delivered(spr, step.id, k)
    local masks, _, current = P.locks(spr, step)
    txn(spr, "Use option " .. k, function()
      Canvas.ensureLayers(spr) -- the working layer is made again if the person deleted it
      local work = Canvas.workLayer(spr, step)
      for i, f in ipairs(frames) do
        if not P.isPinned(spr, step, i) then
          local picked = Canvas.read(spr, layer, f)
          local shown = delivered and Canvas.read(spr, delivered, f)
          -- Anything drawn on the working layer after the options were shown
          -- is a hand edit as well, and is carried into the pick: new locks,
          -- and locked pixels drawn over again (at a locked pixel the delivered
          -- option holds the working layer as it was when it was shown).
          local late = Canvas.maskWithout(masks[i], remembered(spr, "locks", step, f))
          if shown then Canvas.markChanged(late, masks[i], current[i], shown) end
          Canvas.keepWhere(picked, current[i], late)
          Canvas.write(spr, work, f, picked)
          -- Baseline = the option as delivered. If the person touched up the
          -- option layer before picking it, those touches count as hand edits.
          remember(spr, "base", step, f, shown or picked)
        end
      end
      Canvas.clearCandidates(spr, step.id)
      step.options = nil
      step.status = "draft"
      step.asked = nil
      State.save(spr, st)
      Canvas.focus(spr, step)
    end)
    return true
  end

  function P.discard(spr, st, step)
    if not step.options then return nil, "There are no options on screen for this step." end
    txn(spr, "Discard options", function()
      Canvas.clearCandidates(spr, step.id)
      step.options = nil
      State.save(spr, st)
      Canvas.focus(spr, step)
    end)
    return true
  end

  -- Approving -----------------------------------------------------------------
  -- The step to go on to: one still to do, or an approved one flagged for a
  -- second look after something under it changed. Never `after` itself.
  local function nextStep(st, after)
    local function wanted(s)
      if s.id == after.id or not State.available(st, s) then return false end
      return not State.done(s) or (s.status == "approved" and s.stale == true)
    end
    local _, index = State.step(st, after.id)
    for i = index + 1, #st.steps do
      if wanted(st.steps[i]) then return st.steps[i] end
    end
    for _, s in ipairs(st.steps) do
      if wanted(s) then return s end
    end
    return nil
  end

  -- Everything that stops a step from being approved now, checked without
  -- changing anything. Returns its frames, working layer and images, or nil
  -- and the sentence. A step's own status does not change the answer.
  local function approvable(spr, st, step)
    if step.options then return nil, "Pick one of the options (or discard them) before approving." end
    local ok, why = State.available(st, step)
    if not ok then return nil, why end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    local work = Canvas.workLayer(spr, step)
    if not work then return nil, "The layer for this step is gone, so there is nothing to approve." end
    local images, empty = {}, 0
    for i, f in ipairs(frames) do
      images[i] = Canvas.read(spr, work, f)
      if images[i]:isEmpty() then empty = empty + 1 end
    end
    if empty == #frames then
      return nil, "There is nothing to approve yet: '" .. work.name .. "' is empty here. Pick an option or draw."
    end
    return frames, work, images
  end

  function P.approve(spr, st, step)
    if step.status == "approved" and not step.stale and not step.options then
      return nil, "This step is already approved."
    end
    local frames, work, images = approvable(spr, st, step)
    if not frames then return nil, work end
    local nxt
    txn(spr, "Approve " .. State.title(step), function()
      hideLockOverlay(spr)
      local masks = P.locks(spr, step)
      for i, f in ipairs(frames) do
        remember(spr, "approved", step, f, images[i])
        remember(spr, "locks", step, f, masks[i])
        remember(spr, "base", step, f, images[i])
      end
      -- Another approved step's mark is never taken over (frameList has
      -- already refused such a frame).
      Canvas.markApproved(spr, step, frames, function(id, f)
        local s = State.step(st, id)
        return s ~= nil and s.status == "approved" and markedFrames(spr, s)[f] == true
      end)
      step.status = "approved"
      step.stale = nil
      step.asked = nil
      -- The still's lower layers are locked against stray strokes. The artwork
      -- layer is shared by every later step, so it stays editable.
      if step.kind == "shape" or step.kind == "colour" then work.isEditable = false end
      -- Detail starts from the approved flat colours, so nothing is redrawn.
      -- A copy the person has not drawn on yet is replaced by the new colours.
      -- Only where Detail's own frame is, and no other step can claim it.
      if step.kind == "colour" then
        local detail = State.step(st, "detail")
        local art = detail and Canvas.workLayer(spr, detail)
        local own = detail and frameList(spr, detail)
        if art and own and own[1] == frames[1] and detail.status == "pending"
          and Canvas.equal(Canvas.read(spr, art, frames[1]), remembered(spr, "base", detail, frames[1])) then
          Canvas.write(spr, art, frames[1], images[1])
          remember(spr, "base", detail, frames[1], images[1])
        end
      end
      nxt = nextStep(st, step)
      if nxt then st.active = nxt.id end
      State.save(spr, st)
      Canvas.focus(spr, nxt or step)
    end)
    return true, nxt
  end

  function P.skip(spr, st, step)
    if step.kind ~= "shape" and step.kind ~= "colour" then
      return nil, "Only the shape and colour steps can be skipped. To leave this step as it stands, approve it."
    end
    if step.status == "approved" then return nil, "This step is approved. Reopen it first." end
    if step.status == "skipped" then return nil, "This step is already skipped." end
    local nxt
    txn(spr, "Skip " .. State.title(step), function()
      Canvas.clearCandidates(spr, step.id)
      step.options = nil
      step.status = "skipped"
      -- A skipped step has nothing to look at again.
      step.stale = nil
      nxt = nextStep(st, step)
      if nxt then st.active = nxt.id end
      State.save(spr, st)
      Canvas.focus(spr, nxt or step)
    end)
    return true, nxt
  end

  -- Make an approved (or skipped) step editable again. What was built on it is
  -- kept, but flagged so the person knows to look at it again.
  function P.reopen(spr, st, step)
    if not State.done(step) then return nil, "This step is not approved, so there is nothing to reopen." end
    local flagged = 0
    txn(spr, "Reopen " .. State.title(step), function()
      local wasSkipped = step.status == "skipped"
      step.status = wasSkipped and "pending" or "draft"
      step.stale = nil
      step.asked = nil
      local work = Canvas.workLayer(spr, step)
      if work then work.isEditable = true end
      for _, s in ipairs(State.downstream(st, step)) do
        if s.status == "approved" or s.status == "draft" then
          s.stale = true
          flagged = flagged + 1
        end
      end
      st.active = step.id
      State.save(spr, st)
      Canvas.focus(spr, step)
    end)
    return true, flagged
  end

  -- Approved steps whose pixels no longer match what was approved (the person
  -- drew on them, deleted their layer, or something else changed them).
  -- The frames looked at are those under the step's tag and those its marks
  -- say were approved (Canvas.markApproved). The marks move with their
  -- frames, so a step is checked even while its tag is elsewhere.
  -- A step frameList refuses is not flagged: neither "Keep my changes" nor
  -- "Put back" could do anything with it, and while a tag is lost every
  -- copy of a mark looks like the real one. The sentence frameList gives
  -- (the lost or overlapping tag) is what to show instead; once the tag is
  -- mended the step is checked again.
  function P.integrity(spr, st)
    local out = {}
    for _, step in ipairs(st.steps) do
      local frames = step.status == "approved" and Canvas.memory(spr, "approved", step, false)
        and frameList(spr, step)
      if frames then
        local work = Canvas.workLayer(spr, step) -- a missing layer reads as empty
        local list = {}
        for _, f in ipairs(frames) do list[#list + 1] = f end
        for f in pairs(markedFrames(spr, step)) do list[#list + 1] = f end
        for _, f in ipairs(list) do
          if not Canvas.equal(Canvas.read(spr, work, f), remembered(spr, "approved", step, f)) then
            out[#out + 1] = step
            break
          end
        end
      end
    end
    return out
  end

  -- Does every frame of the step hold the approved copy of its own place in
  -- the step? If the tag was moved or frames were added or deleted inside it,
  -- some frames would be written from a copy that is not theirs, or erased.
  -- A step approved before marks were kept: only where no drawing is lost.
  local function linedUp(spr, step, frames)
    local marks = Canvas.approvedMarks(spr, step)
    local copy, work = Canvas.memory(spr, "approved", step, false), Canvas.workLayer(spr, step)
    for i, f in ipairs(frames) do
      if marks then
        if marks[f] ~= i then return false end
      elseif not copy:cel(f) and not Canvas.read(spr, work, f):isEmpty() then
        return false
      end
    end
    return true
  end

  function P.restoreApproved(spr, st, step)
    if step.status ~= "approved" then return nil, "This step is not approved, so there is nothing to restore." end
    if not Canvas.memory(spr, "approved", step, false) then
      return nil, "The approved copy of this step is missing from the file, so it cannot be restored."
    end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    -- Putting the approved version back here would paint over other drawing.
    -- Kept short: the window's status shows four rows.
    if not linedUp(spr, step, frames) then
      return nil, "The tag '" .. tostring(step.tag) .. "' is not over the approved frames now. "
        .. "Move the tag back, or choose Keep my changes to approve what is there now."
    end
    txn(spr, "Restore approved " .. State.title(step), function()
      Canvas.ensureLayers(spr)
      local work = Canvas.workLayer(spr, step)
      for _, f in ipairs(frames) do Canvas.write(spr, work, f, remembered(spr, "approved", step, f)) end
      -- A layer made again comes unlocked; approved shape and colour are locked.
      if step.kind == "shape" or step.kind == "colour" then work.isEditable = false end
    end)
    return true
  end

  -- The person changed an approved step on purpose: make that the approved version.
  -- Checked first, so a refusal leaves the step approved and "Put back" on offer.
  function P.acceptEdits(spr, st, step)
    if step.status ~= "approved" then return nil, "This step is not approved." end
    local can, why = approvable(spr, st, step)
    if not can then return nil, why end
    local flagged, done
    -- Reopen and approve open their own undo steps; inside this one they merge.
    txn(spr, "Keep my changes to " .. State.title(step), function()
      done, flagged = P.reopen(spr, st, step)
      if done then done, why = P.approve(spr, st, step) end
    end)
    if not done then return nil, why or flagged end
    return true, flagged
  end

  -- Housekeeping ----------------------------------------------------------------
  function P.clearLocks(spr, st, step)
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    txn(spr, "Unlock my pixels", function()
      hideLockOverlay(spr)
      local work = Canvas.workLayer(spr, step)
      local blank, drawn = Canvas.blank(spr), false
      for _, f in ipairs(frames) do
        local img = Canvas.read(spr, work, f)
        if not img:isEmpty() then drawn = true end
        remember(spr, "locks", step, f, blank)
        remember(spr, "base", step, f, img)
      end
      -- With the locks gone nothing else says the person has drawn here.
      if drawn and step.status == "pending" then
        step.status = "draft"
        State.save(spr, st)
      end
    end)
    return true
  end

  -- Start a step over: an empty layer for the still's steps, the picture it
  -- started from for a variation or a motion.
  function P.resetStep(spr, st, step)
    if step.status == "approved" then return nil, "This step is approved. Reopen it first." end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    local source = State.sourceOf(st, step)
    local first = source and approvedImage(spr, st, source.id) or Canvas.blank(spr)
    txn(spr, "Start " .. State.title(step) .. " over", function()
      hideLockOverlay(spr)
      Canvas.clearCandidates(spr, step.id)
      Canvas.ensureLayers(spr)
      local work = Canvas.workLayer(spr, step)
      local blank = Canvas.blank(spr)
      local pins = Canvas.memory(spr, "pinned", step, false)
      for _, f in ipairs(frames) do
        Canvas.write(spr, work, f, first)
        remember(spr, "locks", step, f, blank)
        remember(spr, "base", step, f, first)
        if pins then Canvas.write(spr, pins, f, blank) end
      end
      step.options = nil
      step.pinned = nil
      step.asked = nil
      step.status = "pending"
      State.save(spr, st)
      Canvas.focus(spr, step)
    end)
    return true
  end

  -- Toggle a tinted overlay showing which pixels are locked as the person's.
  -- Returns true when it is now shown, false when it was hidden.
  function P.toggleLockOverlay(spr, st, step)
    if Canvas.layer(spr, "lockview") then
      txn(spr, "Hide my locked pixels", function()
        hideLockOverlay(spr)
        show(spr, step)
      end)
      return false
    end
    local masks, total, _, frames = P.locks(spr, step)
    if total == 0 then return nil, "Nothing is locked on this step yet." end
    txn(spr, "Show my locked pixels", function()
      local layer = spr:newLayer()
      layer.name = "My locked pixels (preview)"
      layer.parent = Canvas.layer(spr, "group")
      layer.properties(State.KEY).role = "lockview"
      -- A preview only: a stroke on it would vanish when it is hidden.
      layer.isEditable = false
      for i, f in ipairs(frames) do
        if not masks[i]:isEmpty() then spr:newCel(layer, f, Canvas.lockOverlay(masks[i]), Point(0, 0)) end
      end
      show(spr, step)
    end)
    return true
  end

  -- Variations and motions ------------------------------------------------------
  local function tagTaken(spr)
    return function(name) return Canvas.tagInUse(spr, name) end
  end

  -- The frame and approved picture a new step will start from.
  local function startingPoint(spr, st, fromId)
    local source = State.step(st, fromId)
    if not source or source.status ~= "approved" then return nil end
    local frames, err = frameList(spr, source)
    if not frames then return nil, err end
    return frames[1], remembered(spr, "approved", source, frames[1])
  end

  -- Append a step's frames, each holding the picture it starts from. That
  -- picture is also the baseline, so the copy is not counted as hand edits.
  local function addStepFrames(spr, step, count, image, seconds)
    local tag = Canvas.addFrames(spr, step.tag, count)
    local work = Canvas.workLayer(spr, step)
    local frames = {}
    for f = tag.fromFrame.frameNumber, tag.toFrame.frameNumber do
      frames[#frames + 1] = f
      Canvas.write(spr, work, f, image)
      remember(spr, "base", step, f, image)
    end
    Canvas.setDuration(spr, frames, seconds)
    return tag
  end

  -- A new one-frame take on the approved still, described in the person's words.
  function P.addVariation(spr, st, text)
    local frame, image = startingPoint(spr, st, "detail")
    if not frame and image then return nil, image end
    local step, err = State.addVariation(st, text, tagTaken(spr))
    if not step then return nil, err end
    txn(spr, "Add a variation", function()
      Canvas.ensureLayers(spr)
      addStepFrames(spr, step, 1, image, Canvas.duration(spr, frame))
      st.active = step.id
      State.save(spr, st)
      Canvas.focus(spr, step)
    end)
    return step
  end

  -- A new animation of the approved still or of an approved variation.
  function P.addMotion(spr, st, text, fromId, frames)
    fromId = fromId or "detail"
    local frame, image = startingPoint(spr, st, fromId)
    if not frame and image then return nil, image end
    local step, err = State.addMotion(st, text, fromId, frames, tagTaken(spr))
    if not step then return nil, err end
    txn(spr, "Add a motion", function()
      Canvas.ensureLayers(spr)
      local tag = addStepFrames(spr, step, step.frames, image, 1 / DEFAULT_FPS)
      Canvas.setLoop(tag, step.loop)
      st.active = step.id
      State.save(spr, st)
      Canvas.focus(spr, step)
    end)
    return step
  end

  -- Remove a variation or a motion together with its frames.
  function P.removeStep(spr, st, step)
    if step.kind ~= "variation" and step.kind ~= "motion" then
      return nil, "Only variations and motions can be removed."
    end
    local built = State.downstream(st, step)[1]
    if built then
      return nil, "Remove '" .. State.title(built) .. "' first: it is built from this step."
    end
    -- Its own lost tag still lets the step go (no frame is deleted then). A tag
    -- over another step's frames, or a neighbour whose tag is lost, does not.
    local frames, why = frameList(spr, step)
    if not frames and Canvas.frames(spr, step) then return nil, why end
    -- Deleting a frame deletes it on every layer. frameList only looks at this
    -- step's own layer, so a frame that also holds approved shape or colour
    -- (the still's tag moved, this tag stretched over the old still) is
    -- refused here, whatever the tags say now. So is a frame a reopened step
    -- marked as its own: its draft there is the person's work.
    local owner, at = approvedOnFrames(spr, st, step, frames or {})
    if owner then
      -- Kept short: the window's status shows four rows.
      local what = owner.status == "approved" and "the approved " or "the drawing of "
      return nil, "Removing this step would delete " .. what .. State.title(owner) .. " on frame " .. at
        .. ". Move the tag '" .. tostring(step.tag) .. "' off that frame, or use Edit > Undo."
    end
    txn(spr, "Remove " .. State.title(step), function()
      hideLockOverlay(spr)
      Canvas.clearCandidates(spr, step.id)
      -- Marks left on frames that stay (its tag was lost) would hold them.
      Canvas.unmarkApproved(spr, step)
      local tag = Canvas.tag(spr, step.tag)
      if tag then spr:deleteTag(tag) end
      if frames then
        for i = #frames, 1, -1 do
          if #spr.frames > 1 then spr:deleteFrame(frames[i]) end
        end
      end
      local _, index = State.step(st, step.id)
      table.remove(st.steps, index)
      if st.active == step.id then st.active = "detail" end
      State.save(spr, st)
      Canvas.focus(spr, State.active(st))
    end)
    return true
  end

  -- Pin a frame of a motion: it is sent as fixed, and kept whole whatever
  -- comes back. `frameIndex` counts within the step, from 1.
  function P.pin(spr, st, step, frameIndex, on)
    if step.kind ~= "motion" then
      return nil, "Pinning is for motions: it keeps one frame fixed while the others are redrawn."
    end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    if math.type(frameIndex) ~= "integer" or frameIndex < 1 or frameIndex > #frames then
      return nil, "Go to one of this motion's frames first."
    end
    if P.isPinned(spr, step, frameIndex) == (on and true or false) then return true end
    txn(spr, (on and "Pin frame " or "Unpin frame ") .. frameIndex, function()
      -- Pins kept by position (older files) move onto their frames first.
      if type(step.pinned) == "table" then
        for key, yes in pairs(step.pinned) do
          local f = frames[tonumber(key)]
          if yes == true and f then remember(spr, "pinned", step, f, Canvas.marker(spr)) end
        end
        step.pinned = nil
        State.save(spr, st)
      end
      remember(spr, "pinned", step, frames[frameIndex], on and Canvas.marker(spr) or Canvas.blank(spr))
    end)
    return true
  end

  -- Playback speed and direction of a motion. They are not part of the
  -- drawing, so they can be changed on an approved motion too.
  function P.setTiming(spr, st, step, fps, loop)
    if step.kind ~= "motion" then return nil, "Speed and loop belong to a motion." end
    local frames, err = frameList(spr, step)
    if not frames then return nil, err end
    fps = tonumber(fps)
    if not fps or fps ~= fps then return nil, "The speed must be a number of frames per second." end
    fps = math.max(MIN_FPS, math.min(MAX_FPS, math.floor(fps + 0.5)))
    if loop == nil then loop = step.loop or "forward" end
    if not LOOPS[loop] then return nil, "The loop must be forward, reverse or ping-pong." end
    txn(spr, "Set the timing", function()
      Canvas.setDuration(spr, frames, 1 / fps)
      Canvas.setLoop(Canvas.tag(spr, step.tag), loop)
      step.fps, step.loop = fps, loop
      State.save(spr, st)
    end)
    return true
  end

  -- The motion's speed and loop as the timeline has them now (the person may
  -- have changed them in Aseprite). Aseprite keeps whole milliseconds, so the
  -- speed that was set is returned while the timeline still agrees with it.
  function P.timing(spr, step)
    if step.kind ~= "motion" then return nil end
    local frames = Canvas.frames(spr, step)
    local seconds = frames and Canvas.duration(spr, frames[1])
    local fps = step.fps or DEFAULT_FPS
    if seconds and seconds > 0 and math.abs(seconds - 1 / fps) > 0.001 then
      fps = math.max(MIN_FPS, math.min(MAX_FPS, math.floor(1 / seconds + 0.5)))
    end
    return fps, Canvas.loop(Canvas.tag(spr, step.tag)) or step.loop or "forward"
  end

  -- Exporting -------------------------------------------------------------------
  -- Aseprite exports the visible layers, and the canvas normally shows only the
  -- step the person is on. Around its export window, show the whole piece:
  -- every working layer, no options and no tint. Only visibility changes, so
  -- there is no undo step, and the active layer and frame stay where they are.
  function P.showFinished(spr)
    Canvas.showFinished(spr)
    return true
  end

  -- Afterwards, show the step (and option k, while options are on screen)
  -- exactly as before. Also visibility only.
  function P.restoreView(spr, step, k)
    Canvas.showStep(spr, step, step.options ~= nil)
    if step.options then Canvas.showCandidate(spr, step.id, k or 1) end
    return true
  end

  -- Practice --------------------------------------------------------------------
  -- Show the answer to the practice request in a file of its own: one layer per
  -- option, the first one visible. No piece is started.
  function P.showPractice(req, result)
    local list = type(result) == "table" and result.options
    if type(req) ~= "table" or type(list) ~= "table" or #list == 0 then
      return nil, "No practice drawing came back."
    end
    local w, h = req.width, req.height
    local pal = G.fromPairs(req.palette)
    local hexes = {}
    for i, entry in ipairs(pal.list) do hexes[i] = entry.hex end
    local spr = Sprite(w, h, ColorMode.RGB)
    txn(spr, "Show the practice drawing", function()
      if #hexes > 0 then Canvas.usePalette(spr, hexes) end
      for k, option in ipairs(list) do
        local layer = k == 1 and spr.layers[1] or spr:newLayer()
        layer.name = k .. ": " .. tostring(option.label or ("option " .. k))
        local img = G.image(option.frames and option.frames[1], pal, w, h)
        if not img:isEmpty() then spr:newCel(layer, 1, img, Point(0, 0)) end
        layer.isVisible = k == 1
      end
    end)
    return spr
  end

  return P
end
