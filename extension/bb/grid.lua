-- Text grids: the form in which artwork travels between Aseprite and the
-- drawing assistant. One symbol is one pixel: "." is empty, a palette symbol is
-- a colour, and "#" marks a pixel in a mask (and "filled" in the shape stage).
-- This file turns images into grids and back, and reads and judges replies.
-- It touches nothing in Aseprite except Image, pixelColor and json.decode.
--
-- HOW A REPLY IS JUDGED (G.validate). tools/bb_check.py mirrors this and the
-- files in tests/fixtures pin it down, so the rules are kept few and the order
-- in which problems are reported is fixed:
--
--  1. The reply must be a JSON object, else not-json; "options" must be a list
--     with at least one entry, else no-options. Either one ends the check.
--     Before any JSON is looked for, the whole text must be UTF-8: text with a
--     UTF-16 byte-order mark (FF FE or FE FF) or any zero byte is not-json
--     "looks like UTF-16", other text that is not UTF-8 is not-json "not UTF-8".
--     Then a JSON part holding the escape \u0000 (an odd number of backslashes
--     before "u0000") is not-json too.
--  2. Options are checked in order. Only the first min(received, asked for, 4)
--     are looked at; any beyond that are ignored unseen.
--  3. An option that is not an object with a "frames" list is bad-option. One
--     with the wrong number of frames is frames-count. Either one ends the
--     check of that option; nothing inside it is reported.
--  4. Frames are checked in order. A frame is
--       the string "keep" (exactly)        -> the frame's current draft;
--       an object whose "runs" is a list   -> a change list;
--       a list whose items are all strings -> a full grid;
--       anything else                      -> bad-frame.
--  5. Full grid: the wrong number of rows is rows-count and is the only thing
--     reported for that frame. Otherwise rows are checked top to bottom, and a
--     row reports at most one problem: row-length if its length is wrong,
--     else bad-symbol for its first symbol that is not allowed.
--  6. Change list: "from" other than "current" or "reference", or "reference"
--     when the request has none, is bad-base and is the only thing reported
--     for that frame. Otherwise runs are checked in order and applied in
--     order, and a run reports at most one problem: bad-run if it is not
--     [whole number, whole number, string]; else bad-run if x < 0, y < 0,
--     y >= height or x + length > width; else bad-symbol for its first symbol
--     that is not allowed.
--  7. Reporting stops after 30 problems; the ones past that are only counted
--     (errors.more), and G.errorLines ends with a line saying how many more
--     there are. One problem anywhere rejects the reply.
--  8. Counts in messages are written "3 rows" but "1 row" (and "0 rows").
--
-- Details the mirror needs:
--  - Whitespace (space, tab, CR, LF, VT, FF, and nothing else) is removed from
--    every row and every run's symbols before anything is counted (so a space
--    in a run does not skip a pixel: [0, 0, "E E"] draws x = 0 and 1). The set is
--    spelled out because Lua's own "%s" follows the system's language settings
--    and would also take single bytes out of characters such as a no-break
--    space or an accented letter.
--  - Lengths are counted in characters, not bytes, so a stray non-ASCII symbol
--    is a bad-symbol and does not throw the row length off.
--  - Allowed symbols are "." and the request's palette symbols; in the shape
--    stage also "#". A shape-stage result is normalised: every symbol other
--    than "." becomes "#".
--  - "current" as a base, and "keep", never fail: a frame with no draft counts
--    as all empty.
--  - A whole number may be written 3 or 3.0 (the decoder here cannot tell them
--    apart); 1.5, "3" and true are not whole numbers.
--  - Once decoded, Lua cannot tell an empty JSON object from an empty list.
--    Where a list is expected, {} counts as an empty list (so a frame {} is a
--    grid with 0 rows). A null inside a list is not a string, object or list.
--  - A label has its whitespace runs collapsed to single spaces, is trimmed and
--    cut to 60 characters; a missing or empty one becomes "option N", and so
--    does one that is not UTF-8 (only an escape such as \ud800 that is half of
--    a pair can make one).
--  - G.extractJson starts at the first "{" and counts "{" and "}" that are
--    outside JSON strings (a string runs from a '"' to the next '"' that is not
--    escaped with a backslash) until the count is back to zero. Text that
--    never gets there has no JSON in it.
return function(import)
  local G = {}
  local pc = app.pixelColor

  G.SYMBOLS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
  G.MAX_SIDE = 96
  G.MAX_COLOURS = 62

  local EMPTY, FILLED = ".", "#"
  local MAX_ERRORS, MAX_OPTIONS, MAX_LABEL = 30, 4, 60
  local GROUP = 8
  local MARK = pc.rgba(255, 0, 220, 255) -- any opaque colour would do for a mask
  local SPACE = "[ \t\r\n\v\f]"

  -- Palettes ------------------------------------------------------------------
  local function newPalette()
    return { list = {}, bySym = {}, byPx = {} }
  end

  local function channels(hex)
    if type(hex) ~= "string" then return nil end
    local r, g, b = hex:match("^#?(%x%x)(%x%x)(%x%x)$")
    if not r then return nil end
    return tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
  end

  local function freeSymbol(pal)
    for i = 1, #G.SYMBOLS do
      local sym = G.SYMBOLS:sub(i, i)
      if not pal.bySym[sym] then return sym end
    end
    return nil
  end

  local function add(pal, sym, r, g, b)
    local px = pc.rgba(r, g, b, 255)
    pal.list[#pal.list + 1] = { sym = sym, hex = string.format("#%02x%02x%02x", r, g, b), px = px }
    pal.bySym[sym] = px
    -- The first symbol given to a colour is the one images are read back with.
    if not pal.byPx[px] then pal.byPx[px] = sym end
  end

  -- A translucent pixel is treated as its colour at full strength: the grids
  -- have no way to say "half there".
  local function solid(px)
    if pc.rgbaA(px) == 255 then return px end
    return pc.rgba(pc.rgbaR(px), pc.rgbaG(px), pc.rgbaB(px), 255)
  end

  -- From a list of "#rrggbb" strings, in order. Repeats and anything that is
  -- not a colour are skipped; colours past the 62nd have no symbol to take.
  function G.palette(hexList)
    local pal = newPalette()
    for _, hex in ipairs(hexList or {}) do
      local r, g, b = channels(hex)
      if r and #pal.list < G.MAX_COLOURS and not pal.byPx[pc.rgba(r, g, b, 255)] then
        add(pal, freeSymbol(pal), r, g, b)
      end
    end
    return pal
  end

  -- From request.json's palette: {{"A", "#1a1c2c"}, ...}. The symbols are taken
  -- as written, because the reply was drawn with them.
  function G.fromPairs(pairList)
    local pal = newPalette()
    for _, pair in ipairs(pairList or {}) do
      local sym = type(pair) == "table" and pair[1]
      local r, g, b = channels(type(pair) == "table" and pair[2])
      if r and type(sym) == "string" and #sym == 1 and not pal.bySym[sym] then
        add(pal, sym, r, g, b)
      end
    end
    return pal
  end

  function G.pairs(pal)
    local out = {}
    for i, entry in ipairs(pal.list) do out[i] = { entry.sym, entry.hex } end
    return out
  end

  -- Gives a symbol to every colour used in `images` (RGB images) that the
  -- palette lacks. Returns how many colours were added and how many distinct
  -- colours were left out because all 62 symbols are taken.
  function G.extend(pal, images)
    if type(images) ~= "table" then images = { images } end
    local added, dropped, left = 0, 0, {}
    for i = 1, #images do
      local img = images[i]
      for y = 0, (img and img.height or 0) - 1 do
        for x = 0, img.width - 1 do
          local px = img:getPixel(x, y)
          if pc.rgbaA(px) > 0 and not pal.byPx[solid(px)] and not left[solid(px)] then
            px = solid(px)
            local sym = #pal.list < G.MAX_COLOURS and freeSymbol(pal)
            if sym then
              add(pal, sym, pc.rgbaR(px), pc.rgbaG(px), pc.rgbaB(px))
              added = added + 1
            else
              left[px] = true
              dropped = dropped + 1
            end
          end
        end
      end
    end
    return added, dropped
  end

  -- The symbol of the palette colour closest to `px`; the earlier colour wins
  -- a tie. An empty pixel, or an empty palette, gives ".".
  function G.nearest(pal, px)
    if pc.rgbaA(px) == 0 then return EMPTY end
    local exact = pal.byPx[solid(px)]
    if exact then return exact end
    local r, g, b = pc.rgbaR(px), pc.rgbaG(px), pc.rgbaB(px)
    local best, bestDistance = EMPTY, math.huge
    for _, entry in ipairs(pal.list) do
      local dr, dg, db = pc.rgbaR(entry.px) - r, pc.rgbaG(entry.px) - g, pc.rgbaB(entry.px) - b
      local distance = dr * dr + dg * dg + db * db
      if distance < bestDistance then best, bestDistance = entry.sym, distance end
    end
    return best
  end

  -- Images <-> grids ----------------------------------------------------------
  local function strip(row)
    if type(row) ~= "string" then return "" end
    return (row:gsub(SPACE .. "+", ""))
  end

  local function read(img, symbolOf)
    local rows, known = {}, {}
    for y = 0, img.height - 1 do
      local row = {}
      for x = 0, img.width - 1 do
        local px = img:getPixel(x, y)
        local sym = known[px]
        if not sym then
          sym = symbolOf(px)
          known[px] = sym
        end
        row[x + 1] = sym
      end
      rows[y + 1] = table.concat(row)
    end
    return rows
  end

  local function draw(rows, w, h, colourOf)
    local img = Image(w, h, ColorMode.RGB)
    if type(rows) ~= "table" then return img end
    for y = 1, math.min(h, #rows) do
      local row = strip(rows[y])
      for x = 1, math.min(w, #row) do
        local px = colourOf(row:sub(x, x))
        if px then img:drawPixel(x - 1, y - 1, px) end
      end
    end
    return img
  end

  -- Palette symbols, "." where the image is empty. A colour the palette lacks
  -- is written as its nearest palette colour.
  function G.rows(img, pal)
    return read(img, function(px) return G.nearest(pal, px) end)
  end

  function G.maskRows(img)
    return read(img, function(px) return pc.rgbaA(px) > 0 and FILLED or EMPTY end)
  end

  function G.isBlank(rows)
    if type(rows) ~= "table" then return true end
    for _, row in ipairs(rows) do
      if type(row) == "string" and row:find("[^%. \t\r\n\v\f]") then return false end
    end
    return true
  end

  -- "#" has no colour of its own: it is drawn with `fillPx` when one is given
  -- (the shape stage) and left empty otherwise.
  function G.image(rows, pal, w, h, fillPx)
    return draw(rows, w, h, function(sym)
      if sym == FILLED then return fillPx end
      return pal and pal.bySym[sym]
    end)
  end

  function G.maskImage(rows, w, h)
    return draw(rows, w, h, function(sym) return sym == FILLED and MARK or nil end)
  end

  -- "ABCDEFGHIJ", 4 -> "ABCD EFGH IJ": a space after every n symbols makes long
  -- rows countable for whoever reads or writes them.
  function G.chunk(row, n)
    n = n or GROUP
    if n < 1 then return row end
    local spaced = row:gsub(string.rep(".", n), "%0 ")
    return (spaced:gsub(" $", ""))
  end

  function G.groups(width)
    return GROUP
  end

  -- Reading a reply -----------------------------------------------------------
  function G.extractJson(text)
    if type(text) ~= "string" then return nil end
    local start = text:find("{", 1, true)
    if not start then return nil end
    local depth, inString, at = 0, false, start
    while true do
      local i = text:find(inString and '[\\"]' or '[{}"]', at)
      if not i then return nil end
      local c = text:sub(i, i)
      if c == "\\" then
        i = i + 1 -- the escaped character cannot end the string
      elseif c == '"' then
        inString = not inString
      elseif c == "{" then
        depth = depth + 1
      else
        depth = depth - 1
        if depth == 0 then return text:sub(start, i) end
      end
      at = i + 1
    end
  end

  -- The integer for a whole number (3 or 3.0), nil for anything else. The test
  -- for a fraction comes first because math.tointeger in Aseprite's Lua rounds
  -- 1.5 down to 1 where standard Lua refuses it.
  local function whole(v)
    if type(v) ~= "number" or v % 1 ~= 0 then return nil end
    return math.tointeger(v)
  end

  -- json.decode hands back userdata whose numbers are all floats, whose lists
  -- cannot be walked with pairs() and whose nulls read as nil. Turn that into
  -- plain tables: whole numbers as integers, and a null inside a list as false
  -- so the list has no holes.
  local function plain(v)
    local kind = type(v)
    if kind == "number" then return whole(v) or v end
    if kind ~= "userdata" and kind ~= "table" then return v end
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
      for key, item in pairs(v) do out[key] = plain(item) end
    end
    return out
  end

  -- JSON text -> plain tables, or nil when it does not parse.
  function G.decode(text)
    if type(text) ~= "string" then return nil end
    local ok, value = pcall(json.decode, text)
    if not ok or value == nil then return nil end
    return plain(value)
  end

  local function refuse(message)
    return { { code = "not-json", message = message } }
  end

  local function notJson()
    return refuse("reply.json is not valid JSON")
  end

  -- Why the text cannot be read at all, or nil. Windows PowerShell 5.1 writes
  -- UTF-16 with ">" and Out-File: a byte-order mark, or else a zero byte
  -- beside every plain letter. Text that is not UTF-8 is refused outright, so
  -- that symbols are counted the same way here and in tools/bb_check.py.
  local function unreadable(text)
    local mark = text:sub(1, 2)
    if mark == "\255\254" or mark == "\254\255" or text:find("\0", 1, true) then
      return "reply.json is not UTF-8 text (it looks like UTF-16); save it as UTF-8"
    end
    if not utf8.len(text) then return "reply.json is not UTF-8 text; save it as UTF-8" end
    return nil
  end

  -- True when the JSON holds the escape \u0000. json.decode cuts every string
  -- and key at it, so "options\u0000x" would quietly read as "options". An
  -- even number of backslashes is an escaped backslash followed by text.
  local function hasZeroEscape(body)
    for slashes in body:gmatch("(\\+)u0000") do
      if #slashes % 2 == 1 then return true end
    end
    return false
  end

  -- The text may be a bare JSON file or a pasted chat answer with a code fence
  -- or sentences around the JSON.
  function G.parseReply(text)
    if type(text) ~= "string" then return nil, notJson() end
    local problem = unreadable(text)
    if problem then return nil, refuse(problem) end
    local body = G.extractJson(text)
    if body and hasZeroEscape(body) then
      return nil, refuse("reply.json contains the escape \\u0000, which is not allowed")
    end
    local reply = body and G.decode(body)
    if type(reply) ~= "table" then return nil, notJson() end
    return reply
  end

  -- Judging a reply -----------------------------------------------------------
  -- True for a table whose keys are exactly 1..n (n may be 0).
  local function isList(v)
    if type(v) ~= "table" then return false end
    local n = 0
    for _ in pairs(v) do n = n + 1 end
    for i = 1, n do
      if v[i] == nil then return false end
    end
    return true
  end

  local function isGrid(v)
    if not isList(v) then return false end
    for i = 1, #v do
      if type(v[i]) ~= "string" then return false end
    end
    return true
  end

  local function length(symbols)
    if not symbols:find("[\128-\255]") then return #symbols end
    return utf8.len(symbols) or #symbols
  end

  -- The first symbol that matches `notAllowed`, as a whole character.
  local function firstBad(symbols, notAllowed)
    local at = symbols:find(notAllowed)
    if not at then return nil end
    return symbols:match("^" .. utf8.charpattern, at) or symbols:sub(at, at)
  end

  -- A pattern matching any one byte that is not an allowed symbol. Letters and
  -- digits must go in bare ("%A" would mean "not a letter"); the rest escaped.
  local function notAllowedPattern(req)
    local set = { "%" .. EMPTY }
    if req.stage == "shape" then set[#set + 1] = "%" .. FILLED end
    for _, pair in ipairs(type(req.palette) == "table" and req.palette or {}) do
      local sym = type(pair) == "table" and pair[1]
      if type(sym) == "string" and #sym == 1 then set[#set + 1] = sym:gsub("[^A-Za-z0-9]", "%%%0") end
    end
    return "[^" .. table.concat(set) .. "]"
  end

  -- A grid the request carries (a draft or the reference) as h clean rows. A
  -- missing grid, or a row of the wrong size, counts as empty.
  local function baseRows(grid, w, h)
    local rows = {}
    for y = 1, h do
      local row = type(grid) == "table" and strip(grid[y]) or ""
      rows[y] = #row == w and row or string.rep(EMPTY, w)
    end
    return rows
  end

  local function label(v, o)
    local text = type(v) == "string" and (v:gsub(SPACE .. "+", " ")):match("^ ?(.-) ?$") or ""
    if text == "" then return "option " .. o end
    -- Not UTF-8 (from an escape such as \ud800): a cut could split a character.
    local n = utf8.len(text)
    if not n then return "option " .. o end
    if n > MAX_LABEL then text = text:sub(1, utf8.offset(text, MAX_LABEL + 1) - 1) end
    return text
  end

  -- "1 row", "3 rows": how many there are of something.
  local function count(n, word)
    return n .. " " .. word .. (n == 1 and "" or "s")
  end

  local function where(o, f, kind, n)
    local text = "option " .. o
    if f then text = text .. ", frame " .. f end
    if kind then text = text .. ", " .. kind .. " " .. n end
    return text
  end

  -- req: the request.json table. reply: what G.parseReply returned.
  -- Returns { options = { { label =, frames = { rows, ... } }, ... } } with every
  -- frame a full grid, or nil and a list of
  -- { code =, option =, frame =, row =, run =, message = } (1-based; a field is
  -- nil where it does not apply).
  function G.validate(req, reply)
    if type(reply) ~= "table" then return nil, notJson() end
    local options = reply.options
    if not isList(options) or #options == 0 then
      return nil, { { code = "no-options", message = '"options" is missing or empty' } }
    end

    local w, h = req.width, req.height
    local frames = whole(req.frames) or 1
    local asked = math.max(whole(req.options) or MAX_OPTIONS, 1)
    local current = type(req.current) == "table" and req.current or {}
    local shapeStage = req.stage == "shape"
    local notAllowed = notAllowedPattern(req)
    local errors = { more = 0 }

    -- Past the cap a problem is only counted, so the assistant can be told the
    -- list is incomplete instead of fixing it piece by piece.
    local function report(code, text, o, f, kind, n)
      if #errors >= MAX_ERRORS then
        errors.more = errors.more + 1
        return
      end
      errors[#errors + 1] = {
        code = code, option = o, frame = f,
        row = kind == "row" and n or nil, run = kind == "run" and n or nil,
        message = where(o, f, kind, n) .. (code == "bad-option" and " " or ": ") .. text,
      }
    end

    -- Length first; symbols are only looked at when the length is right.
    local function symbolProblem(symbols)
      local bad = firstBad(symbols, notAllowed)
      return bad and ('symbol "' .. bad .. '" is not in the palette')
    end

    local function grid(o, f, frame)
      if #frame ~= h then
        return report("rows-count", count(#frame, "row") .. ", expected " .. h, o, f)
      end
      local rows = {}
      for r = 1, h do
        local row = strip(frame[r])
        local n = length(row)
        if n ~= w then
          report("row-length", count(n, "symbol") .. ", expected " .. w, o, f, "row", r)
        else
          local problem = symbolProblem(row)
          if problem then report("bad-symbol", problem, o, f, "row", r) end
        end
        rows[r] = row
      end
      return rows
    end

    local function applyRun(rows, run, o, f, k)
      local x, y, symbols = nil, nil, nil
      if isList(run) and #run == 3 then x, y, symbols = whole(run[1]), whole(run[2]), run[3] end
      if not x or not y or type(symbols) ~= "string" then
        return report("bad-run", 'must be [x, y, "SYMBOLS"]', o, f, "run", k)
      end
      symbols = strip(symbols)
      local n = length(symbols)
      if x < 0 or y < 0 or y >= h or x + n > w then
        return report("bad-run", "leaves the canvas", o, f, "run", k)
      end
      local problem = symbolProblem(symbols)
      if problem then return report("bad-symbol", problem, o, f, "run", k) end
      local row = rows[y + 1]
      rows[y + 1] = row:sub(1, x) .. symbols .. row:sub(x + n + 1)
    end

    local function changes(o, f, frame)
      local from = frame.from
      if from ~= "current" and from ~= "reference" then
        return report("bad-base", '"from" must be "current" or "reference"', o, f)
      end
      if from == "reference" and type(req.reference) ~= "table" then
        return report("bad-base", 'there is no "reference" to change from', o, f)
      end
      local rows = baseRows(from == "reference" and req.reference or current[f], w, h)
      for k = 1, #frame.runs do applyRun(rows, frame.runs[k], o, f, k) end
      return rows
    end

    local function resolve(o, f, frame)
      if frame == "keep" then return baseRows(current[f], w, h) end
      if type(frame) == "table" and isList(frame.runs) then return changes(o, f, frame) end
      if isGrid(frame) then return grid(o, f, frame) end
      return report("bad-frame", 'not a grid, a change list or "keep"', o, f)
    end

    local result = { options = {} }
    for o = 1, math.min(#options, asked, MAX_OPTIONS) do
      local option = options[o]
      if type(option) ~= "table" or not isList(option.frames) then
        report("bad-option", 'has no "frames" list', o)
      elseif #option.frames ~= frames then
        report("frames-count", count(#option.frames, "frame") .. ", expected " .. frames, o)
      else
        local out = { label = label(option.label, o), frames = {} }
        for f = 1, frames do
          local rows = resolve(o, f, option.frames[f]) or {}
          for r = 1, shapeStage and #rows or 0 do
            rows[r] = rows[r]:gsub("[^%.]", FILLED)
          end
          out.frames[f] = rows
        end
        result.options[o] = out
      end
    end

    if #errors > 0 then return nil, errors end
    return result
  end

  -- One line per problem, and a last one when problems past the cap were left out.
  function G.errorLines(errors)
    local lines = {}
    for i, e in ipairs(errors or {}) do lines[i] = e.message end
    local more = type(errors) == "table" and whole(errors.more) or 0
    if more > 0 then
      lines[#lines + 1] = "and " .. count(more, "more problem")
        .. " not listed here; check the whole reply, not only the lines above"
    end
    return lines
  end

  return G
end
