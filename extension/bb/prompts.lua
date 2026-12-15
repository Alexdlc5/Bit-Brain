-- Builds request.md: the complete prompt the drawing assistant reads for one
-- request. The wording lives in the templates in extension/prompts (which a
-- person can override in their shared folder); this file fills them in and puts
-- the facts of the request around them: the piece, the palette, the drawings.
--
-- What a template may contain:
--   {{name}}                    replaced by a value (the list is in variables())
--   {{#name}} ... {{/name}}     the lines between are kept only when the value
--                               is set; {{^name}} keeps them only when it is not
--   {{! a note }}               a comment for whoever edits the template
-- The #, ^, / and ! marks must stand on a line of their own.
return function(import)
  local G = import("grid")
  local Pr = {}

  Pr.TEMPLATES = { "intro", "stage-shape", "stage-colour", "stage-detail", "stage-variation",
                   "stage-motion", "stage-practice", "reply" }

  -- Space, tab and line ends, and the letters of a name, are spelled out: Lua's
  -- own "%s" and "%w" follow the system's language settings and would also bite
  -- into characters outside ASCII.
  local SPACE, NAME = "[ \t\r\n\v\f]*", "([A-Za-z0-9_]+)"
  local PLACEHOLDER = "{{" .. SPACE .. NAME .. SPACE .. "}}"
  local SECTION_MARK = "^" .. SPACE .. "{{([#^/])" .. SPACE .. NAME .. SPACE .. "}}" .. SPACE .. "$"
  local COMMENT = "^" .. SPACE .. "{{!.*}}" .. SPACE .. "$"

  -- Finds the ends directly: the pattern "^%s*(.-)%s*$" backtracks over every
  -- run of spaces inside the text, which takes minutes on a long one.
  local function trim(text)
    text = tostring(text or "")
    local first = text:find("[^ \t\r\n\v\f]")
    if not first then return "" end
    local last = #text
    while text:find("^[ \t\r\n\v\f]", last) do last = last - 1 end
    return text:sub(first, last)
  end

  local function set(value)
    return value ~= nil and value ~= false and value ~= ""
  end

  -- "1 frame", "3 frames"
  local function count(n, word)
    return n .. " " .. word .. (n == 1 and "" or "s")
  end

  -- Unknown placeholders are left as written, so a typing slip shows up in the
  -- request instead of silently vanishing.
  function Pr.fill(text, vars)
    vars = vars or {}
    local out = {}
    local depth, hidden = 0, 0 -- hidden: depth of the outermost section being left out
    for line in (tostring(text or "") .. "\n"):gmatch("(.-)\r?\n") do
      local mark, name = line:match(SECTION_MARK)
      if mark == "/" then
        if hidden == depth then hidden = 0 end
        depth = math.max(depth - 1, 0)
      elseif mark then
        depth = depth + 1
        if hidden == 0 and set(vars[name]) ~= (mark == "#") then hidden = depth end
      elseif hidden == 0 and not line:match(COMMENT) then
        out[#out + 1] = line:gsub(PLACEHOLDER, function(key)
          if vars[key] == nil then return nil end
          return tostring(vars[key])
        end)
      end
    end
    return table.concat(out, "\n")
  end

  local function anyGrid(list)
    for _, entry in ipairs(type(list) == "table" and list or {}) do
      if type(entry) == "table" then return true end
    end
    return false
  end

  local function anyTrue(list)
    for _, entry in ipairs(type(list) == "table" and list or {}) do
      if entry == true then return true end
    end
    return false
  end

  -- "4 groups of 8", "2 groups of 8 and a last group of 4": how a row of this
  -- width looks once it is spaced out.
  local function rowLayout(width, n)
    local full, rest = width // n, width % n
    local groups = full == 1 and ("1 group of " .. n) or (full .. " groups of " .. n)
    if rest == 0 then return groups end
    if full == 0 then return "a single group of " .. rest end
    return groups .. " and a last group of " .. rest
  end

  local function variables(req, opts)
    local width, height = req.width or 0, req.height or 0
    local n = G.groups(width)
    local draft, reference = anyGrid(req.current), type(req.reference) == "table"
    return {
      id = req.id or "", stage = req.stage or "",
      subject = trim(req.subject), style = trim(req.style),
      title = set(trim(req.title)) and trim(req.title) or "(no description given)",
      note = set(trim(req.note)) and trim(req.note) or "(none)",
      width = width, height = height, frames = req.frames or 1, options = req.options or 1,
      frames_wanted = count(req.frames or 1, "frame"), options_wanted = count(req.options or 1, "option"),
      folder = opts.folder or "the folder this request is in",
      groups_per_row = math.ceil(width / n), row_layout = rowLayout(width, n),
      shape_stage = req.stage == "shape",
      has_shape = type(req.shape) == "table",
      has_reference = reference, has_draft = draft,
      has_base = draft or reference,
      can_keep = draft or anyTrue(req.pinned),
      many_frames = (req.frames or 1) > 1,
    }
  end

  local function fence(rows)
    local lines = {}
    for i, row in ipairs(rows) do lines[i] = G.chunk(row, G.groups(#row)) end
    return "```\n" .. table.concat(lines, "\n") .. "\n```"
  end

  local function same(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
    for i = 1, #a do
      if a[i] ~= b[i] then return false end
    end
    return true
  end

  local function piece(vars)
    local lines = { "## The piece" }
    lines[#lines + 1] = "- Subject: " .. (set(vars.subject) and vars.subject or "(not given: work from the drawings below)")
    if set(vars.style) then lines[#lines + 1] = "- Detailed description: " .. vars.style end
    lines[#lines + 1] = "- Canvas: " .. vars.width .. " wide x " .. vars.height .. " high, in pixels"
    return table.concat(lines, "\n")
  end

  local function palette(req)
    local lines = { "## Palette" }
    if req.stage == "shape" then
      lines[#lines + 1] = "This stage has no colors yet."
      lines[#lines + 1] = "- `#` = filled"
      lines[#lines + 1] = "- `.` = empty"
    else
      lines[#lines + 1] = "- `.` = empty (transparent)"
      for _, pair in ipairs(type(req.palette) == "table" and req.palette or {}) do
        lines[#lines + 1] = "- `" .. tostring(pair[1]) .. "` = " .. tostring(pair[2])
      end
      -- Said, so that the assistant does not go looking for a color it was
      -- told about elsewhere (a standing note, the direction).
      local left = math.tointeger(tonumber(req.palette_left_out)) or 0
      if left > 0 then
        lines[#lines + 1] = count(left, "more color") .. " in the person's palette did not fit and "
          .. "cannot be used in this request."
      end
    end
    return table.concat(lines, "\n")
  end

  -- What the person asked for in this pass. With no direction the task text
  -- is the whole brief; "(none)" read as if they had asked for nothing.
  local function direction(req)
    local note = trim(req.note)
    if note == "" then
      return "No extra direction from the person for this request: the task above is the brief."
    end
    return "Direction from the person for this pass: " .. note
  end

  -- A repeated request for the same step: said, so that the assistant does
  -- not send the same options again. `earlier` counts the requests for this
  -- step whose options were not used (0 when none).
  local function repeated(req)
    local earlier = math.tointeger(tonumber(req.earlier)) or 0
    if earlier <= 0 then return nil end
    return "This is request " .. (earlier + 1) .. " for this step; the earlier options were not used."
  end

  local function wanted(vars)
    return "Wanted: " .. vars.options_wanted .. ", " .. (vars.options == 1 and "with" or "each with")
      .. " exactly " .. vars.frames_wanted .. "."
  end

  -- How a motion plays, as the person set it in the window: whether the last
  -- frame has to lead back into the first depends on it.
  local LOOP_WORDS = {
    forward = "forward, as a loop: the last frame leads back into the first",
    reverse = "in reverse, from the last frame to the first, as a loop: frame 1 leads back into the last frame",
    pingpong = "forward and then back again (ping-pong): the motion turns round at the first and at the "
      .. "last frame, so those two do not need to join up",
  }

  local function timing(req)
    if req.stage ~= "motion" then return nil end
    local fps, how = math.tointeger(tonumber(req.fps)), LOOP_WORDS[req.loop]
    if not (fps and fps > 0 and how) then
      return "If the motion loops, the last frame must lead back into the first."
    end
    return "Plays at " .. count(fps, "frame") .. " a second, " .. how .. "."
  end

  -- A frame's draft is often the approved artwork untouched, or the frame
  -- before it. Saying so is shorter than repeating the grid, and tells the
  -- reader something the grid alone does not.
  local function draft(req, i)
    local rows = req.current[i]
    local title = "### Frame " .. i .. ": current draft\n"
    if same(rows, req.reference) then return title .. "The same as the approved artwork above." end
    for j = 1, i - 1 do
      if same(rows, req.current[j]) then return title .. "The same as frame " .. j .. "." end
    end
    return title .. fence(rows)
  end

  local function drawings(req, add)
    if type(req.shape) == "table" then
      add("### Approved shape (`#` = inside the shape)\n" .. fence(req.shape))
    end
    if type(req.reference) == "table" then
      add("### Approved artwork (the design to build on)\n" .. fence(req.reference))
    end
    local current = type(req.current) == "table" and req.current or {}
    local locked = type(req.locked) == "table" and req.locked or {}
    local pinned = type(req.pinned) == "table" and req.pinned or {}
    for i = 1, req.frames or 1 do
      local shown = type(current[i]) == "table"
      if shown then add(draft(req, i)) end
      if pinned[i] == true then
        add("Frame " .. i .. ' is pinned: reply with "keep" for it.')
      elseif type(locked[i]) == "table" then
        -- Read two ways before: as pixels to draw, or as values listed here.
        -- The values are in the draft; this grid only says where they are.
        local where = shown and "The current draft of this frame, above, already shows them as they must stay."
          or "This frame is empty in the current draft, and these pixels must stay empty."
        add("### Frame " .. i .. ": locked pixels\nThe person placed these pixels by hand. " .. where
          .. " The grid below marks each of them with `#`; give every marked pixel exactly its value in the "
          .. "current draft.\n" .. fence(locked[i]))
      end
    end
    if type(req.only) == "table" then
      add("### Only these pixels may change (`#`)\n" .. fence(req.only))
    end
  end

  -- req: the request.json table. opts.read(name) gives a template's text,
  -- opts.house the person's standing notes, opts.folder the job folder.
  function Pr.build(req, opts)
    opts = opts or {}
    local vars = variables(req, opts)
    local doc = {}
    local function add(block)
      if block then doc[#doc + 1] = block end
    end
    -- A heading followed by a template's text; the bare heading without one.
    local function section(heading, name)
      local text = opts.read and opts.read(name)
      text = type(text) == "string" and trim(Pr.fill(text, vars)) or ""
      if text == "" then return heading end
      return heading and (heading .. "\n" .. text) or text
    end

    add("# BitBrain request " .. vars.id)
    add(section(nil, "intro"))
    add(piece(vars))
    if set(trim(opts.house)) then
      add("## Standing notes from the person\n" .. trim(opts.house))
    end
    add(section("## This pass", "stage-" .. vars.stage))
    add(direction(req))
    add(repeated(req))
    add(wanted(vars))
    add(timing(req))
    add(palette(req))
    drawings(req, add)
    add(section("## How to reply", "reply"))
    return table.concat(doc, "\n\n") .. "\n"
  end

  return Pr
end
