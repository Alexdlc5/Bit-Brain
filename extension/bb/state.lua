-- The state of a piece: its steps and where the person is in them. It lives
-- inside the .aseprite file (as an extension property on the sprite), so it is
-- saved with the artwork and follows undo and redo.
--
-- A piece is a still built in three steps (Shape, Colour, Detail) followed by
-- any number of variations and motions, each of which starts from approved work.
-- Nothing here touches pixels or layers; see canvas.lua and pipeline.lua.
return function(import)
  local M = {}

  M.KEY = "bitbrain/bitbrain" -- "publisher/name" from package.json
  M.VERSION = 2

  M.MIN_FRAMES, M.MAX_FRAMES = 2, 24
  local MAX_TITLE, MAX_TAG = 28, 24

  M.KIND_TITLE = { shape = "Shape", colour = "Colour", detail = "Detail", variation = "Variation", motion = "Motion" }

  -- Which layer role a kind of step paints on.
  M.KIND_ROLE = { shape = "shape", colour = "colour", detail = "art", variation = "art", motion = "art" }

  -- Reading and writing -------------------------------------------------------
  -- Aseprite's json.decode returns userdata with float numbers. Turn that into
  -- plain Lua tables with integers where the value is whole. An object is told
  -- from a list by its first key, because indexing an object such as
  -- {"1": true} with the number 1 finds the entry "1".
  local function plain(v)
    local t = type(v)
    if t == "number" then
      if v % 1 == 0 then return math.tointeger(v) or v end
      return v
    elseif t ~= "userdata" and t ~= "table" then
      return v
    end
    local out, n = {}, #v
    local listed = false
    if n > 0 then
      -- An object's first key is a string; a list gives a number or nothing.
      local nextKey, state, first = pairs(v)
      local key = nextKey(state, first)
      listed = type(key) ~= "string"
    end
    if listed then
      for i = 1, n do
        local item = v[i]
        if item == nil then out[i] = false else out[i] = plain(item) end
      end
    else
      for k, item in pairs(v) do out[k] = plain(item) end
    end
    return out
  end
  M.plain = plain

  function M.decode(text)
    if type(text) ~= "string" then return nil end
    local ok, value = pcall(json.decode, text)
    if not ok or value == nil then return nil end
    return plain(value)
  end

  -- The piece stored in a sprite; nil when there is none; nil and a sentence
  -- for the person when the file holds a piece this version cannot continue.
  function M.load(spr)
    if not spr then return nil end
    local raw = spr.properties(M.KEY).state
    if type(raw) ~= "string" then return nil end
    local st = M.decode(raw)
    if type(st) ~= "table" or type(st.steps) ~= "table" then return nil end
    if st.version ~= M.VERSION then
      local age = (tonumber(st.version) or 0) < M.VERSION and "an older" or "a newer"
      return nil, "This file holds a piece made with " .. age
        .. " version of BitBrain, which this version cannot continue."
    end
    return st
  end

  -- Call inside app.transaction, so the state is undone with the artwork.
  function M.save(spr, st)
    spr.properties(M.KEY).state = json.encode(st)
  end

  -- Words --------------------------------------------------------------------
  -- Lua's own character classes and lower() follow the system's language
  -- settings and would change single bytes inside characters outside ASCII, so
  -- the plain ones are spelled out here.
  local function trim(s)
    return (tostring(s or ""):gsub("[ \t\r\n\v\f]+", " "):match("^ ?(.-) ?$"))
  end

  -- Lower-case words joined by "-". Letters outside ASCII are kept as they are.
  local function slug(s)
    local words = tostring(s):gsub("[A-Z]", string.lower):gsub("[^a-z0-9\128-\255]+", "-")
    return (words:gsub("^-+", ""):gsub("-+$", ""))
  end
  M.slug = slug

  -- The first n characters of a text (whole characters, also outside ASCII).
  local function cut(text, n)
    local length = utf8.len(text)
    if not length then return text:sub(1, n) end
    if length <= n then return text end
    return text:sub(1, utf8.offset(text, n + 1) - 1)
  end

  local function short(text)
    text = trim(text)
    if (utf8.len(text) or #text) <= MAX_TITLE then return text end
    return cut(text, MAX_TITLE - 3) .. "..."
  end

  -- Steps --------------------------------------------------------------------
  function M.new(brief)
    brief = brief or {}
    return {
      version = M.VERSION,
      session = os.date("%Y%m%d-%H%M%S") .. "-" .. tostring(math.random(1000, 9999)),
      brief = { subject = trim(brief.subject), style = trim(brief.style) },
      counter = 0, -- numbers the variations and motions; never reused
      active = "shape",
      steps = {
        { id = "shape", kind = "shape", tag = "Still", status = "pending" },
        { id = "colour", kind = "colour", tag = "Still", status = "pending" },
        { id = "detail", kind = "detail", tag = "Still", status = "pending" },
      },
    }
  end

  function M.step(st, id)
    for i, s in ipairs(st.steps) do
      if s.id == id then return s, i end
    end
    return nil
  end

  function M.active(st)
    return M.step(st, st.active) or st.steps[1]
  end

  function M.title(step)
    local name = M.KIND_TITLE[step.kind] or tostring(step.kind)
    if step.kind == "variation" or step.kind == "motion" then
      return name .. ": " .. short(step.title)
    end
    return name
  end

  function M.done(step)
    return step.status == "approved" or step.status == "skipped"
  end

  -- The approved step a variation or motion starts from; nil for the still.
  function M.sourceOf(st, step)
    if step.kind == "variation" or step.kind == "motion" then
      return M.step(st, step.from or "detail")
    end
    return nil
  end

  -- Can this step be worked on yet? Each one builds on approved earlier work.
  function M.available(st, step)
    local function need(id, what)
      local s = M.step(st, id)
      if s and M.done(s) then return true end
      return false, what
    end
    if step.kind == "colour" then
      return need("shape", "Approve (or skip) the shape first.")
    elseif step.kind == "detail" then
      local ok, why = need("shape", "Approve (or skip) the shape first.")
      if not ok then return ok, why end
      return need("colour", "Approve (or skip) the colour first.")
    elseif step.kind == "variation" or step.kind == "motion" then
      local src = M.sourceOf(st, step)
      if src and src.status == "approved" then return true end
      if not src then return false, "The step this one starts from is gone." end
      if src.kind == "detail" then
        return false, "Approve the detail first: this step starts from the finished still."
      end
      return false, "Approve '" .. M.title(src) .. "' first: this step starts from it."
    end
    return true
  end

  -- Steps that were built on top of `step` (and so need a second look if it changes).
  function M.downstream(st, step)
    local out = {}
    for _, s in ipairs(st.steps) do
      local dep = false
      if step.kind == "shape" then
        dep = s.id ~= step.id
      elseif step.kind == "colour" then
        dep = s.kind ~= "shape" and s.kind ~= "colour"
      elseif step.kind == "detail" then
        dep = s.kind == "variation" or s.kind == "motion"
      elseif step.kind == "variation" then
        dep = s.kind == "motion" and s.from == step.id
      end
      if dep then out[#out + 1] = s end
    end
    return out
  end

  -- Variations and motions ---------------------------------------------------
  -- A timeline tag name for a description: its first words, at most 24
  -- characters, and unlike every tag already in use. `taken` (optional) says
  -- which other names are in use: a set of names or a function(name) -> bool.
  function M.tagName(st, text, taken)
    local function used(name)
      for _, s in ipairs(st.steps) do
        if s.tag == name then return true end
      end
      if type(taken) == "function" then return taken(name) and true or false end
      return type(taken) == "table" and taken[name] and true or false
    end
    local base = ""
    for word in slug(text):gmatch("[^-]+") do
      local longer = base == "" and word or (base .. "-" .. word)
      if (utf8.len(longer) or #longer) > MAX_TAG then break end
      base = longer
    end
    if base == "" then base = cut(slug(text), MAX_TAG) end
    if base == "" then base = "take" end
    local name, n = base, 1
    while used(name) do
      n = n + 1
      local suffix = "-" .. n
      name = cut(base, MAX_TAG - #suffix) .. suffix
    end
    return name
  end

  local function nextId(st, prefix)
    st.counter = (st.counter or 0) + 1
    return prefix .. st.counter
  end

  function M.addVariation(st, text, taken)
    text = trim(text)
    if text == "" then return nil, "Describe the variation in a few words first." end
    local detail = M.step(st, "detail")
    if not detail or detail.status ~= "approved" then
      return nil, "Approve the detail first: a variation is a new take on the finished still."
    end
    local step = { id = nextId(st, "var"), kind = "variation", tag = M.tagName(st, text, taken),
                   status = "pending", title = text, from = "detail" }
    st.steps[#st.steps + 1] = step
    return step
  end

  function M.addMotion(st, text, fromId, frames, taken)
    text = trim(text)
    if text == "" then return nil, "Describe the motion in a few words first." end
    local src = M.step(st, fromId or "detail")
    if not src or (src.kind ~= "detail" and src.kind ~= "variation") then
      return nil, "A motion starts from the still or from one of its variations."
    end
    if src.status ~= "approved" then
      return nil, "Approve '" .. M.title(src) .. "' first: the motion starts from it."
    end
    frames = type(frames) == "number" and frames % 1 == 0 and math.tointeger(frames) or nil
    if not frames or frames < M.MIN_FRAMES or frames > M.MAX_FRAMES then
      return nil, "A motion needs between " .. M.MIN_FRAMES .. " and " .. M.MAX_FRAMES .. " frames."
    end
    local step = { id = nextId(st, "mot"), kind = "motion", tag = M.tagName(st, text, taken),
                   status = "pending", title = text, from = src.id, frames = frames,
                   fps = 8, loop = "forward" }
    st.steps[#st.steps + 1] = step
    return step
  end

  return M
end
