-- Everything that touches Aseprite's layers, cels, frames and pixels.
--
-- Layers are found by a role stored in their properties, never by name, so the
-- person can rename them freely:
--   group       "BitBrain", holding everything below
--   shape, colour, art      the three working layers
--   candidates  the group of option layers; each option layer carries
--               `option = k` and `step = <step id>`, so one step's options can
--               never be mistaken for another's
--   memory      a hidden group: what the extension last put down, the person's
--               locked pixels, the approved version of each step, and a copy of
--               every option exactly as it was delivered (role "delivered")
--   lockview    the "show my locked pixels" overlay
--
-- Nothing here opens a transaction: callers wrap changes in app.transaction.
return function(import)
  local State = import("state")
  local M = {}

  local pc = app.pixelColor
  local LOCK_COLOR = pc.rgba(255, 0, 220, 255)

  local function props(layer)
    return layer.properties(State.KEY)
  end

  -- Layers --------------------------------------------------------------------
  local function walk(layers, fn)
    for _, layer in ipairs(layers) do
      if fn(layer) then return layer end
      if layer.isGroup then
        local found = walk(layer.layers, fn)
        if found then return found end
      end
    end
    return nil
  end

  function M.layer(spr, name)
    return walk(spr.layers, function(l) return props(l).role == name end)
  end

  local WORK = { "shape", "colour", "art" }
  local ROLE_NAME = { shape = "1 Shape", colour = "2 Colour", art = "3 Artwork" }
  local ORDER = { shape = 1, colour = 2, art = 3 }

  -- Create the extension's layers (inside one group) if they are not there yet.
  function M.ensureLayers(spr)
    local group = M.layer(spr, "group")
    if not group then
      group = spr:newGroup()
      group.name = "BitBrain"
      props(group).role = "group"
    end
    for _, name in ipairs(WORK) do
      if not M.layer(spr, name) then
        local layer = spr:newLayer()
        layer.name = ROLE_NAME[name]
        layer.parent = group
        props(layer).role = name
        -- A layer made again after the person deleted it goes back to its
        -- place, so a restored shape cannot end up covering the artwork.
        local below = 0
        for _, sibling in ipairs(group.layers) do
          local role = props(sibling).role
          if role == "memory" or (ORDER[role] and ORDER[role] < ORDER[name]) then below = below + 1 end
        end
        layer.stackIndex = below + 1
      end
    end
    return group
  end

  -- The group that holds options while the person chooses. It exists only while
  -- there are options in it (an empty group in the timeline is clutter), and
  -- sits just above the artwork, below the locked-pixel preview.
  local function optionsGroup(spr)
    local cands = M.layer(spr, "candidates")
    if cands then return cands end
    local group = M.ensureLayers(spr)
    cands = spr:newGroup()
    cands.name = "Options (pick one)"
    cands.parent = group
    props(cands).role = "candidates"
    -- stackIndex counts within a layer's own parent, and the person may have put
    -- the artwork layer into a group of their own: go by its branch in BitBrain.
    local top = M.layer(spr, "art")
    while top and top.parent ~= group and top.parent ~= spr do top = top.parent end
    if top and top.parent == group then cands.stackIndex = top.stackIndex + 1 end
    return cands
  end

  function M.workLayer(spr, step)
    return M.layer(spr, State.KIND_ROLE[step.kind])
  end

  local function memoryGroup(spr, create)
    local group = M.layer(spr, "memory")
    if group or not create then return group end
    group = spr:newGroup()
    group.name = "BitBrain memory (leave as is)"
    group.parent = M.ensureLayers(spr)
    group.stackIndex = 1
    props(group).role = "memory"
    group.isCollapsed = true
    group.isVisible = false
    group.isEditable = false
    return group
  end

  -- A new layer inside the memory group, which stays hidden and locked. The
  -- layer is locked too: Aseprite makes a layer that comes back with a redo
  -- the active one, and a stroke must never land in the extension's memory,
  -- even if the person unlocks the group. Scripts can still write to it.
  -- Only a layer or group made here is locked here: a lock set on an existing
  -- one inside a transaction would come undone with it (M.lockMemory does that
  -- outside transactions).
  local function memoryLayer(spr, name)
    local group = memoryGroup(spr, true)
    local layer = spr:newLayer()
    layer.name = name
    layer.parent = group
    layer.isEditable = false
    group.isVisible = false
    return layer
  end

  -- What a layer is to the extension, when it is not a place for the person's
  -- own drawing: "memory" (a memory layer or their group), "option" (an
  -- option layer) or "tint" (the locked-pixel overlay). nil otherwise.
  function M.kindOf(layer)
    if not layer then return nil end
    local p = props(layer)
    local role = p.role
    if role == "memory" or role == "delivered" or (type(role) == "string" and role:sub(1, 4) == "mem:") then
      return "memory"
    end
    if role == "lockview" then return "tint" end
    if p.option ~= nil then return "option" end
    return nil
  end

  -- Lock the memory group and every layer in it (older files have memory
  -- layers that are not locked themselves, and the person can unlock them).
  -- Call it outside any transaction: there a lock is not an undo step, so an
  -- undo cannot unlock the layer again. Inside one it would be undone with it.
  function M.lockMemory(spr)
    local group = memoryGroup(spr, false)
    if not group then return end
    if group.isEditable then group.isEditable = false end
    for _, layer in ipairs(group.layers) do
      if layer.isEditable then layer.isEditable = false end
    end
  end

  -- The extension's memory is kept as hidden layers inside the sprite, so it is
  -- saved with the file, lines up with frames, and is rewound by undo together
  -- with the artwork. `kind` is one of:
  --   base     what the extension last put on the working layer (to spot hand edits)
  --   locks    pixels the person changed by hand (any opaque pixel = locked)
  --   approved the approved version of each step
  --   pinned   a mark on each pinned frame of a motion; a cel moves with its
  --            frame, so the pin stays on the drawing the person pinned
  --   approvedframes  a mark on each frame an approved copy was taken from,
  --            naming the step and the frame's place in it (M.markApproved)
  -- Steps that share a working layer share these too; their frames differ.
  function M.memory(spr, kind, step, create)
    local name = "mem:" .. kind .. ":" .. State.KIND_ROLE[step.kind]
    local layer = M.layer(spr, name)
    if layer or not create then return layer end
    layer = memoryLayer(spr, kind .. " / " .. State.KIND_ROLE[step.kind])
    props(layer).role = name
    return layer
  end

  -- Frames --------------------------------------------------------------------
  -- A step's tag carries the name the step knows it by, so the person can
  -- rename it in the timeline (tag names are what Aseprite exports). A tag
  -- without that mark (files from before it, or one the person made to mend a
  -- lost tag) is found by its name.
  function M.tag(spr, name)
    local byName
    for _, t in ipairs(spr.tags) do
      local mark = props(t).tag
      if mark == name then return t end
      if not byName and mark == nil and t.name == name then byName = t end
    end
    return byName
  end

  -- Is a name taken, by a step's tag or by any tag in the timeline?
  function M.tagInUse(spr, name)
    if M.tag(spr, name) then return true end
    for _, t in ipairs(spr.tags) do
      if t.name == name then return true end
    end
    return false
  end

  function M.newTag(spr, from, to, name)
    local t = spr:newTag(from, to)
    t.name = name
    props(t).tag = name
    return t
  end

  -- Frame numbers a step owns, found through its tag so they survive the person
  -- inserting or removing frames elsewhere. Only a motion has more than one: a
  -- frame added right after the still stretches its tag, but is not the still's.
  function M.frames(spr, step)
    local t = M.tag(spr, step.tag)
    if not t then return nil end
    local first, last = t.fromFrame.frameNumber, t.toFrame.frameNumber
    if step.kind ~= "motion" then last = first end
    local out = {}
    for f = first, last do out[#out + 1] = f end
    return out
  end

  function M.addFrames(spr, tagName, count)
    local first = #spr.frames + 1
    -- Appending a frame makes Aseprite stretch a tag that ends on the last
    -- frame. Steps find their frames through tags, so put the ranges back.
    local ranges = {}
    for _, t in ipairs(spr.tags) do
      ranges[#ranges + 1] = { t, t.fromFrame.frameNumber, t.toFrame.frameNumber }
    end
    for _ = 1, count do spr:newEmptyFrame(#spr.frames + 1) end
    for _, r in ipairs(ranges) do
      if r[1].toFrame.frameNumber ~= r[3] then r[1].toFrame = r[3] end
      if r[1].fromFrame.frameNumber ~= r[2] then r[1].fromFrame = r[2] end
    end
    return M.newTag(spr, first, first + count - 1, tagName)
  end

  -- Timing --------------------------------------------------------------------
  function M.setDuration(spr, frames, seconds)
    for _, f in ipairs(frames) do
      local frame = spr.frames[f]
      if frame then frame.duration = seconds end
    end
  end

  function M.duration(spr, frameNumber)
    local frame = spr.frames[frameNumber]
    return frame and frame.duration or nil
  end

  local LOOPS = { forward = AniDir.FORWARD, reverse = AniDir.REVERSE, pingpong = AniDir.PING_PONG }

  function M.setLoop(tag, mode)
    if tag and LOOPS[mode] then tag.aniDir = LOOPS[mode] end
  end

  function M.loop(tag)
    if not tag then return nil end
    for mode, dir in pairs(LOOPS) do
      if tag.aniDir == dir then return mode end
    end
    return "forward"
  end

  -- Images --------------------------------------------------------------------
  function M.blank(spr)
    return Image(spr.width, spr.height, ColorMode.RGB)
  end

  -- A layer's cel at a frame as a full-canvas image (cels can be any size).
  function M.read(spr, layer, frame)
    local img = M.blank(spr)
    local cel = layer and layer:cel(frame)
    if cel then img:drawImage(cel.image, cel.position) end
    return img
  end

  function M.write(spr, layer, frame, img)
    if img:isEmpty() then
      local cel = layer:cel(frame)
      if cel then spr:deleteCel(cel) end
    else
      spr:newCel(layer, frame, img, Point(0, 0))
    end
  end

  -- What the person sees on a frame: its visible layers, composited.
  function M.flatten(spr, frameNumber)
    local img = M.blank(spr)
    img:drawSprite(spr, frameNumber)
    return img
  end

  local function solid(px)
    return pc.rgbaA(px) > 0
  end

  -- Two pixels are the same if both are empty or both hold the same colour.
  local function same(a, b)
    if not solid(a) then return not solid(b) end
    return a == b
  end

  function M.equal(a, b)
    if a.bytes == b.bytes then return true end
    for y = 0, a.height - 1 do
      for x = 0, a.width - 1 do
        if not same(a:getPixel(x, y), b:getPixel(x, y)) then return false end
      end
    end
    return true
  end

  function M.count(img)
    local n = 0
    for y = 0, img.height - 1 do
      for x = 0, img.width - 1 do
        if solid(img:getPixel(x, y)) then n = n + 1 end
      end
    end
    return n
  end

  -- Constraints ---------------------------------------------------------------
  -- Mark in `mask` every pixel where the person's current image differs from the
  -- last thing the extension put there. Returns how many pixels are marked in total.
  function M.markEdits(mask, current, baseline)
    local n = 0
    for y = 0, mask.height - 1 do
      for x = 0, mask.width - 1 do
        if solid(mask:getPixel(x, y)) then
          n = n + 1
        elseif not same(current:getPixel(x, y), baseline:getPixel(x, y)) then
          mask:drawPixel(x, y, LOCK_COLOR)
          n = n + 1
        end
      end
    end
    return n
  end

  -- Force `cand` to match `current` at every pixel `wanted(x, y)` picks.
  local function keep(cand, current, wanted)
    local n = 0
    for y = 0, cand.height - 1 do
      for x = 0, cand.width - 1 do
        if wanted(x, y) then
          local want = current:getPixel(x, y)
          if not same(cand:getPixel(x, y), want) then
            cand:drawPixel(x, y, solid(want) and want or 0)
            n = n + 1
          end
        end
      end
    end
    return n
  end

  -- Force `cand` to match `current` wherever `mask` is set. Returns pixels changed.
  function M.keepWhere(cand, current, mask)
    return keep(cand, current, function(x, y) return solid(mask:getPixel(x, y)) end)
  end

  -- Force `cand` to match `current` wherever `mask` is NOT set, so that only
  -- the masked pixels can differ. Returns pixels changed.
  function M.keepMask(cand, current, mask)
    return keep(cand, current, function(x, y) return not solid(mask:getPixel(x, y)) end)
  end

  -- Erase everything in `cand` that falls outside `shape`. Returns pixels erased.
  function M.clip(cand, shape)
    local n = 0
    for y = 0, cand.height - 1 do
      for x = 0, cand.width - 1 do
        if solid(cand:getPixel(x, y)) and not solid(shape:getPixel(x, y)) then
          cand:drawPixel(x, y, 0)
          n = n + 1
        end
      end
    end
    return n
  end

  -- Mark in `mask` every pixel set in `within` where `a` and `b` differ.
  function M.markChanged(mask, within, a, b)
    for y = 0, mask.height - 1 do
      for x = 0, mask.width - 1 do
        if solid(within:getPixel(x, y)) and not same(a:getPixel(x, y), b:getPixel(x, y)) then
          mask:drawPixel(x, y, LOCK_COLOR)
        end
      end
    end
  end

  -- Put back in `cand` each see-through pixel of `current` for which
  -- `unchanged(px, got)` says the option kept its colour. Grids carry no
  -- opacity, so without this every soft pixel would come back solid.
  function M.keepTranslucent(cand, current, unchanged)
    for y = 0, cand.height - 1 do
      for x = 0, cand.width - 1 do
        local px = current:getPixel(x, y)
        local a = pc.rgbaA(px)
        if a > 0 and a < 255 and unchanged(px, cand:getPixel(x, y)) then cand:drawPixel(x, y, px) end
      end
    end
  end

  -- A blank image with one marked pixel, for memory that only says "yes" for a frame.
  function M.marker(spr)
    local img = M.blank(spr)
    img:drawPixel(0, 0, LOCK_COLOR)
    return img
  end

  -- Remove a step's marks of approved frames.
  function M.unmarkApproved(spr, step)
    local layer = M.memory(spr, "approvedframes", step, false)
    local old = {}
    for _, cel in ipairs(layer and layer.cels or {}) do
      if props(cel).step == step.id then old[#old + 1] = cel end
    end
    for _, cel in ipairs(old) do spr:deleteCel(cel) end
  end

  -- Which step's approved copy, on the working layer of `step`, a frame was
  -- taken from, and its place in that step: id, place; nil when unmarked.
  function M.markAt(spr, step, frame)
    local layer = M.memory(spr, "approvedframes", step, false)
    local cel = layer and layer:cel(frame)
    if not cel then return nil end
    local p = props(cel)
    return p.step, math.tointeger(tonumber(p.index))
  end

  -- Mark the frames a step's approved copy is taken from: a marker cel on
  -- each, naming the step and the frame's place in it. Cels move with their
  -- frames, so the marks show later whether the step's tag still covers the
  -- frames that were approved. The step's older marks go first. A frame
  -- holds one mark, so a frame whose mark `keep(id, frame)` says another
  -- step must keep is left unmarked rather than taken over (the pipeline
  -- refuses such frames before it gets here).
  function M.markApproved(spr, step, frames, keep)
    M.unmarkApproved(spr, step)
    local layer = M.memory(spr, "approvedframes", step, true)
    for i, f in ipairs(frames) do
      local id = M.markAt(spr, step, f)
      if id == nil or id == step.id or not (keep and keep(id, f)) then
        local cel = spr:newCel(layer, f, M.marker(spr), Point(0, 0))
        props(cel).step = step.id
        props(cel).index = i
      end
    end
  end

  -- Which place in `step` the approved copy on a frame was taken from: a
  -- table frame number -> place, or nil when the step was never marked (it
  -- was approved before marks were kept).
  function M.approvedMarks(spr, step)
    local layer = M.memory(spr, "approvedframes", step, false)
    local out, any = {}, false
    for _, cel in ipairs(layer and layer.cels or {}) do
      local p = props(cel)
      if p.step == step.id then
        out[cel.frameNumber] = math.tointeger(tonumber(p.index))
        any = true
      end
    end
    return any and out or nil
  end

  -- The pixels of `mask` that are not in `other`, as a new mask.
  function M.maskWithout(mask, other)
    local out = mask:clone()
    for y = 0, out.height - 1 do
      for x = 0, out.width - 1 do
        if solid(other:getPixel(x, y)) then out:drawPixel(x, y, 0) end
      end
    end
    return out
  end

  -- The person's selection as a mask (opaque where selected), or nil when
  -- nothing on the canvas is selected.
  function M.selectionMask(spr)
    local sel = spr.selection
    if not sel or sel.isEmpty then return nil end
    local img, b = M.blank(spr), sel.bounds
    for y = math.max(b.y, 0), math.min(b.y + b.height, spr.height) - 1 do
      for x = math.max(b.x, 0), math.min(b.x + b.width, spr.width) - 1 do
        if sel:contains(x, y) then img:drawPixel(x, y, LOCK_COLOR) end
      end
    end
    if img:isEmpty() then return nil end
    return img
  end

  -- A translucent picture of a lock mask, for the "show my locked pixels" overlay.
  function M.lockOverlay(mask)
    local img = Image(mask.width, mask.height, ColorMode.RGB)
    local tint = pc.rgba(255, 0, 220, 150)
    for y = 0, mask.height - 1 do
      for x = 0, mask.width - 1 do
        if solid(mask:getPixel(x, y)) then img:drawPixel(x, y, tint) end
      end
    end
    return img
  end

  -- Colours -------------------------------------------------------------------
  local function hexOf(r, g, b)
    return string.format("#%02x%02x%02x", r, g, b)
  end

  local function channels(hex)
    local r, g, b = tostring(hex):match("^#?(%x%x)(%x%x)(%x%x)$")
    if not r then return nil end
    return tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
  end

  -- "#rrggbb" -> an opaque pixel value, or nil if the text is not a colour.
  function M.pixel(hex)
    local r, g, b = channels(hex)
    return r and pc.rgba(r, g, b, 255) or nil
  end

  -- The sprite palette's opaque colours as "#rrggbb", in order, without repeats.
  function M.palette(spr)
    local pal = spr.palettes[1]
    local out, seen = {}, {}
    for i = 0, #pal - 1 do
      local c = pal:getColor(i)
      if c.alpha > 0 then
        local hex = hexOf(c.red, c.green, c.blue)
        if not seen[hex] then
          seen[hex] = true
          out[#out + 1] = hex
        end
      end
    end
    return out
  end

  -- Append to the sprite's palette the colours it lacks. Returns how many were added.
  function M.addColours(spr, hexes)
    local have, missing = {}, {}
    for _, hex in ipairs(M.palette(spr)) do have[hex] = true end
    for _, hex in ipairs(hexes) do
      if channels(hex) and not have[hex] then
        have[hex] = true
        missing[#missing + 1] = hex
      end
    end
    if #missing == 0 then return 0 end
    local pal = Palette(spr.palettes[1])
    local n = #pal
    pal:resize(n + #missing)
    for i, hex in ipairs(missing) do
      local r, g, b = channels(hex)
      pal:setColor(n + i - 1, Color { r = r, g = g, b = b, a = 255 })
    end
    spr:setPalette(pal)
    return #missing
  end

  -- Replace the sprite's palette with exactly these colours.
  function M.usePalette(spr, hexes)
    local pal = Palette(math.max(#hexes, 1))
    for i, hex in ipairs(hexes) do
      local r, g, b = channels(hex)
      pal:setColor(i - 1, Color { r = r or 0, g = g or 0, b = b or 0, a = 255 })
    end
    spr:setPalette(pal)
  end

  -- The colours used in a list of images as "#rrggbb", in first-seen order.
  -- A translucent pixel counts as its colour at full strength.
  function M.distinctColours(images)
    local out, seen = {}, {}
    for i = 1, #images do
      local img = images[i]
      for y = 0, img.height - 1 do
        for x = 0, img.width - 1 do
          local px = img:getPixel(x, y)
          if solid(px) and not seen[px] then
            seen[px] = true
            local hex = hexOf(pc.rgbaR(px), pc.rgbaG(px), pc.rgbaB(px))
            if not seen[hex] then
              seen[hex] = true
              out[#out + 1] = hex
            end
          end
        end
      end
    end
    return out
  end

  function M.darkest(hexes)
    local best, bestLum = "#262b44", math.huge
    for _, hex in ipairs(hexes) do
      local r, g, b = channels(hex)
      local l = r and (0.299 * r + 0.587 * g + 0.114 * b) or math.huge
      if l < bestLum then best, bestLum = hex, l end
    end
    return best
  end

  -- Option layers --------------------------------------------------------------
  local function belongs(layer, stepId)
    local p = props(layer)
    return p.option ~= nil and (stepId == nil or p.step == stepId)
  end

  local function optionNumber(layer)
    local k = props(layer).option
    return math.tointeger(k) or k
  end

  -- The option layers of one step, keyed by option number, and the group that
  -- holds every step's option layers.
  function M.candidates(spr, stepId)
    local group = M.layer(spr, "candidates")
    local out = {}
    if group and stepId ~= nil then
      for _, layer in ipairs(group.layers) do
        if belongs(layer, stepId) then out[optionNumber(layer)] = layer end
      end
    end
    return out, group
  end

  -- The hidden copy of option k of a step, exactly as it was delivered.
  function M.delivered(spr, stepId, k)
    local group = memoryGroup(spr, false)
    if not group then return nil end
    for _, layer in ipairs(group.layers) do
      if props(layer).role == "delivered" and belongs(layer, stepId) and optionNumber(layer) == k then
        return layer
      end
    end
    return nil
  end

  -- Remove one step's option layers and their delivered copies; every step's
  -- when stepId is nil.
  function M.clearCandidates(spr, stepId)
    local doomed = {}
    local cands, memory = M.layer(spr, "candidates"), memoryGroup(spr, false)
    for _, layer in ipairs(cands and cands.layers or {}) do
      if belongs(layer, stepId) then doomed[#doomed + 1] = layer end
    end
    for _, layer in ipairs(memory and memory.layers or {}) do
      if props(layer).role == "delivered" and belongs(layer, stepId) then doomed[#doomed + 1] = layer end
    end
    for _, layer in ipairs(doomed) do spr:deleteLayer(layer) end
    if cands and #cands.layers == 0 then spr:deleteLayer(cands) end
  end

  local function fill(spr, layer, frames, images)
    for i, f in ipairs(frames) do
      if images[i] and not images[i]:isEmpty() then spr:newCel(layer, f, images[i], Point(0, 0)) end
    end
  end

  -- Add option k for a step, together with a hidden copy that is never edited:
  -- the copy tells the person's touch-ups on the option layer from what arrived.
  function M.addCandidate(spr, stepId, k, label, frames, images)
    local cands = optionsGroup(spr)
    local layer = spr:newLayer()
    layer.name = k .. ": " .. label
    layer.parent = cands
    props(layer).option = k
    props(layer).step = stepId
    fill(spr, layer, frames, images)

    local copy = memoryLayer(spr, "delivered / " .. stepId .. " / " .. k)
    props(copy).role = "delivered"
    props(copy).option = k
    props(copy).step = stepId
    fill(spr, copy, frames, images)
    return layer
  end

  -- Show option k of a step and hide every other option layer.
  function M.showCandidate(spr, stepId, k)
    local group = M.layer(spr, "candidates")
    for _, layer in ipairs(group and group.layers or {}) do
      if props(layer).option ~= nil then
        layer.isVisible = props(layer).step == stepId and optionNumber(layer) == k
      end
    end
  end

  -- Which layers show for a step. Hides the stage layers above it so they do
  -- not cover what is being worked on, the working layer itself while options
  -- are being reviewed, and other steps' options. Visibility is not an undo
  -- step in Aseprite, and the active layer and frame stay where they are.
  function M.showStep(spr, step, reviewing)
    local mine = State.KIND_ROLE[step.kind]
    for name, order in pairs(ORDER) do
      local layer = M.layer(spr, name)
      if layer then
        layer.isVisible = order <= ORDER[mine] and not (reviewing and name == mine)
      end
    end
    local group = M.layer(spr, "group")
    if group then group.isVisible = true end
    local cands = M.layer(spr, "candidates")
    if cands then
      cands.isVisible = true
      for _, layer in ipairs(cands.layers) do
        if props(layer).option ~= nil and props(layer).step ~= step.id then layer.isVisible = false end
      end
    end
    local tint = M.layer(spr, "lockview")
    if tint then tint.isVisible = true end
  end

  -- The whole piece as it stands, for exporting: every working layer shown,
  -- no options and no tint. Visibility only, like M.showStep.
  function M.showFinished(spr)
    for name in pairs(ORDER) do
      local layer = M.layer(spr, name)
      if layer then layer.isVisible = true end
    end
    for _, role in ipairs({ "group", "candidates", "lockview" }) do
      local layer = M.layer(spr, role)
      if layer then layer.isVisible = role == "group" end
    end
  end

  -- Put the person on the right layer and frame for a step, with the layers
  -- M.showStep shows.
  function M.focus(spr, step, reviewing)
    local mine = State.KIND_ROLE[step.kind]
    M.showStep(spr, step, reviewing)
    local frames = M.frames(spr, step)
    if app.sprite == spr then
      local layer = M.layer(spr, mine)
      if layer then pcall(function() app.layer = layer end) end
      if frames then
        local cur = app.frame and app.frame.frameNumber
        local inside = false
        for _, f in ipairs(frames) do if f == cur then inside = true end end
        if not inside then pcall(function() app.frame = frames[1] end) end
      end
    end
  end

  return M
end
