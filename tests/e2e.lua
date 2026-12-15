-- BitBrain: headless end-to-end test, run in Aseprite's batch mode.
--
--   aseprite -b --script-param root=<empty temporary folder> --script-param ext=<path to extension/>
--            --script tests/e2e.lua
--
-- Every --script-param must come before --script. Optional parameters:
--   fixtures=<folder>   the validator fixtures (default: the "fixtures" folder beside this file)
--   work=<folder>       where the test saves its .aseprite file (default: <root>/e2e-files)
--
-- `root` becomes the shared folder of the test. NEVER point it at a real one.
--
-- Batch mode has no dialogs, no timers and no permission prompts, so the test
-- plays both other parties itself. It is the window: it calls the pipeline and
-- X.poll() in the order the window does. And it is the drawing assistant: it
-- reads the shared folder and writes reply.json and ask.json with plain io,
-- knowing nothing but the files. Everything below the window is loaded through
-- bb/loader.lua exactly as the extension loads it. Section 15 then runs the
-- window's own logic (bb/ui.lua) through UI.model, UI.act and UI.tick, with the
-- clipboard stood in for, so the test never reads or changes the real one.
--
-- Output: one "FAIL: <check>  [detail]" line per failed check, then a last line
-- "E2E PASS: n passed, 0 failed" or "E2E FAIL: n passed, m failed".
local fs = app.fs
local pc = app.pixelColor
local root, ext = app.params.root, app.params.ext

if type(root) ~= "string" or root == "" or type(ext) ~= "string" or ext == "" then
  print("E2E FAIL: give --script-param root=<empty temporary folder> and --script-param ext=<extension folder>, "
    .. "both before --script")
  return
end

-- Checks ------------------------------------------------------------------------
local passed, failed = 0, 0

local function show(v, depth)
  depth = depth or 0
  if type(v) == "string" then return depth == 0 and v or string.format("%q", v) end
  if type(v) ~= "table" then return tostring(v) end
  if depth > 4 then return "{...}" end
  local parts, keys = {}, {}
  for i, item in ipairs(v) do parts[i] = show(item, depth + 1) end
  for k in pairs(v) do
    if type(k) ~= "number" or k < 1 or k > #v or k % 1 ~= 0 then keys[#keys + 1] = k end
  end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(keys) do parts[#parts + 1] = tostring(k) .. "=" .. show(v[k], depth + 1) end
  return "{" .. table.concat(parts, ", ") .. "}"
end

local function check(name, cond, detail)
  if cond then
    passed = passed + 1
    return true
  end
  failed = failed + 1
  local text = detail ~= nil and show(detail) or nil
  if text and #text > 700 then text = text:sub(1, 700) .. "..." end
  print("FAIL: " .. name .. (text and ("  [" .. text:gsub("%s*\n%s*", " | ") .. "]") or ""))
  return false
end

-- Where two values first differ, or nil when they hold the same.
local function difference(got, want, path)
  path = path or "value"
  if type(got) ~= "table" or type(want) ~= "table" then
    if got == want then return nil end
    return path .. ": got " .. show(got, 1) .. ", expected " .. show(want, 1)
  end
  for k, v in pairs(want) do
    local d = difference(got[k], v, path .. "." .. tostring(k))
    if d then return d end
  end
  for k in pairs(got) do
    if want[k] == nil then return path .. "." .. tostring(k) .. ": not expected, got " .. show(got[k], 1) end
  end
  return nil
end

local function eq(name, got, want)
  local d = difference(got, want)
  return check(name, d == nil, d)
end

local function has(text, piece)
  return type(text) == "string" and text:find(piece, 1, true) ~= nil
end

-- For the steps a section cannot go on without.
local function must(value, why)
  if not value then error(tostring(why or "a step the test depends on failed"), 2) end
  return value
end

-- A section that raises an error fails one check and the test goes on.
local function section(title, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then check(title .. ": ran to the end", false, err) end
end

local function finish()
  print(string.format("E2E %s: %d passed, %d failed", failed == 0 and "PASS" or "FAIL", passed, failed))
end

-- Modules -----------------------------------------------------------------------
local okLoader, import = pcall(function() return dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext) end)
if not check("the module loader loads", okLoader and type(import) == "function", import) then
  finish()
  return
end

local function need(name)
  local ok, module = pcall(import, name)
  check("module '" .. name .. "' loads", ok and type(module) == "table", module)
  return ok and module or nil
end

local F, G, Pr, S, C, P, X, presets = need("files"), need("grid"), need("prompts"), need("state"),
  need("canvas"), need("pipeline"), need("exchange"), need("presets")
if not (F and G and Pr and S and C and P and X and presets) then
  finish()
  return
end

-- Files, as the assistant sees them ---------------------------------------------
local function inRoot(...)
  local path = root
  for _, part in ipairs({ ... }) do path = fs.joinPath(path, part) end
  return path
end

local function jobFile(job, name)
  return inRoot("jobs", job, name)
end

local function slurp(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local text = file:read("a")
  file:close()
  return text
end

local function spit(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

local function readJson(path)
  return G.decode(slurp(path) or "") or {}
end

local function slashed(path)
  return (tostring(path):gsub("\\", "/"))
end

local function number(job)
  return tonumber(tostring(job):match("^(%d%d%d%d)%-%a+$"))
end

-- Pictures ----------------------------------------------------------------------
local W, H = 16, 16
local HEX = { "#1a1c2c", "#5d275d", "#b13e53", "#ef7d57", "#ffcd75" }
local PAIRS = { { "A", HEX[1] }, { "B", HEX[2] }, { "C", HEX[3] }, { "D", HEX[4] }, { "E", HEX[5] } }
local PAL = G.palette(HEX)

local function channels(hex)
  return tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16), tonumber(hex:sub(6, 7), 16)
end

local function colour(hex)
  local r, g, b = channels(hex)
  return pc.rgba(r, g, b, 255)
end

local DARK, HAND = colour(HEX[1]), colour(HEX[4])

local function grid(fn)
  local rows = {}
  for y = 0, H - 1 do
    local row = {}
    for x = 0, W - 1 do row[x + 1] = fn(x, y) end
    rows[y + 1] = table.concat(row)
  end
  return rows
end

local function box(x0, y0, x1, y1, symbol)
  return grid(function(x, y) return x >= x0 and x <= x1 and y >= y0 and y <= y1 and symbol or "." end)
end

local function symbolAt(rows, x, y)
  return rows[y + 1]:sub(x + 1, x + 1)
end

-- A copy of `rows` with {x, y, "SYMBOLS"} runs written over it, as a change list does.
local function with(rows, runs)
  local out = {}
  for i, row in ipairs(rows) do out[i] = row end
  for _, run in ipairs(runs) do
    local x, y, symbols = run[1], run[2], run[3]
    out[y + 1] = out[y + 1]:sub(1, x) .. symbols .. out[y + 1]:sub(x + #symbols + 1)
  end
  return out
end

local function spaced(rows)
  local out = {}
  for i, row in ipairs(rows) do out[i] = G.chunk(row, 8) end
  return out
end

local BLANK = grid(function() return "." end)
local LEFT_HALF = grid(function(x) return x < 8 and "#" or "." end)

local function size(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

local function newSprite(hexes, mode)
  local spr = Sprite(W, H, mode or ColorMode.RGB)
  app.sprite = spr
  local pal = Palette(#hexes)
  for i, hex in ipairs(hexes) do
    local r, g, b = channels(hex)
    pal:setColor(i - 1, Color { r = r, g = g, b = b, a = 255 })
  end
  spr:setPalette(pal)
  return spr
end

local function rowsOf(spr, layer, frame, pal)
  return G.rows(C.read(spr, layer, frame), pal or PAL)
end

local function maskOf(spr, layer, frame)
  return G.maskRows(C.read(spr, layer, frame))
end

local function pixel(spr, layer, frame, x, y)
  return C.read(spr, layer, frame):getPixel(x, y)
end

local function empty(px)
  return pc.rgbaA(px) == 0
end

-- The person draws: pixels = { {x, y, color or 0 to erase}, ... }.
local function draw(spr, layer, frame, pixels)
  app.sprite = spr
  app.transaction("Hand edit", function()
    local img = C.read(spr, layer, frame)
    for _, p in ipairs(pixels) do img:drawPixel(p[1], p[2], p[3]) end
    C.write(spr, layer, frame, img)
  end)
end

local function paint(spr, layer, frame, rows, pal)
  app.sprite = spr
  app.transaction("Hand edit", function()
    C.write(spr, layer, frame, G.image(rows, pal or PAL, W, H))
  end)
end

local function visibleOptions(spr, stepId)
  local out = {}
  for k, layer in pairs(C.candidates(spr, stepId)) do
    if layer.isVisible then out[#out + 1] = k end
  end
  table.sort(out)
  return out
end

-- The window's part ---------------------------------------------------------------
-- The piece is read from the file before every action, as the window does: it
-- is the file that undo, redo and reopening change.
local function piece(spr)
  return must(S.load(spr), "the file holds no piece")
end

local function stepOf(spr, id)
  local st = piece(spr)
  return must(S.step(st, id), "the piece has no step " .. tostring(id)), st
end

-- "Ask for options": describe the step, post the request, note the job on the step.
local function ask(spr, id, opts)
  local step, st = stepOf(spr, id)
  local req, why = P.request(spr, st, step, opts)
  if not req then return nil, why end
  local job, err = X.post(req, step.kind)
  if not job then return nil, err end
  must(P.asked(spr, st, step, job, req))
  return job
end

-- "Show options": put the held reply of `job` on the canvas.
local function showOptions(spr, id, job)
  local step, st = stepOf(spr, id)
  local req, result = X.request(job), X.ready(job)
  if not (req and result) then return nil, "no accepted reply is held for " .. tostring(job) end
  local summary, err = P.receive(spr, st, step, req, result)
  if summary then X.close(job) end
  return summary, err
end

local function adopt(spr, id, k)
  local step, st = stepOf(spr, id)
  return P.adopt(spr, st, step, k)
end

local function approve(spr, id)
  local step, st = stepOf(spr, id)
  return P.approve(spr, st, step)
end

local function locks(spr, id)
  return P.lockCount(spr, (stepOf(spr, id)))
end

-- The assistant's part ----------------------------------------------------------
local function answer(job, options)
  local text = type(options) == "string" and options or json.encode({ options = options })
  spit(jobFile(job, "reply.json"), text)
  return text
end

local function accepted(events, job, count)
  local e = events[1]
  return #events == 1 and e.kind == "reply" and e.id == job and e.ok == true and e.count == count
end

-- One whole exchange: ask, the assistant answers, the person looks at the options.
local function round(spr, id, opts, options)
  local job = must(ask(spr, id, opts))
  answer(job, options)
  local events = X.poll()
  must(accepted(events, job, #options), "the reply to " .. job .. " was not accepted: " .. show(events, 1))
  local req, result = X.request(job), X.ready(job)
  local summary = must(showOptions(spr, id, job))
  return summary, job, req, result
end

local ACCEPTED = " received. The person will review them in Aseprite.\n"
local NOT_ACCEPTED = "Fix these and write reply.json again. Nothing was shown to the person.\n"

-- Shared between sections ---------------------------------------------------------
local prefs = {}     -- stands in for plugin.preferences
local main           -- the sprite the still, the variation and the motion are built in
local still          -- rows of the approved still
local varId, motId   -- the ids of the variation and the motion
local varReq, varResult

local function stillApproved(spr)
  local st = spr and S.load(spr)
  local detail = st and S.step(st, "detail")
  return detail ~= nil and detail.status == "approved"
end

-- An approved still without any exchange, for the sections that need one when
-- the still section did not get that far.
local function quickStill()
  local spr = newSprite(HEX)
  local st = must(P.start(spr, { subject = "a paper lantern", style = "" }))
  must(P.skip(spr, st, S.step(st, "shape")))
  must(P.skip(spr, st, S.step(st, "colour")))
  paint(spr, C.layer(spr, "art"), 1, box(3, 3, 12, 12, "B"))
  must(P.approve(spr, st, S.step(st, "detail")))
  return spr
end

-- 0. The names other files are written against -----------------------------------
section("names", function()
  eq("names: where the piece is stored, and its version", { S.KEY, S.VERSION }, { "bitbrain/bitbrain", 2 })
  eq("names: step titles", S.KIND_TITLE,
    { shape = "Shape", colour = "Color", detail = "Detail", variation = "Variation", motion = "Motion" })
  eq("names: the layer each kind of step paints on", S.KIND_ROLE,
    { shape = "shape", colour = "colour", detail = "art", variation = "art", motion = "art" })
  eq("names: the limits of a grid", { G.SYMBOLS, G.MAX_SIDE, G.MAX_COLOURS, G.groups(32), P.MAX_SIDE, P.RECOMMENDED_SIDE },
    { "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", 96, 62, 8, 96, 64 })
  eq("names: rows are spaced in groups", G.chunk("ABCDEFGHIJ", 4), "ABCD EFGH IJ")
  local title = S.title({ kind = "motion", title = string.rep("very ", 12) .. "long" })
  check("names: a long description is cut to 28 characters in a title",
    has(title, "Motion: very very") and #title <= #"Motion: " + 28, title)
end)

-- 1. Connect ------------------------------------------------------------------------
section("connect", function()
  X.setup({ preferences = prefs, path = ext }, ext)
  check("connect: nothing is connected at the start", X.connected() == false and F.root() == nil)
  eq("connect: poll does nothing before a folder is connected", X.poll(), {})
  local refusedPost, why = X.post({ width = W, height = H, stage = "shape" }, "shape")
  check("connect: a request cannot be posted before connecting", refusedPost == nil and type(why) == "string", why)
  check("connect: the default folder is <home>/BitBrain",
    fs.fileName(X.defaultRoot()) == "BitBrain", X.defaultRoot())

  local ok, err = X.connect(root)
  check("connect: connecting the folder succeeds", ok == true, err)
  check("connect: connected afterwards", X.connected() == true)
  check("connect: the folder is remembered in the preferences",
    prefs.connected == true and slashed(prefs.root) == slashed(fs.normalizePath(root)), prefs)
  check("connect: X.root and F.root name the folder",
    slashed(X.root()) == slashed(fs.normalizePath(root)) and slashed(F.root()) == slashed(X.root()), X.root())
  check("connect: jobs/ and prompts/ exist", fs.isDirectory(inRoot("jobs")) and fs.isDirectory(inRoot("prompts")))
  local playbook = slurp(fs.joinPath(ext, "assistant", "PLAYBOOK.md"))
  check("connect: AGENTS.md is the playbook", playbook ~= nil and slurp(inRoot("AGENTS.md")) == playbook)
  eq("connect: CLAUDE.md points at AGENTS.md", (slurp(inRoot("CLAUDE.md")) or ""):gsub("%s+$", ""), "@AGENTS.md")
  local status = readJson(inRoot("status.json"))
  local updated = status.updated
  status.updated = nil
  eq("connect: status.json says nothing is waiting", status,
    { protocol = 1, app = "BitBrain", version = "0.4.1", waiting = false, request = false,
      playbook = "AGENTS.md", agents_kept = false })
  check("connect: status.json carries a timestamp in UTC, marked with Z",
    type(updated) == "string" and updated:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") ~= nil, updated)
  check("connect: the self-test file is gone", not fs.isFile(inRoot("connection-test.txt")))
  check("connect: nothing is waiting", X.waiting() == nil)
end)

if not X.connected() then
  check("the rest of the test needs a connected folder", false)
  finish()
  return
end

-- 2. The still, through the files ---------------------------------------------------
local SHAPE_FIRST = box(2, 5, 13, 12, "#")
-- The second pass as it is shown (a big box with the three locked pixels in it)
-- and as it is used (with one more pixel, drawn while the options were on screen).
local SHAPE_SHOWN = with(box(1, 1, 14, 14, "#"), { { 0, 0, "#" }, { 6, 6, "." }, { 15, 15, "#" } })
local SHAPE = with(SHAPE_SHOWN, { { 0, 15, "#" } })
local FLAT = grid(function(x, y) return symbolAt(SHAPE, x, y) == "#" and "B" or "." end)

section("still", function()
  main = newSprite(HEX)
  local st, why = P.start(main, { subject = "a paper lantern", style = "clean, chunky" })
  must(st, why)
  local stored = S.load(main)
  check("start: the piece is stored in the file", stored ~= nil)
  eq("start: a new piece is three pending steps with the shape active",
    stored and { stored.version, stored.active, stored.brief.subject, stored.brief.style, #stored.steps,
                 stored.steps[1].id, stored.steps[2].id, stored.steps[3].id,
                 stored.steps[1].status, stored.steps[2].status, stored.steps[3].status },
    { 2, "shape", "a paper lantern", "clean, chunky", 3, "shape", "colour", "detail",
      "pending", "pending", "pending" })
  local again, refusal = P.start(main, { subject = "another" })
  check("start: a second piece in the same file is refused", again == nil and type(refusal) == "string", refusal)
  local names = {}
  for _, role in ipairs({ "group", "shape", "colour", "art" }) do
    local layer = C.layer(main, role)
    names[#names + 1] = layer and layer.name or "(missing)"
  end
  eq("start: the layers are there under their names", names,
    { "BitBrain", "1 Shape", "2 Color", "3 Artwork" })
  check("start: there is no options group until options arrive", C.layer(main, "candidates") == nil)
  eq("start: the still owns frame 1 through its tag", C.frames(main, S.step(st, "shape")), { 1 })
  check("start: color and detail wait for the shape",
    S.available(st, S.step(st, "colour")) == false and S.available(st, S.step(st, "detail")) == false)

  local shapeLayer, colorLayer, art = C.layer(main, "shape"), C.layer(main, "colour"), C.layer(main, "art")

  -- Shape, first pass: no draft yet.
  local before = main.properties(S.KEY).state
  local described = P.request(main, st, S.step(st, "shape"), { note = "round and squat", count = 3 })
  check("shape: describing a request leaves the file alone",
    described ~= nil and main.properties(S.KEY).state == before and size(C.candidates(main, "shape")) == 0)

  local job1 = must(ask(main, "shape", { note = "round and squat", count = 3 }))
  check("shape: the job id is a 4-digit number and the stage", job1:match("^%d%d%d%d%-shape$") ~= nil, job1)
  check("shape: the job is the one waiting", X.waiting() == job1, X.waiting())
  eq("shape: request.json holds exactly the request", readJson(jobFile(job1, "request.json")), {
    protocol = 1, id = job1, session = st.session, step = "shape", stage = "shape",
    width = W, height = H, frames = 1, options = 3, palette = PAIRS,
    subject = "a paper lantern", style = "clean, chunky", title = "", note = "round and squat",
    shape = false, reference = false, current = { false }, locked = { false }, pinned = { false }, only = false,
    palette_left_out = 0, fps = false, loop = false, earlier = 0,
  })
  local md = slurp(jobFile(job1, "request.md")) or ""
  for _, text in ipairs({
    "# BitBrain request " .. job1, "## The piece", "- Subject: a paper lantern", "- Detailed description: clean, chunky",
    "- Canvas: 16 wide x 16 high, in pixels", "## This pass",
    "Direction from the person for this pass: round and squat",
    "Wanted: 3 options, each with exactly 1 frame.", "## Palette", "`#` = filled", "## How to reply",
    slashed(X.root()) .. "/jobs/" .. job1,
  }) do
    check("shape: request.md has '" .. text .. "'", has(md, text))
  end
  check("shape: request.md lists no colors in the shape stage", not has(md, "`A` = " .. HEX[1]))
  check("shape: request.md offers no change list when there is nothing to change",
    not has(md, '"from"') and not has(md, '"keep"'))
  local status = readJson(inRoot("status.json"))
  eq("shape: status.json names the waiting job", { status.protocol, status.waiting, status.request },
    { 1, job1, "jobs/" .. job1 .. "/request.md" })
  eq("shape: poll reports nothing while the assistant is drawing", X.poll(), {})
  check("shape: nothing is ready before a reply", X.ready(job1) == nil)

  -- The assistant answers: "#", palette symbols, spaced rows, a long label, one option too many.
  local third = box(5, 2, 10, 13, "#")
  local sent = answer(job1, {
    { label = "round and squat", frames = { box(4, 3, 11, 12, "#") } },
    { frames = { grid(function(x, y)
      return symbolAt(SHAPE_FIRST, x, y) == "#" and (x < 8 and "A" or "B") or "."
    end) } },
    { label = string.rep("long ", 20), frames = { spaced(third) } },
    { label = "one too many", frames = { BLANK } },
  })
  local events = X.poll()
  check("shape: the reply is accepted with the three options asked for", accepted(events, job1, 3), events)
  check("shape: reply.json was taken", not fs.isFile(jobFile(job1, "reply.json")))
  check("shape: the reply is kept as reply.1.json", slurp(jobFile(job1, "reply.1.json")) == sent)
  eq("shape: result.md says accepted", slurp(jobFile(job1, "result.md")), "Attempt 1: ACCEPTED\n3 options" .. ACCEPTED)
  status = readJson(inRoot("status.json"))
  eq("shape: status.json says nothing is waiting any more", { status.waiting, status.request }, { false, false })
  check("shape: nothing is waiting in memory either", X.waiting() == nil, X.waiting())

  local held = X.ready(job1)
  check("shape: the accepted options are held", held ~= nil and #held.options == 3, held and #held.options)
  must(held, "no options are held for " .. job1)
  eq("shape: labels are kept, defaulted and cut to 60 characters",
    { held.options[1].label, held.options[2].label, #held.options[3].label }, { "round and squat", "option 2", 60 })
  eq("shape: palette symbols count as filled", held.options[2].frames[1], SHAPE_FIRST)
  eq("shape: spaces in rows are ignored", held.options[3].frames[1], third)
  check("shape: held options are not on the canvas",
    size(C.candidates(main, "shape")) == 0 and C.read(main, shapeLayer, 1):isEmpty()
      and S.step(piece(main), "shape").options == nil)

  -- Show options (not yet closed in the exchange, so the undo below can be followed).
  local step
  step, st = stepOf(main, "shape")
  local summary, err = P.receive(main, st, step, X.request(job1), held)
  eq("shape: showing the options gives a one-sentence summary", summary or err, "3 options ready.")
  local options = C.candidates(main, "shape")
  check("shape: three option layers", size(options) == 3, size(options))
  must(options[1] and options[2] and options[3], "the option layers are missing")
  local marked = true
  for k = 1, 3 do
    local props = options[k].properties(S.KEY)
    marked = marked and props.option == k and props.step == "shape" and C.delivered(main, "shape", k) ~= nil
  end
  check("shape: every option layer names its step and has an as-delivered copy", marked)
  local optionGroup = C.layer(main, "candidates")
  check("shape: the options group is there, named, just above the artwork layer",
    optionGroup ~= nil and optionGroup.name == "Options (pick one)" and optionGroup.parent == C.layer(main, "group")
      and optionGroup.stackIndex == C.layer(main, "art").stackIndex + 1,
    optionGroup and optionGroup.stackIndex)
  local memory = C.layer(main, "memory")
  check("shape: the memory group is hidden", memory ~= nil and memory.isVisible == false)
  eq("shape: option 1 is the one shown", visibleOptions(main, "shape"), { 1 })
  check("shape: the working layer is untouched until an option is used", C.read(main, shapeLayer, 1):isEmpty())
  eq("shape: option 1 is the picture that was sent", maskOf(main, options[1], 1), box(4, 3, 11, 12, "#"))
  check("shape: the shape is drawn with the darkest palette color", pixel(main, options[1], 1, 4, 3) == DARK)
  step, st = stepOf(main, "shape")
  eq("shape: the step records its options", step.options, { n = 3, labels = { "round and squat", "option 2",
    held.options[3].label } })
  check("shape: the step no longer names a job", step.job == nil, step.job)
  local approved, whyNot = P.approve(main, st, step)
  check("shape: approving is refused while options are on screen", approved == nil and type(whyNot) == "string", whyNot)
  local asked, whyNotAsk = ask(main, "shape", {})
  check("shape: asking again is refused while options are on screen",
    asked == nil and type(whyNotAsk) == "string" and X.waiting() == nil, whyNotAsk)

  -- Undo and redo of "Show options".
  app.sprite = main
  app.undo()
  step = stepOf(main, "shape")
  check("undo: one undo takes the options off the canvas",
    size(C.candidates(main, "shape")) == 0 and C.delivered(main, "shape", 1) == nil and step.options == nil
      and C.layer(main, "candidates") == nil,
    { layers = size(C.candidates(main, "shape")), options = step.options })
  check("undo: the step names its job again", step.job == job1, step.job)
  check("undo: the reply is still held, so it can be shown again", X.ready(job1) ~= nil)
  app.redo()
  step = stepOf(main, "shape")
  check("undo: redo brings the options back",
    size(C.candidates(main, "shape")) == 3 and step.options ~= nil and step.options.n == 3
      and C.layer(main, "candidates") ~= nil)
  X.close(job1)
  check("shape: a closed job holds nothing", X.ready(job1) == nil)

  -- Preview, then use option 2.
  step = stepOf(main, "shape")
  check("shape: previewing option 2", P.select(main, step, 2) == true)
  eq("shape: only option 2 is shown now", visibleOptions(main, "shape"), { 2 })
  check("shape: there is no option 7 to preview", not P.select(main, step, 7))
  local used, useErr = adopt(main, "shape", 2)
  check("shape: using option 2 succeeds", used == true, useErr)
  eq("shape: the option became the draft", maskOf(main, shapeLayer, 1), SHAPE_FIRST)
  check("shape: the option layers and their copies are gone",
    size(C.candidates(main, "shape")) == 0 and C.delivered(main, "shape", 2) == nil)
  check("shape: the empty options group is gone too", C.layer(main, "candidates") == nil)
  step = stepOf(main, "shape")
  eq("shape: the step is a draft without options", { step.status, step.options }, { "draft", nil })
  check("shape: a fresh draft has no locked pixels", locks(main, "shape") == 0, locks(main, "shape"))

  -- Hand edits become locks: one pixel added, one erased.
  draw(main, shapeLayer, 1, { { 0, 0, HAND }, { 6, 6, 0 } })
  check("locks: two hand-edited pixels are locked", locks(main, "shape") == 2, locks(main, "shape"))
  local job2 = must(ask(main, "shape", { note = "bolder", count = 2 }))
  check("locks: job numbers run on by one", number(job2) == number(job1) + 1, job2)
  local request = readJson(jobFile(job2, "request.json"))
  eq("locks: the request shows the draft as a mask", request.current,
    { with(SHAPE_FIRST, { { 0, 0, "#" }, { 6, 6, "." } }) })
  eq("locks: the request marks the two locked pixels", request.locked,
    { with(BLANK, { { 0, 0, "#" }, { 6, 6, "#" } }) })
  eq("locks: the request carries the new direction", { request.note, request.options, request.stage },
    { "bolder", 2, "shape" })
  md = slurp(jobFile(job2, "request.md")) or ""
  check("locks: request.md shows the draft and the locked pixels",
    has(md, "### Frame 1: current draft") and has(md, "### Frame 1: locked pixels"))
  check("locks: request.md now offers a change list and \"keep\"", has(md, '"from": "current"') and has(md, '"keep"'))

  -- Drawn while the assistant is still at work: protected as well.
  draw(main, shapeLayer, 1, { { 15, 15, HAND } })
  answer(job2, {
    { label = "big", frames = { box(1, 1, 14, 14, "#") } },
    { label = "small", frames = { box(8, 8, 9, 9, "#") } },
  })
  check("locks: the second reply is accepted", accepted(X.poll(), job2, 2))
  summary, err = showOptions(main, "shape", job2)
  check("locks: the summary counts the locked pixels",
    has(summary, "2 options ready") and has(summary, "your 3 locked px kept in each"), summary or err)
  options = C.candidates(main, "shape")
  for k = 1, 2 do
    local layer = must(options[k], "option " .. k .. " is missing")
    check("locks: option " .. k .. " keeps the pixel added by hand", pixel(main, layer, 1, 0, 0) == HAND)
    check("locks: option " .. k .. " keeps the pixel erased by hand", empty(pixel(main, layer, 1, 6, 6)))
    check("locks: option " .. k .. " keeps the pixel drawn while waiting", pixel(main, layer, 1, 15, 15) == HAND)
  end
  eq("locks: apart from the locks option 1 is what was sent", maskOf(main, options[1], 1), SHAPE_SHOWN)
  -- A stroke on the working layer while the options are on screen goes into the pick as well.
  draw(main, shapeLayer, 1, { { 0, 15, HAND } })
  must(adopt(main, "shape", 1))
  check("locks: the locks survive using an option, and the late stroke joins them", locks(main, "shape") == 4,
    locks(main, "shape"))
  eq("locks: the draft is the option with every hand edit in it", maskOf(main, shapeLayer, 1), SHAPE)
  check("locks: the late stroke kept its color", pixel(main, shapeLayer, 1, 0, 15) == HAND)

  -- Approve the shape.
  local ok, nextStep = approve(main, "shape")
  check("approve: the shape is approved and color is next", ok == true and type(nextStep) == "table"
    and nextStep.id == "colour", nextStep)
  step, st = stepOf(main, "shape")
  eq("approve: the piece moved on", { step.status, st.active }, { "approved", "colour" })
  check("approve: the shape layer is locked against stray strokes", shapeLayer.isEditable == false)
  local again2, refusal2 = ask(main, "shape", {})
  check("approve: no request can be raised for an approved step", again2 == nil and type(refusal2) == "string", refusal2)
  eq("approve: approved work matches its record", #P.integrity(main, st), 0)

  -- Color: a rejected reply first.
  local job3 = must(ask(main, "colour", { note = "warm", count = 2 }))
  request = readJson(jobFile(job3, "request.json"))
  eq("color: the request carries the approved shape and no draft",
    { request.stage, request.step, request.shape, request.current, request.reference, request.options },
    { "colour", "colour", SHAPE, { false }, false, 2 })
  check("color: request.md shows the approved shape", has(slurp(jobFile(job3, "request.md")), "### Approved shape"))

  local tooLong = grid(function() return "B" end)
  tooLong[7] = tooLong[7] .. "B"
  local tooFew = grid(function() return "C" end)
  tooFew[#tooFew] = nil
  local bad = answer(job3, { { label = "a", frames = { tooLong } }, { label = "b", frames = { tooFew } } })
  events = X.poll()
  local event = events[1] or {}
  check("rejected: poll reports the reply as not accepted",
    #events == 1 and event.kind == "reply" and event.id == job3 and event.ok == false, events)
  local problems = { "option 1, frame 1, row 7: 17 symbols, expected 16", "option 2, frame 1: 15 rows, expected 16" }
  eq("rejected: the event lists the problems", event.lines, problems)
  check("rejected: reply.json was renamed to reply.1.json",
    not fs.isFile(jobFile(job3, "reply.json")) and slurp(jobFile(job3, "reply.1.json")) == bad)
  eq("rejected: result.md lists the row error", slurp(jobFile(job3, "result.md")),
    "Attempt 1: NOT ACCEPTED\n- " .. problems[1] .. "\n- " .. problems[2] .. "\n" .. NOT_ACCEPTED)
  check("rejected: the job keeps waiting", X.waiting() == job3 and readJson(inRoot("status.json")).waiting == job3)
  check("rejected: nothing is held and nothing was shown",
    X.ready(job3) == nil and size(C.candidates(main, "colour")) == 0)

  answer(job3, {
    { label = "plum", frames = { grid(function() return "B" end) } },
    { label = "two tone", frames = { grid(function(x) return x < 8 and "C" or "D" end) } },
  })
  check("rejected: the corrected reply is accepted", accepted(X.poll(), job3, 2))
  check("rejected: both attempts are kept",
    fs.isFile(jobFile(job3, "reply.1.json")) and fs.isFile(jobFile(job3, "reply.2.json"))
      and not fs.isFile(jobFile(job3, "reply.json")))
  eq("rejected: result.md now says attempt 2 was accepted", slurp(jobFile(job3, "result.md")),
    "Attempt 2: ACCEPTED\n2 options" .. ACCEPTED)
  check("rejected: nothing waits after the accepted attempt",
    X.waiting() == nil and readJson(inRoot("status.json")).waiting == false)

  -- Both color options flood the whole canvas: the extension trims them to the shape.
  summary, err = showOptions(main, "colour", job3)
  local trimmed = tonumber((summary or ""):match("(%d+) px outside the shape trimmed"))
  check("color: the summary says how much was trimmed", trimmed ~= nil and trimmed > 0, summary or err)
  options = C.candidates(main, "colour")
  must(options[1] and options[2], "the color options are missing")
  eq("color: option 1 covers exactly the shape", rowsOf(main, options[1], 1), FLAT)
  eq("color: option 2 covers exactly the shape", rowsOf(main, options[2], 1),
    grid(function(x, y) return symbolAt(SHAPE, x, y) == "#" and (x < 8 and "C" or "D") or "." end))
  check("color: the approved shape was not touched", #P.integrity(main, piece(main)) == 0)
  must(adopt(main, "colour", 1))
  eq("color: the option became the draft", rowsOf(main, colorLayer, 1), FLAT)
  ok, nextStep = approve(main, "colour")
  check("color: approved, and detail is next", ok == true and type(nextStep) == "table" and nextStep.id == "detail",
    nextStep)
  eq("color: detail starts from the approved flat colors", rowsOf(main, art, 1), FLAT)
  check("color: the seeded colors are not counted as hand edits", locks(main, "detail") == 0, locks(main, "detail"))
  check("color: the color layer is locked against stray strokes", colorLayer.isEditable == false)
  step, st = stepOf(main, "detail")
  eq("color: detail is pending and active", { step.status, st.active }, { "pending", "detail" })

  -- Detail: a change list, and a full grid that goes outside the shape.
  local job4 = must(ask(main, "detail", { note = "add a highlight", count = 2 }))
  request = readJson(jobFile(job4, "request.json"))
  eq("detail: the request carries the shape and the flat colors as the draft",
    { request.stage, request.shape, request.current, request.locked, request.only, request.reference },
    { "detail", SHAPE, { FLAT }, { false }, false, false })
  local runs = { { 3, 3, "EE" }, { 3, 4, "E" }, { 0, 0, "." } }
  local outside = with(FLAT, { { 15, 0, "C" } })
  answer(job4, {
    { label = "highlight", frames = { { from = "current", runs = runs } } },
    { label = "a spark outside", frames = { spaced(outside) } },
  })
  check("detail: the reply is accepted", accepted(X.poll(), job4, 2))
  summary, err = showOptions(main, "detail", job4)
  eq("detail: nothing is trimmed or locked, and the summary says so", summary or err, "2 options ready.")
  options = C.candidates(main, "detail")
  must(options[1] and options[2], "the detail options are missing")
  local detailed = with(FLAT, runs)
  eq("detail: a change list is applied to the current draft", rowsOf(main, options[1], 1), detailed)
  eq("detail: detail is not clipped to the shape", rowsOf(main, options[2], 1), outside)
  eq("detail: the draft is unchanged while options are on screen", rowsOf(main, art, 1), FLAT)

  -- A touch-up on the option layer before using it counts as a hand edit.
  draw(main, options[1], 1, { { 5, 10, HAND } })
  must(adopt(main, "detail", 1))
  local draft = with(detailed, { { 5, 10, "D" } })
  eq("detail: the touched-up option became the draft", rowsOf(main, art, 1), draft)
  check("detail: the touch-up is locked as the person's", locks(main, "detail") == 1, locks(main, "detail"))

  -- "Only change inside my selection", and "keep".
  step, st = stepOf(main, "detail")
  local unselected = P.request(main, st, step, { onlySelection = true })
  check("only: without a selection the request has no mask", unselected ~= nil and unselected.only == false)
  main.selection:select(Rectangle(0, 0, 8, H))
  local job5 = must(ask(main, "detail", { note = "redo the left half", count = 2, onlySelection = true }))
  main.selection:deselect()
  request = readJson(jobFile(job5, "request.json"))
  eq("only: the request carries the selection, the draft and the lock",
    { request.only, request.current, request.locked }, { LEFT_HALF, { draft }, { with(BLANK, { { 5, 10, "#" } }) } })
  check("only: request.md shows the mask", has(slurp(jobFile(job5, "request.md")), "### Only these pixels may change"))
  answer(job5, {
    { label = "all red", frames = { grid(function() return "C" end) } },
    { label = "as it is", frames = { "keep" } },
  })
  check("only: the reply is accepted", accepted(X.poll(), job5, 2))
  summary, err = showOptions(main, "detail", job5)
  check("only: the summary names the selection and the lock",
    has(summary, "changes limited to your selection") and has(summary, "your 1 locked px kept in each"), summary or err)
  options = C.candidates(main, "detail")
  must(options[1] and options[2], "the detail options are missing")
  local finished = grid(function(x, y)
    if x == 5 and y == 10 then return "D" end
    return x < 8 and "C" or symbolAt(draft, x, y)
  end)
  eq("only: changes land inside the selection only, around the locked pixel", rowsOf(main, options[1], 1), finished)
  eq("keep: a \"keep\" frame is the current draft", rowsOf(main, options[2], 1), draft)
  must(adopt(main, "detail", 1))
  ok, nextStep = approve(main, "detail")
  check("detail: approved", ok == true, nextStep)
  step, st = stepOf(main, "detail")
  eq("detail: the still is finished", { step.status, rowsOf(main, art, 1) }, { "approved", finished })
  eq("detail: every approved step matches its record", #P.integrity(main, st), 0)
  local skipped, whySkip = P.skip(main, st, step)
  check("detail: the detail step cannot be skipped", skipped == nil and type(whySkip) == "string", whySkip)
end)

-- 3. Variation; canceling; a reply that is not JSON; ask.json -------------------------
section("variation", function()
  if not stillApproved(main) then
    print("note: the still was not finished through the files; the next sections use a hand-made one")
    main = quickStill()
  end
  local art = C.layer(main, "art")
  still = rowsOf(main, art, 1)
  local st = piece(main)
  local none, whyNone = P.addVariation(main, st, "  ")
  check("variation: a description is needed", none == nil and type(whyNone) == "string", whyNone)
  local var = must(P.addVariation(main, st, "wearing a tiny hat"))
  varId = var.id
  eq("variation: the new step", { var.id:match("^var%d+$") ~= nil, var.kind, var.status, var.title, var.from, var.tag },
    { true, "variation", "pending", "wearing a tiny hat", "detail", "wearing-a-tiny-hat" })
  eq("variation: its title", S.title(var), "Variation: wearing a tiny hat")
  eq("variation: it owns one new frame and the still keeps its own",
    { #main.frames, C.frames(main, S.step(st, "detail")), C.frames(main, var) }, { 2, { 1 }, { 2 } })
  eq("variation: its frame starts as the approved still", rowsOf(main, art, 2), still)
  check("variation: that copy is not counted as hand edits", locks(main, varId) == 0, locks(main, varId))
  check("variation: it is the active step", piece(main).active == varId)

  -- Cancel.
  local jobA = must(ask(main, varId, { note = "first try" }))
  local request = readJson(jobFile(jobA, "request.json"))
  eq("variation: the request builds on the approved still",
    { request.stage, request.step, request.title, request.frames, request.options, request.shape,
      request.reference, request.current, request.locked },
    { "variation", varId, "wearing a tiny hat", 1, 2, false, still, { still }, { false } })
  local md = slurp(jobFile(jobA, "request.md")) or ""
  check("variation: request.md shows the approved artwork and the description",
    has(md, "### Approved artwork") and has(md, "wearing a tiny hat") and has(md, '"from": "reference"'))
  check("cancel: canceling succeeds", X.cancel() == true)
  eq("cancel: result.md closes the request", slurp(jobFile(jobA, "result.md")),
    "CLOSED: the person canceled this request. Do not answer it.\n")
  check("cancel: nothing is waiting", X.waiting() == nil and readJson(inRoot("status.json")).waiting == false)
  answer(jobA, { { label = "too late", frames = { "keep" } } })
  eq("cancel: a reply to the canceled request is not taken", X.poll(), {})
  check("cancel: that reply stays where it is and nothing is held",
    fs.isFile(jobFile(jobA, "reply.json")) and X.ready(jobA) == nil)
  os.remove(jobFile(jobA, "reply.json"))

  -- A reply that is not JSON gets one more poll before it is judged.
  local jobB = must(ask(main, varId, { note = "second try" }))
  answer(jobB, "I could not draw this, sorry.")
  eq("not-json: an unreadable reply is left alone on the first poll", X.poll(), {})
  check("not-json: it is still there after that poll",
    fs.isFile(jobFile(jobB, "reply.json")) and not fs.isFile(jobFile(jobB, "result.md")))
  local events = X.poll()
  local event = events[1] or {}
  check("not-json: unchanged on the next poll, it is rejected", #events == 1 and event.id == jobB and event.ok == false,
    events)
  eq("not-json: the problem is named", event.lines, { "reply.json is not valid JSON" })
  eq("not-json: result.md says so", slurp(jobFile(jobB, "result.md")),
    "Attempt 1: NOT ACCEPTED\n- reply.json is not valid JSON\n" .. NOT_ACCEPTED)
  check("not-json: the job keeps waiting", X.waiting() == jobB)

  -- Raising a new request closes the one that was waiting.
  local jobC = must(ask(main, varId, { note = "third try" }))
  check("replace: the newer job is the one waiting",
    X.waiting() == jobC and readJson(inRoot("status.json")).waiting == jobC and number(jobC) == number(jobB) + 1, jobC)
  check("replace: the older job is closed", has(slurp(jobFile(jobB, "result.md")), "CLOSED:"),
    slurp(jobFile(jobB, "result.md")))
  X.cancel("the person started over")
  check("cancel: a reason of the caller's is passed on",
    has(slurp(jobFile(jobC, "result.md")), "CLOSED: the person started over"), slurp(jobFile(jobC, "result.md")))

  -- ask.json: the assistant asks for a request; the window raises it for the active step.
  spit(inRoot("ask.json"), '{"note": "give it a tiny hat, try three versions", "options": 3}\n')
  events = X.poll()
  eq("ask: poll hands the ask to the window", events,
    { { kind = "ask", note = "give it a tiny hat, try three versions", options = 3 } })
  check("ask: ask.json was taken", not fs.isFile(inRoot("ask.json")))
  local asked = events[1] or {}
  local jobD = must(ask(main, piece(main).active, { note = asked.note, count = asked.options }))
  X.answerAsk(true, "jobs/" .. jobD .. "/request.md is waiting.")
  eq("ask: ask-result.md names the request", slurp(inRoot("ask-result.md")),
    "OK: jobs/" .. jobD .. "/request.md is waiting.\n")
  request = readJson(jobFile(jobD, "request.json"))
  eq("ask: the request is the one the person would have raised",
    { request.step, request.stage, request.note, request.options },
    { varId, "variation", "give it a tiny hat, try three versions", 3 })

  local hat = { { 6, 0, "AAAA" }, { 5, 1, "AAAAAA" } }
  answer(jobD, {
    { label = "top hat", frames = { { from = "reference", runs = hat } } },
    { label = "a feather", frames = { { from = "current", runs = { { 7, 0, "E" } } } } },
    { label = "as it is", frames = { "keep" } },
  })
  check("ask: the reply is accepted", accepted(X.poll(), jobD, 3))
  varReq, varResult = X.request(jobD), X.ready(jobD)
  local summary, err = showOptions(main, varId, jobD)
  check("variation: three options are on screen", has(summary, "3 options ready"), summary or err)
  local options = C.candidates(main, varId)
  must(options[1] and options[2] and options[3], "the variation options are missing")
  eq("variation: a change list from the reference", rowsOf(main, options[1], 2), with(still, hat))
  eq("variation: a change list from the current draft", rowsOf(main, options[2], 2), with(still, { { 7, 0, "E" } }))
  eq("variation: \"keep\"", rowsOf(main, options[3], 2), still)
  check("variation: the options have no picture on the still's frame", C.read(main, options[1], 1):isEmpty())

  -- Asking while options are on screen is answered with a refusal; options are clamped to 1..4.
  spit(inRoot("ask.json"), '{"note": "and a scarf", "options": 9}')
  events = X.poll()
  eq("ask: options are clamped to 4", events, { { kind = "ask", note = "and a scarf", options = 4 } })
  local refused, why = ask(main, varId, { note = "and a scarf", count = 4 })
  check("ask: no request can be raised while options are on screen", refused == nil and type(why) == "string", why)
  X.answerAsk(false, tostring(why))
  eq("ask: ask-result.md says why not", slurp(inRoot("ask-result.md")), "NOT POSSIBLE: " .. tostring(why) .. "\n")
  check("ask: nothing is waiting after the refusal", X.waiting() == nil)
  spit(inRoot("ask.json"), '{"note": "no count given"}')
  events = X.poll()
  eq("ask: options default to 2", events, { { kind = "ask", note = "no count given", options = 2 } })
  X.answerAsk(false, tostring(why))
end)

-- 4. Options belong to the step they were raised for --------------------------------
section("options belong to one step", function()
  local st = piece(main)
  local art = C.layer(main, "art")

  -- A second variation, described in the same words. The reply drawn for the
  -- first one fits it in every respect but the step it was raised for.
  local other = must(P.addVariation(main, st, "wearing a tiny hat"))
  check("variation: a second one with the same words gets a tag of its own",
    other.tag ~= S.step(st, varId).tag and #other.tag <= 24 and C.tag(main, other.tag) ~= nil, other.tag)
  local onOther, whyOther = P.receive(main, st, other, varReq, varResult)
  check("regression: a reply drawn for one step cannot be shown on another",
    onOther == nil and type(whyOther) == "string", whyOther)
  check("regression: nothing of it reaches that step",
    size(C.candidates(main, other.id)) == 0 and S.step(piece(main), other.id).options == nil
      and difference(rowsOf(main, art, 3), still) == nil)
  local keptStep, whyKept = P.removeStep(main, st, S.step(st, "detail"))
  check("remove: a step of the still cannot be removed", keptStep == nil and type(whyKept) == "string", whyKept)
  local removed, whyRemoved = P.removeStep(main, st, other)
  check("remove: a variation nothing is built on can be removed", removed == true, whyRemoved)
  st = piece(main)
  eq("remove: its frame, its tag and the step are gone, and the first variation's options are not",
    { #main.frames, C.tag(main, other.tag), S.step(st, other.id), st.active, size(C.candidates(main, varId)) },
    { 2, nil, nil, "detail", 3 })

  local tooFew, whyFew = P.addMotion(main, st, "too short", "detail", 1)
  local tooMany, whyMany = P.addMotion(main, st, "too long", "detail", 25)
  local wrongSource, whySource = P.addMotion(main, st, "from the flats", "colour", 4)
  check("motion: 1 frame, 25 frames and a start from the color step are refused",
    tooFew == nil and tooMany == nil and wrongSource == nil and type(whyFew) == "string"
      and type(whyMany) == "string" and type(whySource) == "string", { whyFew, whyMany, whySource })
  local mot = must(P.addMotion(main, st, "bobbing up and down", "detail", 4))
  motId = mot.id
  eq("motion: the new step", { mot.id:match("^mot%d+$") ~= nil, mot.kind, mot.status, mot.title, mot.from, mot.frames },
    { true, "motion", "pending", "bobbing up and down", "detail", 4 })
  eq("motion: it owns four new frames and the other tags keep theirs",
    { #main.frames, C.frames(main, S.step(st, "detail")), C.frames(main, S.step(st, varId)), C.frames(main, mot) },
    { 6, { 1 }, { 2 }, { 3, 4, 5, 6 } })

  -- The variation's options are still on screen; the motion is now the active step.
  local varStep = S.step(st, varId)
  check("regression: the variation still has its options", varStep.options ~= nil and size(C.candidates(main, varId)) == 3)
  eq("regression: the motion has no option layers", size(C.candidates(main, motId)), 0)
  eq("regression: another step's options are hidden while the motion is worked on", visibleOptions(main, varId), {})
  check("regression: another step's option cannot be previewed", not P.select(main, mot, 1))
  local used, why = P.adopt(main, st, mot, 1)
  check("regression: another step's option cannot be used", used == nil and type(why) == "string", why)
  -- Even a step that wrongly believes it has options finds no layer of its own.
  mot.options = { n = 3, labels = { "a", "b", "c" } }
  used, why = P.adopt(main, st, mot, 1)
  check("regression: a step only takes option layers raised for itself", used == nil and type(why) == "string", why)
  check("regression: the same goes for previewing", not P.select(main, mot, 1))
  mot.options = nil
  local shown, whyShown = P.receive(main, st, mot, varReq, varResult)
  check("regression: nor can the variation's reply be shown on the motion",
    shown == nil and type(whyShown) == "string", whyShown)
  local frames = C.frames(main, mot) or {}
  local untouched = #frames == 4
  for _, f in ipairs(frames) do untouched = untouched and difference(rowsOf(main, art, f), still) == nil end
  check("regression: the motion's frames are untouched by all that", untouched)
  check("regression: so are the variation's options",
    size(C.candidates(main, varId)) == 3 and C.delivered(main, varId, 1) ~= nil
      and size(C.candidates(main, motId)) == 0)
end)

-- 5. Motion: timing, a pinned frame, frame counts ------------------------------------
section("motion", function()
  local art = C.layer(main, "art")
  local mot, st = stepOf(main, must(motId, "there is no motion step"))
  local frames = must(C.frames(main, mot))
  local prefilled, eighth = true, true
  for _, f in ipairs(frames) do
    prefilled = prefilled and difference(rowsOf(main, art, f), still) == nil
    eighth = eighth and math.abs(C.duration(main, f) - 0.125) < 0.002
  end
  check("motion: every frame starts as the approved still", prefilled)
  check("motion: those copies are not counted as hand edits", P.lockCount(main, mot) == 0, P.lockCount(main, mot))
  check("timing: a new motion plays at 8 frames a second", eighth, C.duration(main, frames[1]))
  eq("timing: and loops forward", { C.loop(C.tag(main, mot.tag)), P.timing(main, mot) }, { "forward", 8, "forward" })
  local stillSeconds = C.duration(main, 1)

  local ok, why = P.setTiming(main, st, mot, 12, "pingpong")
  check("timing: setting 12 fps, ping-pong succeeds", ok == true, why)
  local twelfth = true
  for _, f in ipairs(frames) do twelfth = twelfth and math.abs(C.duration(main, f) - 1 / 12) < 0.002 end
  check("timing: every frame of the motion lasts a twelfth of a second", twelfth, C.duration(main, frames[1]))
  check("timing: the tag plays ping-pong", C.tag(main, mot.tag).aniDir == AniDir.PING_PONG)
  eq("timing: P.timing reports it", { P.timing(main, mot) }, { 12, "pingpong" })
  mot, st = stepOf(main, motId)
  eq("timing: it is stored with the step", { mot.fps, mot.loop }, { 12, "pingpong" })
  check("timing: the still's frame keeps its own duration", C.duration(main, 1) == stillSeconds)
  local badLoop, whyLoop = P.setTiming(main, st, mot, 12, "sideways")
  check("timing: an unknown loop is refused", badLoop == nil and type(whyLoop) == "string", whyLoop)
  local notMotion, whyNot = P.setTiming(main, st, S.step(st, "detail"), 12, "forward")
  check("timing: only a motion has timing", notMotion == nil and type(whyNot) == "string", whyNot)

  -- The person redraws frame 2 by hand and pins it.
  draw(main, art, frames[2], { { 2, 2, HAND } })
  local second = with(still, { { 2, 2, "D" } })
  mot, st = stepOf(main, motId)
  check("pin: pinning frame 2 succeeds", P.pin(main, st, mot, 2, true) == true)
  mot, st = stepOf(main, motId)
  eq("pin: the pin is stored on the frame, not in the step", { P.isPinned(main, mot, 1), P.isPinned(main, mot, 2), mot.pinned },
    { false, true, nil })
  local pinnedStill, whyPin = P.pin(main, st, S.step(st, "detail"), 1, true)
  check("pin: only a motion's frames can be pinned", pinnedStill == nil and type(whyPin) == "string", whyPin)

  local job = must(ask(main, motId, { note = "bob by one pixel", count = 1 }))
  local request = readJson(jobFile(job, "request.json"))
  eq("motion: the request describes four frames, one of them pinned",
    { request.stage, request.step, request.title, request.frames, request.pinned, request.reference,
      request.current },
    { "motion", motId, "bobbing up and down", 4, { false, true, false, false }, still,
      { still, second, still, still } })
  check("motion: request.md says the pinned frame is to be kept",
    has(slurp(jobFile(job, "request.md")), 'Frame 2 is pinned: reply with "keep" for it.'))
  eq("motion: request.json says how the motion plays", { request.fps, request.loop }, { 12, "pingpong" })
  check("motion: request.md says how the motion plays",
    has(slurp(jobFile(job, "request.md")), "Plays at 12 frames a second, forward and then back again (ping-pong)"),
    slurp(jobFile(job, "request.md")))

  answer(job, { { label = "one frame short", frames = { "keep", "keep", "keep" } } })
  local events = X.poll()
  eq("motion: a reply with the wrong number of frames is rejected", (events[1] or {}).lines,
    { "option 1: 3 frames, expected 4" })

  -- Frame 2 comes back completely redrawn although it is pinned.
  local first, last = { { 0, 0, "........" }, { 8, 15, "BBBB" } }, { { 0, 15, "AAAA" } }
  answer(job, { { label = "a gentle bob", frames = {
    { from = "reference", runs = first },
    grid(function() return "E" end),
    "keep",
    { from = "current", runs = last },
  } } })
  check("motion: the corrected reply is accepted as attempt 2",
    accepted(X.poll(), job, 1) and has(slurp(jobFile(job, "result.md")), "Attempt 2: ACCEPTED"))
  local summary, err = showOptions(main, motId, job)
  check("pin: the summary names the pinned frame and the lock",
    has(summary, "1 option ready") and has(summary, "1 pinned frame kept as it is"), summary or err)
  local option = must(C.candidates(main, motId)[1], "the motion option is missing")
  local expected = { with(still, first), second, still, with(still, last) }
  for i, f in ipairs(frames) do
    eq("motion: frame " .. i .. " of the option" .. (i == 2 and " is the pinned frame, kept whole" or ""),
      rowsOf(main, option, f), expected[i])
  end
  check("regression: the variation's options sit beside the motion's",
    size(C.candidates(main, varId)) == 3 and size(C.candidates(main, motId)) == 1)
  eq("regression: only the motion's option is shown", { visibleOptions(main, varId), visibleOptions(main, motId) },
    { {}, { 1 } })

  must(adopt(main, motId, 1))
  for i, f in ipairs(frames) do
    eq("motion: frame " .. i .. " of the draft", rowsOf(main, art, f), expected[i])
  end
  check("regression: using the motion's option leaves the variation's options alone",
    size(C.candidates(main, varId)) == 3 and C.delivered(main, varId, 1) ~= nil
      and size(C.candidates(main, motId)) == 0)
  eq("motion: the still and the variation's frame are untouched", { rowsOf(main, art, 1), rowsOf(main, art, 2) },
    { still, still })
  local done, nextStep = approve(main, motId)
  check("motion: approved", done == true, nextStep)

  -- Back to the variation: its options are still there to pick from.
  st = piece(main)
  must(P.setActive(main, st, varId))
  eq("variation: going back shows its first option again", { visibleOptions(main, varId), visibleOptions(main, motId) },
    { { 1 }, {} })
  must(adopt(main, varId, 1))
  eq("variation: the picked option became its draft", rowsOf(main, art, 2),
    with(still, { { 6, 0, "AAAA" }, { 5, 1, "AAAAAA" } }))
  done, nextStep = approve(main, varId)
  check("variation: approved", done == true, nextStep)
  eq("variation: every approved step matches its record", #P.integrity(main, piece(main)), 0)
end)

-- 6. Reopen flags what was built on top ----------------------------------------------
section("reopen", function()
  local detail, st = stepOf(main, "detail")
  local twice, whyTwice = P.approve(main, st, detail)
  check("reopen: approving an approved step again is refused", twice == nil and type(whyTwice) == "string", whyTwice)
  local ok, flagged = P.reopen(main, st, detail)
  eq("reopen: reopening the detail flags the variation and the motion", { ok, flagged }, { true, 2 })
  st = piece(main)
  eq("reopen: the flags and the reopened step are stored",
    { S.step(st, "detail").status, st.active, S.step(st, varId).stale, S.step(st, motId).stale,
      S.step(st, "shape").stale, S.step(st, "colour").stale },
    { "draft", "detail", true, true, nil, nil })
  local available, why = S.available(st, S.step(st, varId))
  check("reopen: what builds on a reopened step waits for it", available == false and type(why) == "string", why)
  must(approve(main, "detail"))
  st = piece(main)
  eq("reopen: approving the detail again does not clear the flags by itself",
    { S.step(st, varId).stale, S.step(st, motId).stale }, { true, true })
  must(approve(main, varId))
  must(approve(main, motId))
  st = piece(main)
  eq("reopen: looking at a flagged step and approving it clears its flag",
    { S.step(st, varId).status, S.step(st, varId).stale, S.step(st, motId).status, S.step(st, motId).stale },
    { "approved", nil, "approved", nil })

  ok, flagged = P.reopen(main, st, S.step(st, "shape"))
  eq("reopen: reopening the shape flags everything built on it", { ok, flagged }, { true, 4 })
  check("reopen: the shape layer can be drawn on again", C.layer(main, "shape").isEditable == true)
  for _, id in ipairs({ "shape", "colour", "detail", varId, motId }) do must(approve(main, id)) end
  st = piece(main)
  local clean = true
  for _, s in ipairs(st.steps) do clean = clean and s.status == "approved" and s.stale == nil end
  check("reopen: everything is approved and unflagged again", clean and #P.integrity(main, st) == 0)
  local never, whyNever = P.reopen(main, st, { id = "x", kind = "variation", status = "pending" })
  check("reopen: a step that is not approved cannot be reopened", never == nil and type(whyNever) == "string", whyNever)
end)

-- 7. Integrity and restoring approved work ---------------------------------------------
section("integrity", function()
  local art = C.layer(main, "art")
  local st = piece(main)
  local approved = rowsOf(main, art, 1)
  draw(main, art, 1, { { 9, 9, colour(HEX[5]) } })
  local changed = P.integrity(main, st)
  eq("integrity: a stroke on approved work is noticed, on that step only",
    { #changed, changed[1] and changed[1].id }, { 1, "detail" })
  local ok, why = P.restoreApproved(main, st, S.step(st, "detail"))
  check("integrity: restoring succeeds", ok == true, why)
  eq("integrity: the approved picture is back", { rowsOf(main, art, 1), #P.integrity(main, st) }, { approved, 0 })

  -- The other way out: keep the change and make it the approved version.
  draw(main, art, 2, { { 0, 15, colour(HEX[5]) } })
  changed = P.integrity(main, st)
  eq("integrity: a stroke on the approved variation is noticed", { #changed, changed[1] and changed[1].id },
    { 1, varId })
  ok, why = P.acceptEdits(main, st, S.step(st, varId))
  check("integrity: keeping the change succeeds", ok == true, why)
  st = piece(main)
  eq("integrity: the changed picture is now the approved one",
    { S.step(st, varId).status, #P.integrity(main, st), symbolAt(rowsOf(main, art, 2), 0, 15) }, { "approved", 0, "E" })
  local none, whyNone = P.restoreApproved(main, st, { id = "x", kind = "variation", status = "draft" })
  check("integrity: there is nothing to restore on a step that is not approved",
    none == nil and type(whyNone) == "string", whyNone)
end)

-- 8. Removing steps; a motion that starts from a variation ------------------------------
section("remove", function()
  local art = C.layer(main, "art")
  local st = piece(main)
  local variation = rowsOf(main, art, 2)
  local tip = must(P.addMotion(main, st, "tipping the hat", varId, 2))
  local frames = must(C.frames(main, tip))
  eq("remove: a motion can start from an approved variation",
    { tip.from, #frames, rowsOf(main, art, frames[1]), rowsOf(main, art, frames[2]) },
    { varId, 2, variation, variation })
  local req, whyReq = P.request(main, st, tip, { count = 1 })
  check("remove: its request builds on that variation",
    req ~= nil and difference(req.reference, variation) == nil and req.frames == 2, whyReq)
  local refused, why = P.removeStep(main, st, S.step(st, varId))
  check("remove: a variation with a motion built from it cannot be removed",
    refused == nil and type(why) == "string" and S.step(piece(main), varId) ~= nil, why)
  local total = #main.frames
  local removed, whyRemoved = P.removeStep(main, st, tip)
  check("remove: the motion itself can be removed", removed == true, whyRemoved)
  st = piece(main)
  eq("remove: its frames and tag go with it and the other steps keep theirs",
    { #main.frames, C.tag(main, tip.tag), S.step(st, tip.id), C.frames(main, S.step(st, varId)),
      #(C.frames(main, S.step(st, motId)) or {}), #P.integrity(main, st) },
    { total - 2, nil, nil, { 2 }, 4, 0 })
end)

-- 9. "Use my open artwork" ------------------------------------------------------------
section("import", function()
  local GREEN = "#00ff00"
  local wide = G.palette({ HEX[1], HEX[2], HEX[3], HEX[4], HEX[5], GREEN })
  local artwork = with(box(4, 4, 11, 11, "B"), { { 4, 4, "A" }, { 5, 5, "F" } })

  local spr = newSprite(HEX)
  local drawing = spr.layers[1]
  drawing.name = "My drawing"
  local sketch = spr:newLayer()
  sketch.name = "My sketch"
  paint(spr, drawing, 1, artwork, wide)
  paint(spr, sketch, 1, with(BLANK, { { 0, 0, "D" } }), wide)
  sketch.isVisible = false

  local st, why = P.import(spr, { subject = "a teapot", style = "" })
  must(st, why)
  st = piece(spr)
  eq("import: shape and color are skipped, detail is the active draft",
    { S.step(st, "shape").status, S.step(st, "colour").status, S.step(st, "detail").status, st.active, st.brief.subject },
    { "skipped", "skipped", "draft", "detail", "a teapot" })
  local art = must(C.layer(spr, "art"), "there is no artwork layer")
  eq("import: the visible artwork is on the artwork layer, the hidden sketch is not", rowsOf(spr, art, 1, wide), artwork)
  check("import: the person's own layers are hidden, not deleted",
    drawing.isVisible == false and sketch.isVisible == false
      and difference(rowsOf(spr, drawing, 1, wide), artwork) == nil and not C.read(spr, sketch, 1):isEmpty())
  local inPalette = false
  for _, hex in ipairs(C.palette(spr)) do inPalette = inPalette or hex == GREEN end
  check("import: a color the palette lacked was added to it", inPalette, C.palette(spr))
  check("import: the artwork is where the step starts, not a set of locked pixels", locks(spr, "detail") == 0,
    locks(spr, "detail"))
  local skipped, whySkip = P.skip(spr, st, S.step(st, "detail"))
  check("import: the detail step cannot be skipped", skipped == nil and type(whySkip) == "string", whySkip)

  app.sprite = spr
  app.undo()
  check("import: one undo takes the whole import back",
    S.load(spr) == nil and C.layer(spr, "group") == nil and drawing.isVisible == true, S.load(spr))
  app.redo()
  check("import: redo brings it back", S.load(spr) ~= nil and C.layer(spr, "art") ~= nil)
  art = must(C.layer(spr, "art"), "there is no artwork layer after redo")

  -- A request from imported artwork, answered through a chat window: copy, paste.
  local job = must(ask(spr, "detail", { note = "tidy the edges", count = 1 }))
  local request = readJson(jobFile(job, "request.json"))
  eq("import: the request has no shape, the artwork as the draft and the added color",
    { request.stage, request.shape, request.reference, request.current, request.palette[6] },
    { "detail", false, false, { artwork }, { "F", GREEN } })
  local folder = slashed(X.root()) .. "/jobs/" .. job
  local copied = X.requestText(job)
  check("copy: request.md names the job folder in full", has(slurp(jobFile(job, "request.md")), folder))
  check("copy: the copied request names it from the shared folder down",
    type(copied) == "string" and has(copied, "jobs/" .. job) and not has(copied, folder)
      and has(copied, "# BitBrain request " .. job))

  local short = { artwork[1], artwork[2] }
  local pastedBad = json.encode({ options = { { label = "cut off", frames = { short } } } })
  local ok, lines = X.submitText(job, pastedBad)
  check("paste: a bad pasted reply is refused", ok == nil, ok)
  eq("paste: with the same problem lines as a reply.json", lines, { "option 1, frame 1: 2 rows, expected 16" })
  check("paste: it is kept and judged like a reply.json",
    slurp(jobFile(job, "reply.1.json")) == pastedBad and has(slurp(jobFile(job, "result.md")), "Attempt 1: NOT ACCEPTED")
      and X.waiting() == job)
  local tidy = { { 4, 4, "B" } }
  local pasted = "Here is the drawing:\n\n```json\n"
    .. json.encode({ options = { { label = "tidy", frames = { { from = "current", runs = tidy } } } } })
    .. "\n```\n\nTell me if the corner should stay dark."
  local result
  ok, result = X.submitText(job, pasted)
  check("paste: a reply pasted with a code fence and prose around it is accepted",
    ok == true and type(result) == "table" and #result.options == 1, result)
  check("paste: it is kept as attempt 2 and the job is no longer waiting",
    slurp(jobFile(job, "reply.2.json")) == pasted and has(slurp(jobFile(job, "result.md")), "Attempt 2: ACCEPTED")
      and X.waiting() == nil and readJson(inRoot("status.json")).waiting == false)
  local summary, err = showOptions(spr, "detail", job)
  check("paste: the pasted options can be shown", has(summary, "1 option ready"), summary or err)
  must(adopt(spr, "detail", 1))
  eq("import: the option became the draft", rowsOf(spr, art, 1, wide), with(artwork, tidy))
  local done, nextStep = approve(spr, "detail")
  check("import: the detail can be approved", done == true, nextStep)
  spr:close()

  -- What cannot be imported or started.
  local many = newSprite(HEX)
  app.transaction("Hand edit", function()
    local img = Image(W, H, ColorMode.RGB)
    for i = 0, 62 do img:drawPixel(i % W, i // W, pc.rgba(i * 4, 255 - i * 4, 7, 255)) end
    many:newCel(many.layers[1], 1, img, Point(0, 0))
  end)
  local refused, whyMany = P.import(many, { subject = "confetti" })
  check("import: 63 colors are refused with the numbers in the message",
    refused == nil and has(whyMany, "63") and has(whyMany, "62") and S.load(many) == nil, whyMany)
  app.transaction("Hand edit", function()
    local img = C.read(many, many.layers[1], 1)
    img:drawPixel(62 % W, 62 // W, 0)
    many:newCel(many.layers[1], 1, img, Point(0, 0))
  end)
  local full, whyFull = P.import(many, { subject = "confetti" })
  check("import: 62 colors are accepted", full ~= nil, whyFull)
  if full then
    local req, whyReq = P.request(many, full, S.step(full, "detail"), { count = 1 })
    check("import: and a request can describe all 62 of them", req ~= nil and #req.palette == 62,
      whyReq or (req and #req.palette))
  end
  many:close()

  local blank = newSprite(HEX)
  local nothing, whyNothing = P.import(blank, { subject = "nothing" })
  check("import: an empty canvas is refused", nothing == nil and type(whyNothing) == "string" and S.load(blank) == nil,
    whyNothing)
  blank:close()
  local indexed = newSprite(HEX, ColorMode.INDEXED)
  local notRgb, whyNotRgb = P.import(indexed, { subject = "indexed" })
  local notRgbStart, whyNotRgbStart = P.start(indexed, { subject = "indexed" })
  check("import: a file that is not in RGB color is refused, for importing and for starting",
    notRgb == nil and notRgbStart == nil and type(whyNotRgb) == "string" and type(whyNotRgbStart) == "string",
    { whyNotRgb, whyNotRgbStart })
  indexed:close()
  local big = Sprite(P.MAX_SIDE + 1, 16, ColorMode.RGB)
  local tooBig, whyBig = P.start(big, { subject = "a banner" })
  check("start: a canvas wider than 96 pixels is refused", P.MAX_SIDE == 96 and tooBig == nil and type(whyBig) == "string",
    whyBig)
  big:close()
end)

-- 10. "Test my assistant" ---------------------------------------------------------------
section("practice", function()
  local job, why = X.practice()
  must(job, why)
  check("practice: the job id carries the stage word", job:match("^%d%d%d%d%-practice$") ~= nil, job)
  local request = readJson(jobFile(job, "request.json"))
  eq("practice: the fixed request", { request.stage, request.width, request.height, request.frames, request.options,
    #(request.palette or {}), request.current }, { "practice", 16, 16, 1, 2, 5, { false } })
  check("practice: request.md says it is a practice request", has(slurp(jobFile(job, "request.md")), "practice request"))

  -- The reply is caught half written, then finished: it is judged once, when whole.
  local mug = with(box(4, 5, 10, 12, "B"), { { 11, 7, "A" }, { 12, 8, "A" }, { 11, 9, "A" } })
  local whole = "```json\n" .. json.encode({ options = {
    { label = "plain mug", frames = { mug } },
    { label = "striped mug", frames = { with(mug, { { 4, 8, "DDDDDDD" } }) } },
  } }) .. "\n```\n"
  answer(job, whole:sub(1, 60))
  eq("practice: half a reply is left alone", X.poll(), {})
  check("practice: no verdict yet", fs.isFile(jobFile(job, "reply.json")) and not fs.isFile(jobFile(job, "result.md")))
  answer(job, whole)
  check("practice: the finished reply, code fence and all, is accepted as attempt 1",
    accepted(X.poll(), job, 2) and has(slurp(jobFile(job, "result.md")), "Attempt 1: ACCEPTED"))

  local spr, err = P.showPractice(X.request(job), X.ready(job))
  must(spr, err)
  X.close(job)
  local visible = 0
  for _, layer in ipairs(spr.layers) do
    if layer.isVisible then visible = visible + 1 end
  end
  eq("practice: the drawing opens in a file of its own, one layer per option",
    { spr.width, spr.height, spr.colorMode == ColorMode.RGB, #spr.layers, visible, S.load(spr) },
    { 16, 16, true, 2, 1, nil })
  eq("practice: the first option is the picture that was sent",
    G.rows(C.read(spr, spr.layers[1], 1), G.fromPairs(request.palette)), mug)
  spr:close()
end)

-- 11. The person's own prompt texts -----------------------------------------------------
section("prompts", function()
  local folder, why = X.editPrompts()
  check("prompts: the templates are copied for editing", type(folder) == "string" and fs.isDirectory(folder), why)
  eq("prompts: the template names", Pr.TEMPLATES, { "intro", "stage-shape", "stage-colour", "stage-detail",
    "stage-variation", "stage-motion", "stage-practice", "reply" })
  local copied = true
  for _, name in ipairs(Pr.TEMPLATES) do
    copied = copied and slurp(inRoot("prompts", name .. ".md")) == slurp(fs.joinPath(ext, "prompts", name .. ".md"))
  end
  check("prompts: every built-in template is there, word for word", copied)
  check("prompts: so is a file for standing notes", fs.isFile(inRoot("prompts", "house-style.md")))

  spit(inRoot("prompts", "house-style.md"), "Light comes from the top-left.\n")
  spit(inRoot("prompts", "stage-shape.md"), "Draw a BOLD outline of '{{subject}}'.\n")
  local spr = newSprite(HEX)
  must(P.start(spr, { subject = "a kettle", style = "" }))
  local job = must(ask(spr, "shape", { count = 1 }))
  local md = slurp(jobFile(job, "request.md")) or ""
  check("prompts: standing notes go into the request",
    has(md, "## Standing notes from the person\nLight comes from the top-left."))
  check("prompts: the person's own stage text replaces the built-in one, placeholders filled",
    has(md, "Draw a BOLD outline of 'a kettle'.") and not has(md, "SHAPE only"))
  check("prompts: the untouched templates still apply", has(md, "drafting hand") and has(md, "reply.json"))
  check("prompts: a missing direction and style are handled",
    has(md, "No extra direction from the person for this request: the task above is the brief.")
      and not has(md, "(none)") and not has(md, "- Style:"))
  X.cancel()
  spr:close()
  -- Later requests in this test use the built-in texts again.
  os.remove(inRoot("prompts", "house-style.md"))
  os.remove(inRoot("prompts", "stage-shape.md"))
end)

-- 12. The one file with gated calls stays inside its folders ------------------------------
section("files", function()
  check("files: the shared folder and what is below it are inside",
    F.inside(F.root()) and F.inside(inRoot("jobs", "0001-shape", "reply.json")))
  local parent = fs.filePath(fs.normalizePath(root))
  local outside = fs.joinPath(parent, "bitbrain-e2e-outside.txt")
  check("files: the folder above and a path with '..' in it are outside",
    not F.inside(parent) and not F.inside(outside) and not F.inside(inRoot("jobs", "..", "..", "x.txt")))
  local ok, why = F.write(outside, "x")
  check("files: writing outside the shared folder is refused", ok == nil and type(why) == "string"
    and not fs.isFile(outside), why)
  local inExtension = fs.joinPath(ext, "bitbrain-e2e-should-not-exist.txt")
  ok, why = F.write(inExtension, "x")
  check("files: writing into the extension folder is refused", ok == nil and type(why) == "string"
    and not fs.isFile(inExtension), why)
  if fs.isFile(inExtension) then os.remove(inExtension) end
  if fs.isFile(outside) then os.remove(outside) end
  ok, why = F.write(inRoot("jobs", "..", "..", "bitbrain-e2e-outside.txt"), "x")
  check("files: a path that climbs out with '..' is refused", ok == nil and type(why) == "string", why)
  local text
  text, why = F.read(fs.joinPath(parent, "anything.txt"))
  check("files: reading outside both folders is refused", text == nil and type(why) == "string", why)
  check("files: reading the extension's own texts is allowed",
    has(F.read(fs.joinPath(ext, "prompts", "intro.md")), "drafting hand"))
  ok, why = F.remove(outside)
  local moved, whyMoved = F.move(inRoot("status.json"), outside)
  check("files: removing and moving outside the shared folder are refused",
    ok == nil and moved == nil and type(why) == "string" and type(whyMoved) == "string"
      and fs.isFile(inRoot("status.json")), { why, whyMoved })
  check("files: no call is left in flight", F.busy == false)
  eq("files: the canvas sizes offered", { presets.sizes[1].w, presets.sizes[3].w, #presets.sizes,
    presets.palettes[1].id, #presets.palettes }, { 16, 32, 6, false, 14 })
end)

-- 13. Every fixture through the validator -------------------------------------------------
section("fixtures", function()
  local dir = app.params.fixtures
  if not dir or dir == "" then
    local here = debug.getinfo(1, "S").source:gsub("^@", "")
    dir = fs.joinPath(fs.filePath(here), "fixtures")
  end
  local names = {}
  for _, name in ipairs(fs.isDirectory(dir) and fs.listFiles(dir) or {}) do
    if name:match("%.json$") then names[#names + 1] = name end
  end
  table.sort(names)
  check("fixtures: at least 16 fixtures were found", #names >= 16, #names .. " in " .. tostring(dir))

  local seen = {}
  for _, name in ipairs(names) do
    local fx = G.decode(slurp(fs.joinPath(dir, name)) or "")
    local title = "fixture " .. name:gsub("%.json$", "")
    if check(title .. ": is a fixture", type(fx) == "table" and type(fx.request) == "table"
      and type(fx.expect) == "table" and fx.reply ~= nil) then
      local result, errors
      local reply = fx.reply
      -- A reply given as text goes through the reader first, as a reply.json does.
      if type(reply) == "string" then reply, errors = G.parseReply(reply) end
      if reply then result, errors = G.validate(fx.request, reply) end
      if fx.expect.ok then
        check(title .. ": accepted with " .. tostring(fx.expect.options) .. " option(s)",
          result ~= nil and #result.options == fx.expect.options, result and #result.options or G.errorLines(errors))
        -- Where a fixture pins the labels or the resolved grids, they must match too.
        local labels, frames = {}, {}
        for i, option in ipairs(result and result.options or {}) do labels[i], frames[i] = option.label, option.frames end
        if fx.expect.labels then eq(title .. ": labels", labels, fx.expect.labels) end
        if fx.expect.frames then eq(title .. ": resolved grids", frames, fx.expect.frames) end
      else
        local codes = {}
        for i, e in ipairs(errors or {}) do
          codes[i] = e.code
          seen[e.code] = true
        end
        check(title .. ": rejected", result == nil)
        eq(title .. ": error codes, in order", codes, fx.expect.codes)
        if fx.expect.messages then eq(title .. ": messages", G.errorLines(errors), fx.expect.messages) end
      end
    end
  end
  for _, code in ipairs({ "not-json", "no-options", "bad-option", "frames-count", "bad-frame", "rows-count",
                          "row-length", "bad-symbol", "bad-base", "bad-run" }) do
    check("fixtures: one of them produces " .. code, seen[code] == true)
  end
end)

-- 14. Save, close, start again ---------------------------------------------------------------
section("save and reload", function()
  local art = C.layer(main, "art")
  local st = piece(main)
  local var2 = must(P.addVariation(main, st, "seen from below"))
  local frame = must(C.frames(main, var2))[1]
  draw(main, art, frame, { { 1, 1, HAND } })
  local job = must(ask(main, var2.id, { note = "a lower angle", count = 1 }))
  local sessionBefore, stepsBefore = st.session, #piece(main).steps

  local work = app.params.work
  if not work or work == "" then work = inRoot("e2e-files") end
  fs.makeAllDirectories(work)
  local file = fs.joinPath(work, "piece.aseprite")
  main:saveAs(file)
  main:close()
  main = nil
  check("save: the file was written", fs.isFile(file), file)

  -- Aseprite starts again. All that is left is the file, the folder, and the
  -- preferences the exchange keeps: root, connected, seq, the waiting job, and
  -- each recent request's selection and whether it was answered or closed.
  local function restart(from)
    local kept = { root = from.root, connected = from.connected, seq = from.seq, waiting = from.waiting,
                   only = from.only, done = from.done }
    local again = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
    local X2 = again("exchange")
    X2.setup({ preferences = kept, path = ext }, ext)
    return again, X2, kept
  end

  local _, X2, kept2 = restart(prefs)
  check("restart: the folder is still connected", X2.connected() == true and slashed(X2.root()) == slashed(prefs.root))
  -- The assistant answers the request that was waiting when Aseprite closed.
  answer(job, { { label = "from below", frames = { { from = "current", runs = { { 6, 14, "AAAA" } } } } } })
  local events = X2.poll()
  check("restart: the request that was waiting is still answered", accepted(events, job, 1), events)

  -- And once more, between the accepted reply and the person looking at it.
  local again, X3, kept = restart(kept2)
  local S3, C3, P3 = again("state"), again("canvas"), again("pipeline")
  check("restart: nothing is waiting", X3.waiting() == nil, X3.waiting())
  local result, request = X3.ready(job), X3.request(job)
  check("restart: the accepted options are rebuilt from the job folder",
    result ~= nil and #result.options == 1 and result.options[1].label == "from below", result)
  check("restart: so is the request", request ~= nil and request.id == job and request.step == var2.id, request)

  local spr = must(app.open(file), "the saved file could not be opened")
  app.sprite = spr
  local st3 = must(S3.load(spr), "the reopened file holds no piece")
  local statuses = {}
  for i, s in ipairs(st3.steps) do statuses[i] = s.status end
  eq("reload: the piece is as it was saved",
    { st3.session, st3.brief.subject, #st3.steps, st3.active, statuses[1], statuses[2], statuses[3] },
    { sessionBefore, "a paper lantern", stepsBefore, var2.id, "approved", "approved", "approved" })
  local var3, mot3 = must(S3.step(st3, var2.id)), must(S3.step(st3, motId))
  eq("reload: the waiting step still names its job", { var3.status, var3.job }, { "pending", job })
  eq("reload: approved work still matches its record", #P3.integrity(spr, st3), 0)
  check("reload: the hand edit is still locked", P3.lockCount(spr, var3) == 1, P3.lockCount(spr, var3))
  eq("reload: timing and pin of the motion", { mot3.status, P3.isPinned(spr, mot3, 2), P3.timing(spr, mot3) },
    { "approved", true, 12, "pingpong" })
  local memory = C3.layer(spr, "memory")
  check("reload: the memory layers are still hidden", memory ~= nil and memory.isVisible == false)

  local summary, err = P3.receive(spr, st3, var3, request, result)
  check("reload: the options held across the restart can be shown",
    has(summary, "1 option ready") and has(summary, "your 1 locked px kept in each"), summary or err)
  local option = C3.candidates(spr, var2.id)[1]
  check("reload: the option keeps the hand edit and carries the change",
    option ~= nil and pixel(spr, option, frame, 1, 1) == HAND and pixel(spr, option, frame, 6, 14) == DARK)
  spr:close()

  -- Disconnect.
  X3.disconnect()
  check("disconnect: nothing is connected afterwards", X3.connected() == false and kept.connected == false)
  eq("disconnect: poll does nothing", X3.poll(), {})
  check("disconnect: the folder says nothing is waiting", readJson(inRoot("status.json")).waiting == false)
end)

-- 15. The window, without a window --------------------------------------------------------------
-- bb/ui.lua is a model (UI.model) and actions (UI.act) with a Dialog as a thin
-- skin over them. Batch mode has no window and no timer, so the test presses
-- the buttons through UI.act, plays the timer by calling UI.tick, and reads
-- what the window would show from UI.model. It starts as Aseprite does: a
-- fresh set of modules, and preferences that know nothing yet.
section("window", function()
  local open = {}
  for i, spr in ipairs(app.sprites) do open[i] = spr end
  for _, spr in ipairs(open) do spr:close() end

  local commands = {}
  local function standIn(preferences)
    return {
      preferences = preferences, path = ext,
      newCommand = function(_, command) commands[#commands + 1] = command end,
      newMenuGroup = function() end, newMenuSeparator = function() end,
    }
  end

  local fresh = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI = must(fresh("ui"), "bb/ui.lua did not load")
  local FW, XW, PW = fresh("files"), fresh("exchange"), fresh("pipeline")
  -- The clipboard belongs to the person running the test: it is stood in for.
  local clipboard = ""
  FW.clipGet = function() return clipboard end
  FW.clipSet = function(text)
    clipboard = tostring(text)
    return true
  end
  local windowPrefs = {}
  UI.setup(standIn(windowPrefs), fresh)

  local function menu()
    local entries = {}
    for _, item in ipairs(UI.model().menu) do entries[item.id] = item.text end
    return entries
  end

  -- Every hint, step name and button text seen on the way, to check below that
  -- each fits the rows and the width the window keeps for it.
  local seenTexts = { hints = {}, names = {} }
  local function note(m)
    seenTexts.hints[#seenTexts.hints + 1] = m.hint
    for _, s in ipairs(m.steps) do seenTexts.names[#seenTexts.names + 1] = s.label end
    seenTexts.names[#seenTexts.names + 1] = m.main.text
    if m.second then seenTexts.names[#seenTexts.names + 1] = m.second.text end
    return m
  end

  -- What the two buttons say and do right now.
  local function faces()
    local m = note(UI.model())
    return { m.main.text, m.main.action, m.main.enabled, m.second and m.second.text or false,
             m.second and m.second.action or false }
  end

  local function labels()
    local out = {}
    for i, s in ipairs(note(UI.model()).steps) do out[i] = s.label end
    return out
  end

  local function onStep(spr)
    local st = must(S.load(spr), "the file holds no piece")
    return S.active(st), st
  end

  -- Everything the timer must leave alone: the piece as stored, the layers, the frames.
  local function fingerprint(spr)
    local names = {}
    local function walk(layers)
      for _, layer in ipairs(layers) do
        names[#names + 1] = layer.name
        if layer.isGroup then walk(layer.layers) end
      end
    end
    walk(spr.layers)
    return { spr.properties(S.KEY).state, table.concat(names, "|"), #spr.frames }
  end

  -- Connect ---------------------------------------------------------------------
  local m = UI.model()
  eq("window: it opens on the connect section",
    { m.mode, m.main.text, m.main.action, #m.menu, m.waiting, m.ready, fs.fileName(m.folder) },
    { "connect", "Connect folder", "connect", 0, false, false, "BitBrain" })
  eq("window: the timer does nothing before a folder is connected", UI.tick(), {})
  local ok, said = UI.act("ask", { note = "too early" })
  check("window: nothing can be asked before connecting", ok == nil and type(said) == "string", said)
  ok, said = UI.act("connect", { folder = "relative/folder" })
  check("window: a folder that is not a whole path is refused, and stays in the field",
    ok == nil and has(said, "whole path") and UI.model().folder == "relative/folder" and UI.model().status == said, said)
  check("window: an action it does not have is refused", UI.act("fly") == nil)
  ok, said = UI.act("connect", { folder = root })
  check("window: connecting succeeds", ok == true and has(said, "Connected") and XW.connected() == true, said)
  check("window: the connection is remembered", windowPrefs.connected == true and type(windowPrefs.root) == "string")
  m = UI.model()
  eq("window: with no file open it offers a new piece, and no import",
    { m.mode, app.sprite, m.main.text, m.main.action, m.second and m.second.action, m.second and m.second.enabled },
    { "start", nil, "New piece", "new", "import", false })
  local entries = menu()
  check("window: More... offers the prompts, the practice request and help before any piece exists",
    entries.editPrompts and entries.practice and entries.help and not entries.export and not entries.skip, entries)

  -- New piece -------------------------------------------------------------------
  ok, said = UI.act("new", { subject = "  ", w = W, h = H })
  check("window: a new piece needs a subject", ok == nil and has(said, "what it is"), said)
  ok, said = UI.act("new", { subject = "a paper lantern", w = 200, h = H })
  check("window: and a size within the limits", ok == nil and has(said, "between 8 and 96") and app.sprite == nil, said)
  ok, said = UI.act("new", { subject = "a paper lantern", style = "chunky", w = W, h = H, palette = "DB16" })
  must(ok, said)
  local piece1 = must(app.sprite, "no file was made for the new piece")
  eq("window: the new file", { piece1.width, piece1.height, piece1.colorMode == ColorMode.RGB, #piece1.palettes[1] },
    { W, H, true, 16 })
  m = UI.model()
  eq("window: the work section, on the first step", { m.mode, m.active, m.gallery, m.motion }, { "work", "shape", false, false })
  eq("window: the steps and where the person is", labels(), { "Shape - now", "Color - to do", "Detail - to do" })
  eq("window: an empty step offers to ask", faces(), { "Ask for options", "ask", true, false, false })
  entries = menu()
  check("window: More... offers what applies to an empty first step and nothing else",
    entries.skip and entries.onlySelection and entries.onion and entries.export and entries.sheet
      and not entries.reopen and not entries.addVariation and not entries.remove and not entries.locks
      and not entries.pin and not entries.copyRequest and not entries.pasteReply, entries)
  local hint, status = UI.status()
  check("window: the hint names the layer to draw on", has(hint, "1 Shape") and status == m.status, hint)

  -- Ask, a wrong reply, a good reply, show, select, use, approve ------------------
  ok, said = UI.act("ask", { note = "round and squat", count = 3 })
  must(ok, said)
  m = UI.model()
  local job = m.waiting
  check("window: asking raises a request for the step", type(job) == "string" and job:match("^%d%d%d%d%-shape$") ~= nil, job)
  eq("window: while it waits the main button is off and the second cancels", faces(),
    { "Waiting for your assistant", false, false, "Cancel request", "cancel" })
  local request = readJson(jobFile(job, "request.json"))
  eq("window: the request carries the direction and the count",
    { request.note, request.options, request.step, request.subject, request.style },
    { "round and squat", 3, "shape", "a paper lantern", "chunky" })
  eq("window: the step in the file names its request", (onStep(piece1)).job, job)
  eq("window: status.json names the waiting request", readJson(inRoot("status.json")).waiting, job)
  check("window: More... offers copy and paste while a request waits", menu().copyRequest and menu().pasteReply)
  eq("window: the timer finds nothing yet", UI.tick(), {})

  answer(job, { { label = "cut off", frames = { { "####" } } } })
  local events = UI.tick()
  check("window: a reply with a mistake is sent back", #events == 1 and events[1].kind == "reply" and events[1].ok == false,
    events)
  m = UI.model()
  check("window: the person only hears that it was sent back, and the request keeps waiting",
    m.waiting == job and m.main.enabled == false and has(m.status, "mistakes")
      and has(slurp(jobFile(job, "result.md")), "Attempt 1: NOT ACCEPTED") and fs.isFile(jobFile(job, "reply.1.json")),
    m.status)

  local takes = {
    { label = "take 1", frames = { box(1, 2, 11, 12, "#") } },
    { label = "take 2", frames = { box(2, 2, 11, 12, "#") } },
    { label = "take 3", frames = { box(3, 2, 11, 12, "#") } },
  }
  answer(job, takes)
  local before = fingerprint(piece1)
  events = UI.tick()
  check("window: a good reply is accepted by the timer", accepted(events, job, 3), events)
  m = UI.model()
  eq("window: the main button offers to show the options", faces(),
    { "Show options (3)", "show", true, "Discard options", "discard" })
  eq("window: three options are held and nothing waits", { m.ready, m.waiting }, { 3, false })
  check("window: the status line says they arrived", has(m.status, "3 options arrived"), m.status)
  eq("window: the timer changed nothing in the file", fingerprint(piece1), before)
  eq("window: no option layer exists before the person asks to see them", size((C.candidates(piece1, "shape"))), 0)

  ok, said = UI.act("show")
  check("window: Show options puts them on the canvas", ok == true and has(said, "3 options ready"), said)
  m = UI.model()
  eq("window: the gallery", m.gallery, { n = 3, labels = { "take 1", "take 2", "take 3" }, selected = 1 })
  eq("window: with options on screen: use one or discard them", faces(),
    { "Use this one", "use", true, "Discard options", "discard" })
  eq("window: the step list says so", labels()[1], "Shape - pick an option")
  eq("window: option 1 is the one shown", visibleOptions(piece1, "shape"), { 1 })

  ok, said = UI.act("select", { k = 2 })
  check("window: clicking option 2 previews it", ok == true and has(said, "Option 2 of 3: take 2"), said)
  eq("window: the gallery and the canvas follow", { UI.model().gallery.selected, visibleOptions(piece1, "shape") }, { 2, { 2 } })
  check("window: an option that is not there cannot be previewed", UI.act("select", { k = 9 }) == nil)
  UI.press("next")
  local third = UI.model().gallery.selected
  UI.press("next")
  local wrapped = UI.model().gallery.selected
  UI.press("prev")
  eq("window: the next and previous commands step through the options and wrap",
    { third, wrapped, UI.model().gallery.selected }, { 3, 1, 3 })
  must(UI.act("select", { k = 2 }))

  -- The assistant may not raise a request while options are on screen.
  spit(inRoot("ask.json"), '{"note": "again", "options": 2}')
  events = UI.tick()
  check("window: ask.json while options are on screen is refused",
    #events == 1 and events[1].kind == "ask"
      and has(slurp(inRoot("ask-result.md")), "NOT POSSIBLE: options are on screen in Aseprite")
      and UI.model().waiting == false and not fs.isFile(inRoot("ask.json")), slurp(inRoot("ask-result.md")))

  app.undo()
  eq("window: undoing Show options brings the button back", { faces()[1], UI.model().gallery }, { "Show options (3)", false })
  must(UI.act("show"))
  must(UI.act("select", { k = 2 }))

  ok, said = UI.act("use")
  check("window: Use this one succeeds", ok == true, said)
  eq("window: the pick is a draft to approve or revise", faces(),
    { "Approve and go on", "approve", true, "Ask for changes", "ask" })
  local shapeLayer = must(C.layer(piece1, "shape"), "there is no shape layer")
  eq("window: option 2 is on the working layer and the option layers are gone",
    { maskOf(piece1, shapeLayer, 1), size((C.candidates(piece1, "shape"))), UI.model().gallery, (onStep(piece1)).status },
    { takes[2].frames[1], 0, false, "draft" })

  -- A stroke by hand is a lock: the menu shows it and the next request carries it.
  draw(piece1, shapeLayer, 1, { { 0, 0, DARK } })
  local SHAPE_W = with(takes[2].frames[1], { { 0, 0, "#" } })
  entries = menu()
  check("window: More... offers to show and to unlock the hand-drawn pixel",
    entries.locks == "Show my locked pixels" and entries.unlock ~= nil, entries)
  ok, said = UI.act("locks")
  check("window: the locked pixels can be tinted", ok == true and menu().locks == "Hide my locked pixels", said)
  ok = UI.act("locks")
  check("window: and the tint taken away again", ok == true and menu().locks == "Show my locked pixels"
    and C.layer(piece1, "lockview") == nil)
  must(UI.act("ask", { note = "rounder", count = 1 }))
  request = readJson(jobFile(UI.model().waiting, "request.json"))
  eq("window: Ask for changes sends the draft and the lock",
    { request.current[1], request.locked[1] and symbolAt(request.locked[1], 0, 0), request.options }, { SHAPE_W, "#", 1 })

  -- Cancel ----------------------------------------------------------------------
  local cancelled = UI.model().waiting
  ok, said = UI.act("cancel")
  check("window: Cancel request closes it", ok == true and UI.model().waiting == false, said)
  eq("window: the draft's buttons are back", faces(), { "Approve and go on", "approve", true, "Ask for changes", "ask" })
  check("window: the assistant is told not to answer",
    has(slurp(jobFile(cancelled, "result.md")), "CLOSED: the person canceled this request")
      and readJson(inRoot("status.json")).waiting == false, slurp(jobFile(cancelled, "result.md")))
  check("window: with nothing waiting or shown, cancel, show, discard and use are refused",
    UI.act("cancel") == nil and UI.act("show") == nil and UI.act("discard") == nil and UI.act("use") == nil)

  ok, said = UI.act("approve")
  check("window: Approve and go on", ok == true and has(said, "Approved: Shape. Next: Color."), said)
  eq("window: the next step is in front", { UI.model().active, labels()[1], labels()[2] },
    { "colour", "Shape - approved", "Color - now" })
  must(UI.act("step", { id = "shape" }))
  m = UI.model()
  check("window: an approved step is protected: the button goes on to the next step, Reopen in the menu",
    m.active == "shape" and m.main.text == "Go to Color" and m.main.action == "step" and m.main.args.id == "colour"
      and m.second == false and has(m.hint, "Approved and protected")
      and menu().reopen ~= nil and menu().skip == nil and menu().onlySelection == nil, m.hint)
  check("window: a step that does not exist cannot be gone to", UI.act("step", { id = "nowhere" }) == nil)
  must(UI.act("step", { id = "colour" }))

  -- Discard: unseen, and on screen --------------------------------------------------
  local FLOOD = grid(function() return "C" end)
  local floods = { { label = "red", frames = { FLOOD } }, { label = "also red", frames = { FLOOD } } }
  must(UI.act("ask", { note = "warm", count = 2 }))
  answer(UI.model().waiting, floods)
  UI.tick()
  eq("window: a second exchange is held", faces()[1], "Show options (2)")
  spit(inRoot("ask.json"), '{"note": "more"}')
  UI.tick()
  check("window: ask.json while options are held unseen is refused",
    has(slurp(inRoot("ask-result.md")), "NOT POSSIBLE: options are waiting to be shown in Aseprite")
      and UI.model().waiting == false, slurp(inRoot("ask-result.md")))
  ok, said = UI.act("discard")
  check("window: held options can be discarded unseen", ok == true and UI.model().ready == false, said)
  eq("window: then the step offers to ask again and names no request", { faces()[1], (onStep(piece1)).job },
    { "Ask for options", nil })

  must(UI.act("ask", { note = "warm", count = 2 }))
  answer(UI.model().waiting, floods)
  UI.tick()
  must(UI.act("show"))
  eq("window: options on screen", UI.model().gallery and UI.model().gallery.n, 2)
  ok, said = UI.act("discard")
  check("window: Discard options takes them off the canvas",
    ok == true and UI.model().gallery == false and size((C.candidates(piece1, "colour"))) == 0
      and C.read(piece1, C.layer(piece1, "colour"), 1):isEmpty() and faces()[1] == "Ask for options", said)

  -- ask.json accepted -----------------------------------------------------------------
  spit(inRoot("ask.json"), '{"note": "warm reds and a cream body", "options": 9}')
  before = fingerprint(piece1)
  events = UI.tick()
  check("window: ask.json is taken, with the count brought within 1 to 4",
    #events == 1 and events[1].kind == "ask" and events[1].options == 4 and not fs.isFile(inRoot("ask.json")), events)
  m = UI.model()
  job = m.waiting
  check("window: a request is raised for the step on screen",
    type(job) == "string" and job:match("%-colour$") ~= nil and m.main.enabled == false, job)
  eq("window: the assistant is told which request waits", slurp(inRoot("ask-result.md")),
    "OK: jobs/" .. tostring(job) .. "/request.md is waiting.\n")
  request = readJson(jobFile(job, "request.json"))
  eq("window: it is built as if the person had typed the note",
    { request.note, request.options, request.stage, request.shape }, { "warm reds and a cream body", 4, "colour", SHAPE_W })
  check("window: the status line tells the person", has(m.status, "Your assistant raised a request for 'Color'"), m.status)
  eq("window: raising it from the timer changed nothing in the file", fingerprint(piece1), before)
  local pal = G.fromPairs(request.palette)
  local four = {}
  for k = 1, 4 do four[k] = { label = "flood " .. k, frames = { FLOOD } } end
  answer(job, four)
  UI.tick()
  eq("window: its reply is held like any other", faces()[1], "Show options (4)")
  ok, said = UI.act("show")
  check("window: shown, the options are trimmed to the approved shape",
    ok == true and has(said, "4 options ready") and has(said, "outside the shape trimmed"), said)
  ok, said = UI.act("use", { k = 3 })
  check("window: an option can be used by number", ok == true and faces()[1] == "Approve and go on", said)
  local FLAT_W = grid(function(x, y) return symbolAt(SHAPE_W, x, y) == "#" and "C" or "." end)
  eq("window: the color covers exactly the shape", rowsOf(piece1, C.layer(piece1, "colour"), 1, pal), FLAT_W)
  ok, said = UI.act("approve")
  check("window: color approved, on to detail", ok == true and UI.model().active == "detail", said)
  check("window: detail starts from the flat colors, which is no draft of its own, and cannot be skipped",
    faces()[1] == "Ask for options" and menu().skip == nil and UI.act("skip") == nil, faces())

  -- Copy the request, paste the reply ---------------------------------------------------
  check("window: with nothing waiting there is nothing to copy or paste",
    UI.act("copyRequest") == nil and UI.act("pasteReply", { text = "{}" }) == nil)
  must(UI.act("ask", { note = "shade it", count = 1 }))
  job = UI.model().waiting
  ok, said = UI.act("copyRequest")
  check("window: Copy request puts the request on the clipboard, without the person's folder names",
    ok == true and has(clipboard, "# BitBrain request " .. job) and has(clipboard, "jobs/" .. job)
      and not has(clipboard, slashed(XW.root())), said)
  ok, said = UI.act("pasteReply", { text = "Sure, here you go" })
  check("window: pasted text with no JSON in it is not judged at all",
    ok == nil and has(said, "not a reply") and not fs.isFile(jobFile(job, "reply.1.json")), said)
  ok, said = UI.act("pasteReply", { text = 'Here: {"options": [{"label": "x", "frames": [["AB"]]}]}' })
  check("window: a pasted reply with a mistake is refused with the reason",
    ok == nil and has(said, "not accepted") and has(said, "option 1, frame 1: 1 row, expected 16"), said)
  check("window: it is judged like a reply.json and the request keeps waiting",
    has(slurp(jobFile(job, "result.md")), "Attempt 1: NOT ACCEPTED") and UI.model().waiting == job)
  check("window: a note to send back is on the clipboard",
    has(clipboard, "Your reply was not accepted:\n- option 1, frame 1: 1 row, expected 16")
      and has(clipboard, "Send the corrected JSON."), clipboard)
  local SHADED = with(FLAT_W, { { 3, 3, "DD" } })
  local shaded = json.encode({ options = { { label = "shaded", frames = { SHADED } } } })
  ok, said = UI.act("pasteReply", { text = "Here you are:\n```json\n" .. shaded .. "\n```\nAnything else?" })
  check("window: a good reply pasted with a code fence and prose is accepted",
    ok == true and has(said, "1 option arrived") and UI.model().waiting == false, said)
  eq("window: and held", faces()[1], "Show options (1)")
  must(UI.act("discard"))
  must(UI.act("ask", { note = "shade it", count = 1 }))
  clipboard = shaded
  ok, said = UI.act("pasteReply")
  check("window: without text, Paste reply reads the clipboard", ok == true and faces()[1] == "Show options (1)", said)

  -- Aseprite starts again between the reply and the person looking at it.
  UI.testHooks.restart()
  eq("window: after a restart the held reply is found again", faces()[1], "Show options (1)")
  local second = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI2 = second("ui")
  UI2.setup(standIn(windowPrefs), second)
  m = UI2.model()
  eq("window: a freshly loaded extension is still connected and finds it too", { m.mode, m.main.text, m.ready },
    { "work", "Show options (1)", 1 })
  ok, said = UI.act("show")
  check("window: it can be shown after the restart", ok == true and has(said, "1 option ready"), said)
  must(UI.act("use"))
  ok, said = UI.act("approve")
  check("window: with the still approved, the status line points at what comes next",
    ok == true and has(said, "Add a variation or a motion"), said)
  entries = menu()
  check("window: More... now offers variations and motions", entries.addVariation and entries.addMotion and entries.reopen,
    entries)
  local art = must(C.layer(piece1, "art"), "there is no artwork layer")
  eq("window: the approved still", rowsOf(piece1, art, 1, pal), SHADED)

  -- Practice ----------------------------------------------------------------------------
  ok, said = UI.act("practice")
  m = UI.model()
  job = m.waiting
  check("window: Test my assistant raises the practice request",
    ok == true and type(job) == "string" and job:match("%-practice$") ~= nil, said)
  check("window: it waits like any request, and the hint says what it is",
    m.main.enabled == false and m.second and m.second.action == "cancel" and has(m.hint, "practice request"), m.hint)
  answer(job, { { label = "plain mug", frames = { box(4, 5, 10, 12, "B") } },
                { label = "tall mug", frames = { box(5, 3, 10, 12, "B") } } })
  events = UI.tick()
  m = UI.model()
  check("window: its reply is held, not opened by the timer",
    accepted(events, job, 2) and m.main.text == "Show options (2)" and m.ready == 2 and app.sprite == piece1
      and has(m.status, "practice request"), m.status)
  ok, said = UI.act("show")
  local practiceFile = app.sprite
  check("window: Show options opens the practice drawing in a file of its own",
    ok == true and practiceFile ~= piece1 and practiceFile.width == 16 and #practiceFile.layers == 2
      and S.load(practiceFile) == nil, said)
  m = UI.model()
  eq("window: that file holds no piece, so the start section shows, with import on offer",
    { m.mode, m.main.text, m.second and m.second.action, m.second and m.second.enabled },
    { "start", "New piece", "import", true })
  spit(inRoot("ask.json"), '{"note": "anything"}')
  UI.tick()
  check("window: ask.json with no piece in front is refused",
    has(slurp(inRoot("ask-result.md")), "NOT POSSIBLE: no piece is open in Aseprite") and UI.model().waiting == false,
    slurp(inRoot("ask-result.md")))
  practiceFile:close()
  app.sprite = piece1
  eq("window: back on the piece", { UI.model().mode, UI.model().active }, { "work", "detail" })

  -- Variation -----------------------------------------------------------------------------
  check("window: a variation needs a description", UI.act("addVariation", { text = " " }) == nil)
  ok, said = UI.act("addVariation", { text = "with a red tassel" })
  check("window: Add a variation", ok == true, said)
  eq("window: it is a step of its own on a frame of its own",
    { UI.model().active, labels()[4], #piece1.frames, faces()[1], menu().remove ~= nil },
    { "var1", "Variation: with a red tassel - now", 2, "Ask for options", true })
  must(UI.act("ask", { note = "", count = 1 }))
  job = UI.model().waiting
  request = readJson(jobFile(job, "request.json"))
  eq("window: its request carries the approved still and the description",
    { request.stage, request.title, request.reference }, { "variation", "with a red tassel", SHADED })
  answer(job, { { label = "tassel", frames = { { from = "reference", runs = { { 6, 14, "CC" } } } } } })
  UI.tick()
  must(UI.act("show"))
  must(UI.act("use"))
  local TASSEL = with(SHADED, { { 6, 14, "CC" } })
  eq("window: the variation is the still with the change", rowsOf(piece1, art, 2, pal), TASSEL)
  ok, said = UI.act("approve")
  check("window: the variation is approved", ok == true, said)

  -- Motion and timing -----------------------------------------------------------------------
  check("window: a motion needs a sensible number of frames", UI.act("addMotion", { text = "sway", frames = 99 }) == nil)
  ok, said = UI.act("addMotion", { text = "swaying in the wind", from = "var1", frames = 3 })
  m = UI.model()
  check("window: Add a motion", ok == true and has(said, "3 frames"), said)
  eq("window: three frames from the variation, at the default speed",
    { m.active, #piece1.frames, m.motion, (onStep(piece1)).from }, { "mot2", 5, { fps = 8, loop = "forward" }, "var1" })
  ok, said = UI.act("timing", { fps = 12, loop = "pingpong" })
  m = UI.model()
  check("window: speed and loop apply at once",
    ok == true and m.motion.fps == 12 and m.motion.loop == "pingpong" and math.abs(piece1.frames[3].duration - 1 / 12) < 0.002,
    said)
  check("window: a loop that does not exist is refused", UI.act("timing", { fps = 12, loop = "sideways" }) == nil)
  app.frame = piece1.frames[4]
  eq("window: More... offers to pin the frame in front", menu().pin, "Pin this frame")
  ok, said = UI.act("pin")
  check("window: Pin this frame", ok == true and has(said, "Frame 2 is pinned") and menu().pin == "Unpin this frame", said)
  must(UI.act("ask", { note = "a gentle sway", count = 1 }))
  job = UI.model().waiting
  request = readJson(jobFile(job, "request.json"))
  eq("window: the motion's request", { request.stage, request.frames, request.pinned, request.title },
    { "motion", 3, { false, true, false }, "swaying in the wind" })
  must(UI.act("step", { id = "var1" }))
  m = UI.model()
  check("window: on another step the hint says what that step is and where the assistant is working",
    has(m.hint, "Approved and protected") and has(m.hint, "working on another step")
      and labels()[5] == "Motion: swaying in the... - asked"
      and m.main.text ~= "Waiting for your assistant" and m.waiting == job, { m.hint, labels() })
  must(UI.act("step", { id = "mot2" }))
  eq("window: back on the motion it waits", faces()[1], "Waiting for your assistant")
  answer(job, { { label = "sway", frames = {
    { from = "reference", runs = { { 0, 15, "C" } } }, "keep", { from = "current", runs = { { 15, 15, "C" } } },
  } } })
  UI.tick()
  ok, said = UI.act("show")
  check("window: the motion's options are shown with the pinned frame kept",
    ok == true and has(said, "1 option ready") and has(said, "1 pinned frame kept as it is"), said)
  must(UI.act("use"))
  eq("window: the three frames", { rowsOf(piece1, art, 3, pal), rowsOf(piece1, art, 4, pal), rowsOf(piece1, art, 5, pal) },
    { with(TASSEL, { { 0, 15, "C" } }), TASSEL, with(TASSEL, { { 15, 15, "C" } }) })
  ok, said = UI.act("approve")
  check("window: the motion is approved", ok == true, said)
  ok, said = UI.act("addMotion", { text = "blink" })
  check("window: a motion defaults to four frames from the still",
    ok == true and #piece1.frames == 9 and (onStep(piece1)).from == "detail", said)
  must(UI.act("ask", { note = "blink once", count = 1 }))
  job = UI.model().waiting
  ok, said = UI.act("remove")
  check("window: Remove this step takes the step, its frames and its request away",
    ok == true and #piece1.frames == 5 and #UI.model().steps == 5 and UI.model().waiting == false
      and has(slurp(jobFile(job, "result.md")), "CLOSED: the person removed this step"), said)
  must(UI.act("step", { id = "var1" }))
  ok, said = UI.act("remove")
  check("window: a step that something is built on cannot be removed", ok == nil and has(said, "first"), said)

  -- Reopen ------------------------------------------------------------------------------------
  must(UI.act("step", { id = "shape" }))
  ok, said = UI.act("reopen")
  check("window: Reopen this step says what may need a second look",
    ok == true and has(said, "4 later steps may need a second look"), said)
  eq("window: the steps built on it are flagged",
    labels(), { "Shape - now", "Color - check again", "Detail - check again",
                "Variation: with a... - check again", "Motion: swaying i... - check again" })
  check("window: a step that is not approved cannot be reopened", UI.act("reopen") == nil)
  must(UI.act("step", { id = "colour" }))
  m = UI.model()
  check("window: while the shape is open again the color waits for it", m.main.enabled == false and has(m.hint, "shape first"),
    m.hint)
  must(UI.act("step", { id = "shape" }))
  must(UI.act("approve"))
  must(UI.act("step", { id = "colour" }))
  m = UI.model()
  check("window: a flagged step asks to be checked and approved again",
    m.main.text == "Approve and go on" and m.main.enabled == true and has(m.hint, "An earlier step was reopened"), m.hint)
  ok, said = UI.act("approve")
  check("window: approving it again clears the flag", ok == true and labels()[2] == "Color - approved", said)

  -- A request waiting in another file ------------------------------------------------------------
  must(UI.act("step", { id = "mot2" }))
  must(UI.act("reopen"))
  must(UI.act("ask", { note = "slower", count = 1 }))
  local elsewhere = UI.model().waiting
  ok, said = UI.act("new", { subject = "a kettle", w = W, h = H })
  local piece2 = app.sprite
  m = UI.model()
  check("window: a second piece in a second file", ok == true and piece2 ~= piece1 and m.mode == "work" and m.active == "shape",
    said)
  check("window: the hint says the assistant is busy with another file, and asking stays possible",
    has(m.hint, "a request from another file. Asking here replaces that request.") and m.main.text == "Ask for options"
      and m.main.enabled and m.waiting == elsewhere, m.hint)
  answer(elsewhere, { { label = "slow", frames = { "keep", "keep", "keep" } } })
  UI.tick()
  m = UI.model()
  check("window: a reply for another file is announced but not offered here",
    has(m.status, "another file") and m.main.text == "Ask for options" and m.ready == false, m.status)
  app.sprite = piece1
  eq("window: in its own file it is offered", faces()[1], "Show options (1)")
  must(UI.act("discard"))
  app.sprite = piece2

  -- Skip ------------------------------------------------------------------------------------------
  ok, said = UI.act("skip")
  check("window: Skip this step", ok == true and has(said, "Next: Color"), said)
  must(UI.act("skip"))
  eq("window: shape and color skipped, detail in front", { UI.model().active, labels()[1], labels()[2] },
    { "detail", "Shape - skipped", "Color - skipped" })
  check("window: detail cannot be skipped", UI.act("skip") == nil)
  must(UI.act("step", { id = "shape" }))
  m = UI.model()
  check("window: a skipped step goes on to the next and says how to come back",
    m.main.text == "Go to Detail" and m.main.args.id == "detail" and has(m.hint, "Skipped") and menu().reopen ~= nil,
    { m.hint, m.main })
  ok, said = UI.act("reopen")
  check("window: a skipped step can be reopened", ok == true and labels()[1] == "Shape - now" and faces()[1] == "Ask for options",
    said)
  must(UI.act("step", { id = "detail" }))
  m = UI.model()
  check("window: and the later steps wait for it again", m.main.enabled == false and has(m.hint, "shape first"), m.hint)
  must(UI.act("step", { id = "shape" }))
  must(UI.act("ask", { note = "a kettle", count = 1 }))
  job = UI.model().waiting
  ok, said = UI.act("skip")
  check("window: skipping a step closes its request",
    ok == true and UI.model().waiting == false and has(slurp(jobFile(job, "result.md")), "CLOSED: the person skipped this step"),
    said)

  -- Use my open artwork --------------------------------------------------------------------------
  local own = Sprite(12, 12, ColorMode.RGB)
  app.sprite = own
  app.transaction("Hand edit", function()
    local img = Image(12, 12, ColorMode.RGB)
    for x = 2, 9 do img:drawPixel(x, 5, pc.rgba(200, 40, 40, 255)) end
    own:newCel(own.layers[1], 1, img, Point(0, 0))
  end)
  eq("window: with a file of the person's own in front, import is on offer",
    { UI.model().mode, UI.model().second and UI.model().second.enabled }, { "start", true })
  check("window: Use my open artwork needs a subject", UI.act("import", {}) == nil and S.load(own) == nil)
  ok, said = UI.act("import", { subject = "a red line", style = "" })
  m = UI.model()
  check("window: Use my open artwork", ok == true and m.mode == "work" and m.active == "detail", said)
  eq("window: the artwork is the detail draft", { faces()[1], faces()[4], labels()[1], labels()[2] },
    { "Approve and go on", "Ask for changes", "Shape - skipped", "Color - skipped" })
  check("window: a file that already holds a piece cannot be imported again", UI.act("import", { subject = "again" }) == nil)

  local indexed = Sprite(12, 12, ColorMode.INDEXED)
  app.sprite = indexed
  app.transaction("Hand edit", function()
    local img = Image(12, 12, ColorMode.INDEXED)
    for x = 2, 9 do img:drawPixel(x, 5, 3) end
    indexed:newCel(indexed.layers[1], 1, img, Point(0, 0))
  end)
  ok, said = UI.act("import", { subject = "a line" })
  check("window: a file that is not in RGB color is not converted without a yes",
    ok == nil and indexed.colorMode == ColorMode.INDEXED and has(said, "RGB"), said)
  ok, said = UI.act("import", { subject = "a line", convert = true })
  check("window: with a yes it is converted and imported",
    ok == true and indexed.colorMode == ColorMode.RGB and UI.model().mode == "work", said)
  local poster = Sprite(200, 100, ColorMode.INDEXED)
  app.sprite = poster
  ok, said = UI.act("import", { subject = "a poster", convert = true })
  check("window: a file that is too large is refused before anything is converted",
    ok == nil and poster.colorMode == ColorMode.INDEXED and has(said, "96"), said)
  poster:close()
  indexed:close()
  own:close()

  -- A piece whose file is switched out of RGB color is left alone until it is switched back.
  must(UI.act("new", { subject = "a scrap", w = 8, h = 8 }))
  local scrap = app.sprite
  app.command.ChangePixelFormat { format = "indexed" }
  ok, said = UI.act("ask", { note = "anything", count = 1 })
  check("window: a piece that is no longer in RGB color takes no request, and the hint says why",
    scrap.colorMode ~= ColorMode.RGB and ok == nil and said == PW.NOT_RGB and UI.model().hint == PW.NOT_RGB
      and UI.model().waiting == false, said)
  app.command.ChangePixelFormat { format = "rgb" }
  check("window: back in RGB color it can be asked about again",
    scrap.colorMode == ColorMode.RGB and UI.act("ask", { note = "anything", count = 1 }) == true
      and UI.act("cancel") == true)
  scrap:close()
  app.sprite = piece2

  -- The rest of the menu, and the edges ------------------------------------------------------------
  check("window: actions that only open Aseprite's own windows do nothing in batch mode",
    UI.act("export") == true and UI.act("sheet") == true and UI.act("play") == true and UI.act("help") == true)
  ok, said = UI.act("onlySelection")
  check("window: Only change inside my selection can be switched on", ok == true and has(menu().onlySelection, "[x]"), said)
  must(UI.act("step", { id = "shape" }))
  must(UI.act("reopen"))
  piece2.selection:select(Rectangle(4, 4, 4, 4))
  must(UI.act("ask", { note = "inside only", count = 1 }))
  request = readJson(jobFile(UI.model().waiting, "request.json"))
  check("window: the selection travels with the next request",
    type(request.only) == "table" and symbolAt(request.only, 4, 4) == "#" and symbolAt(request.only, 8, 8) == ".", request.only)
  must(UI.act("cancel"))
  must(UI.act("onlySelection"))
  piece2.selection:deselect()
  check("window: and off again", not has(menu().onlySelection, "[x]"), menu().onlySelection)
  local onion = menu().onion
  check("window: onion skin toggles", UI.act("onion") == true and menu().onion ~= onion and UI.act("onion") == true
    and menu().onion == onion, onion)
  ok, said = UI.act("editPrompts")
  check("window: Edit the prompts", ok == true and fs.isFile(inRoot("prompts", "intro.md")), said)
  check("window: what the window shows is plain data", (pcall(json.encode, UI.model())))

  -- While Aseprite may be showing a permission window, nothing queues behind it.
  must(UI.act("ask", { note = "busy", count = 1 }))
  job = UI.model().waiting
  answer(job, { { label = "x", frames = { box(2, 2, 9, 9, "#") } } })
  FW.busy = true
  ok, said = UI.act("cancel")
  check("window: while a file call is in flight the timer and the buttons do nothing",
    #UI.tick() == 0 and fs.isFile(jobFile(job, "reply.json")) and ok == nil and has(said, "another window")
      and UI.model().waiting == job, said)
  FW.busy = false
  check("window: afterwards the reply is judged", accepted(UI.tick(), job, 1))
  must(UI.act("discard"))

  -- Batch mode has no window.
  UI.open()
  UI.toggle()
  UI.close()
  check("window: opening, toggling and closing are harmless without a window", UI.dialog() == nil)
  ok, said = UI.act("disconnect")
  m = UI.model()
  check("window: Use another folder disconnects and offers the same folder again",
    ok == true and m.mode == "connect" and slashed(m.folder) == slashed(fs.normalizePath(root))
      and windowPrefs.connected == false and readJson(inRoot("status.json")).waiting == false, said)
  eq("window: the timer does nothing once disconnected", UI.tick(), {})
  piece1:close()
  piece2:close()

  -- The window keeps the same rows for the hint and cuts names, so nothing below them moves.
  local layout, tooLong = UI.testHooks.layout or { line = 38, hint = 3, list = 34 }, {}
  for _, hint in ipairs(seenTexts.hints) do
    if #UI.testHooks.wrap(hint, layout.line) > layout.hint then tooLong[#tooLong + 1] = hint end
  end
  for _, name in ipairs(seenTexts.names) do
    if (utf8.len(name) or #name) > layout.list + 1 then tooLong[#tooLong + 1] = name end
  end
  check("window: every hint on the way fits its " .. layout.hint .. " rows, and every step name and button its width",
    #seenTexts.hints > 20 and #tooLong == 0, { #seenTexts.hints, tooLong })

  -- plugin.lua and package.json -------------------------------------------------------------------
  commands = {}
  local pluginPrefs = {}
  local loaded, err = pcall(dofile, fs.joinPath(ext, "plugin.lua"))
  check("plugin: plugin.lua loads", loaded and type(init) == "function" and type(exit) == "function", err)
  loaded, err = pcall(function() init(standIn(pluginPrefs)) end)
  check("plugin: init runs without a window and touches no folder", loaded and pluginPrefs.connected == false, err)
  local ids, grouped, ran = {}, true, true
  for i, command in ipairs(commands) do
    ids[i] = command.id
    grouped = grouped and command.group == "bitbrain" and type(command.title) == "string"
    local fine, why = pcall(command.onclick)
    if not fine then ran, err = false, why end
  end
  eq("plugin: the commands", ids, { "BitBrain", "BitBrainAsk", "BitBrainNext", "BitBrainPrev",
                                   "BitBrainUse", "BitBrainApprove" })
  check("plugin: they sit in the BitBrain group and run without error", grouped and ran, err)
  check("plugin: exit runs", (pcall(function() exit(standIn(pluginPrefs)) end)))
  init, exit = nil, nil
  local manifest = readJson(fs.joinPath(ext, "package.json"))
  eq("plugin: package.json",
    { manifest.name, manifest.publisher, manifest.version, manifest.contributes and manifest.contributes.scripts[1].path },
    { "bitbrain", "bitbrain", "0.4.1", "./plugin.lua" })
  eq("plugin: the piece is stored under publisher/name", S.KEY, tostring(manifest.publisher) .. "/" .. tostring(manifest.name))
end)

-- The shared folder belongs to the assistant too -----------------------------------------------
-- Each part loads the modules afresh, as Aseprite does after a restart, and
-- works in a folder of its own below the test folder, so nothing the sections
-- above left behind is changed.
section("exchange", function()
  local function modules(preferences)
    local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
    local Xn, Fn = imp("exchange"), imp("files")
    Xn.setup({ preferences = preferences, path = ext }, ext)
    return Xn, Fn
  end
  local function at(dir, ...)
    for _, part in ipairs({ ... }) do dir = fs.joinPath(dir, part) end
    return dir
  end
  local function place(name)
    local path = inRoot("exchange-" .. name)
    fs.makeAllDirectories(path)
    return path
  end
  local function names(dir)
    local list = {}
    for i, name in ipairs(fs.listFiles(dir)) do list[i] = name end
    table.sort(list)
    return list
  end
  local REPLY = json.encode({ options = { { label = "mug", frames = { box(4, 5, 10, 12, "B") } } } })

  -- Connecting a folder that is not empty changes nothing in it until every check has passed.
  local busy = place("busy")
  spit(at(busy, "AGENTS.md"), "# My project agents file\n")
  spit(at(busy, "connection-test.txt"), "MY OWN NOTES\n")
  spit(at(busy, "status.json"), '{"mine": true}\n')
  local X5 = modules({})
  local ok, why = X5.connect(busy)
  check("exchange: a folder with someone else's AGENTS.md is refused", ok == nil and has(why, "AGENTS.md"), why)
  eq("exchange: and is left exactly as it was", names(busy), { "AGENTS.md", "connection-test.txt", "status.json" })
  os.remove(at(busy, "AGENTS.md"))
  ok, why = X5.connect(busy)
  check("exchange: so is a folder with someone else's status.json", ok == nil and has(why, "status.json"), why)
  eq("exchange: which is left as it was too", { names(busy), slurp(at(busy, "status.json")) },
    { { "connection-test.txt", "status.json" }, '{"mine": true}\n' })
  os.remove(at(busy, "status.json"))
  ok, why = X5.connect(busy)
  check("exchange: without those the folder connects", ok == true, why)
  eq("exchange: a file of the person's named like the self-test file is kept",
    { slurp(at(busy, "connection-test.txt")), fs.isFile(at(busy, "connection-test-2.txt")) }, { "MY OWN NOTES\n", false })
  ok, why = X5.connect(busy)
  check("exchange: a folder BitBrain set up itself connects again", ok == true, why)
  spit(at(busy, "AGENTS.md"), "# BitBrain: notes for coding agents working in this repository\n")
  ok, why = X5.connect(busy)
  check("exchange: an AGENTS.md that merely mentions BitBrain is not taken for its own",
    ok == nil and has(why, "AGENTS.md"), why)
  X5.disconnect()

  -- The default folder: a home folder named in the system's code page is not used.
  local odd = X5.defaultRoot(function(name) return name == "USERPROFILE" and "C:\\Users\\J\xF6rg" or nil end)
  check("exchange: a home folder name that is not UTF-8 gives way to the documents folder",
    utf8.len(odd) ~= nil and slashed(odd) == slashed(fs.joinPath(fs.userDocsPath, "BitBrain")), odd)
  eq("exchange: a home folder that exists is used",
    slashed(X5.defaultRoot(function(name) return name == "HOME" and busy or nil end)), slashed(fs.joinPath(busy, "BitBrain")))
  local default = X5.defaultRoot()
  check("exchange: the default folder is named in UTF-8, below a folder that exists",
    utf8.len(default) ~= nil and fs.isDirectory(fs.filePath(default)), default)

  -- After a restart, request.json and status.json are read as the assistant may have left them.
  local kept = {}
  local folder = place("restart")
  local Xa = modules(kept)
  must(Xa.connect(folder))
  local job = must(Xa.practice())
  local requestPath = at(folder, "jobs", job, "request.json")
  local good = slurp(requestPath)
  for _, change in ipairs({ { "height", 4000000 }, { "id", "0001-other" }, { "stage", "anything" }, { "frames", 0 } }) do
    local edited = G.decode(good)
    edited[change[1]] = change[2]
    spit(requestPath, json.encode(edited))
    check("exchange: a request.json edited to " .. change[1] .. " = " .. tostring(change[2]) .. " is not used",
      modules(kept).request(job) == nil)
  end
  spit(requestPath, good)
  local Xb = modules(kept)
  check("exchange: the request.json as written is used", (Xb.request(job) or {}).id == job)
  Xb.cancel()

  -- The selection a request may change is kept in Aseprite's preferences, so a
  -- request.json rewritten in the folder cannot widen it after a restart.
  local keptSel, selFolder = {}, place("selection")
  local Xs = modules(keptSel)
  must(Xs.connect(selFolder))
  local rows = box(2, 2, 4, 4, "#")
  local sel = must(Xs.post({ width = W, height = H, stage = "colour", palette = PAIRS, only = rows }))
  local selPath = at(selFolder, "jobs", sel, "request.json")
  local widened = G.decode(slurp(selPath))
  widened.only = false
  spit(selPath, json.encode(widened))
  eq("exchange: after a restart a request's selection comes from the preferences, not from request.json",
    (modules(keptSel).request(sel) or {}).only, rows)
  -- Preferences are saved only when Aseprite closes properly: a request missing
  -- from them is still used, with the selection its request.json names (the
  -- pipeline holds a request raised from the window to the sprite's record).
  keptSel.only = nil
  eq("exchange: a request read back without its kept selection is still used, with the file's",
    (modules(keptSel).request(sel) or {}).only, false)
  local Xl = modules(keptSel)
  Xl.poll()
  check("exchange: and if it was waiting, it still waits",
    Xl.waiting() == sel and not fs.isFile(at(selFolder, "jobs", sel, "result.md")),
    slurp(at(selFolder, "jobs", sel, "result.md")))
  Xs.cancel()
  local statusPath = at(folder, "status.json")
  for _, id in ipairs({ job, "../../outside" }) do
    local status = G.decode(slurp(statusPath))
    status.waiting, status.request = id, "jobs/" .. id .. "/request.md"
    spit(statusPath, json.encode(status))
    spit(at(folder, "jobs", job, "reply.json"), REPLY)
    local Xc = modules(kept)
    local events = Xc.poll()
    check("exchange: status.json naming " .. id .. " does not bring it back",
      #events == 0 and Xc.waiting() == nil and has(slurp(at(folder, "jobs", job, "result.md")), "CLOSED"), events)
    eq("exchange: and status.json is put right", G.decode(slurp(statusPath)).waiting, false)
  end
  os.remove(at(folder, "jobs", job, "reply.json"))

  -- Stray entries in jobs/ do not take over the numbering.
  for _, name in ipairs({ "20261214-backup", "99999999999999999999-old", "9223372036854775807-x" }) do
    fs.makeDirectory(at(folder, "jobs", name))
  end
  kept.seq = 20261215
  local Xf, Ff = modules(kept)
  local posted, second = pcall(Xf.practice)
  check("exchange: the next job number goes on from the jobs the extension made",
    posted and number(second) == number(job) + 1, second)

  -- A pasted reply: "judged" tells a verdict from a reply that never got that far.
  local blocked = at(folder, "jobs", second, "reply.1.json.bitbrain-tmp")
  fs.makeDirectory(blocked)
  local done, lines, judged = Xf.submitText(second, REPLY)
  check("exchange: a pasted reply that could not be saved is not judged",
    done == nil and judged == false and Xf.waiting() == second, { lines, judged })
  fs.removeDirectory(blocked)
  done, lines, judged = Xf.submitText(second, "not a reply")
  check("exchange: a pasted reply that was rejected is judged", done == nil and judged == true
    and has(slurp(at(folder, "jobs", second, "result.md")), "Attempt 1: NOT ACCEPTED"), { lines, judged })
  done, lines, judged = Xf.submitText(second, REPLY)
  check("exchange: so is one that was accepted", done == true and judged == true, { lines, judged })
  done, lines, judged = Xf.submitText(second, REPLY)
  check("exchange: a reply when nothing is waiting is not judged", done == nil and judged == false, { lines, judged })

  -- A huge or awkward ask.json note does not hold Aseprite up.
  local spaces = string.rep(" ", 40000)
  spit(at(folder, "ask.json"), '{"note": "a' .. spaces .. 'b", "options": 2}')
  local started = os.clock()
  local events = Xf.poll()
  local took = os.clock() - started
  check("exchange: a huge ask.json note is cut short and read at once",
    #events == 1 and events[1].kind == "ask" and #events[1].note <= 2000 and took < 1,
    { took, events[1] and #events[1].note })
  spit(at(folder, "ask.json"), '{"note": "' .. string.rep("\xC3\xA9", 3000) .. '"}')
  events = Xf.poll()
  check("exchange: the note is cut between two characters", #events == 1 and utf8.len(events[1].note) == 2000,
    events[1] and #events[1].note)
  started = os.clock()
  Xf.answerAsk(false, "a" .. spaces .. "b")
  took = os.clock() - started
  check("exchange: a long run of spaces inside a text is trimmed at once",
    took < 1 and slurp(at(folder, "ask-result.md")) == "NOT POSSIBLE: a" .. spaces .. "b\n", took)

  -- A write while another program holds the new file keeps the old one (Windows only).
  if fs.pathSeparator == "\\" then
    local before = slurp(statusPath)
    spit(statusPath .. ".bitbrain-tmp", "")
    local hold = io.open(statusPath .. ".bitbrain-tmp", "rb")
    local wrote = Ff.write(statusPath, "{}\n")
    hold:close()
    os.remove(statusPath .. ".bitbrain-tmp")
    check("exchange: a write that fails while the new file is held keeps the old file",
      wrote == nil and slurp(statusPath) == before and not fs.isFile(statusPath .. ".bitbrain-old"), wrote)
    check("exchange: once it is let go the write goes through",
      Ff.write(statusPath, before) == true and not fs.isFile(statusPath .. ".bitbrain-old"))
  end

  -- A refused palette does not stop the folder being looked into; a refused file call does.
  local practice = must(Xf.practice())
  local realPalette = Palette
  Palette = function() error("script doesn't have access to open file DB32", 0) end
  local ran, palette, refusal = pcall(Ff.loadPalette, "DB32")
  Palette = realPalette
  check("exchange: a refused palette is reported", ran and palette == nil and has(refusal, "did not allow"), refusal)
  spit(at(folder, "jobs", practice, "reply.json"), REPLY)
  events = Xf.poll()
  check("exchange: and the reply that comes in afterwards is still taken", accepted(events, practice, 1), events)
  local realOpen = io.open
  io.open = function() return nil, "script doesn't have access to open file x" end
  local text
  ran, text, refusal = pcall(Ff.read, statusPath)
  io.open = realOpen
  check("exchange: a refused file call stops the looking", ran and text == nil and type(Ff.denied) == "string", refusal)
  Ff.denied = false

  -- After an update, the folder's AGENTS.md is written again only when it is
  -- exactly a text BitBrain wrote; any other is left alone, and the playbook
  -- goes beside it as BITBRAIN-PLAYBOOK.md.
  local agents, spare = at(folder, "AGENTS.md"), at(folder, "BITBRAIN-PLAYBOOK.md")
  local installed = slurp(fs.joinPath(ext, "assistant", "PLAYBOOK.md"))
  kept.version = "0.0.1"
  local Xg = modules(kept)
  Xg.poll()
  check("exchange: after an update AGENTS.md as BitBrain wrote it is the installed playbook again",
    slurp(agents) == installed and kept.version == Xg.VERSION and not fs.isFile(spare), kept.version)
  for _, text in ipairs({ "# BitBrain: instructions for the drawing assistant\n\nAn older playbook.\n",
                          "# My own notes\n" }) do
    spit(agents, text)
    kept.version = "0.0.1"
    Xg = modules(kept)
    Xg.poll()
    local status = readJson(at(folder, "status.json"))
    eq("exchange: but not over an AGENTS.md it cannot be sure it wrote: " .. text:match("^[^\n]*"),
      { slurp(agents), slurp(spare) == installed, kept.version, status.playbook, status.agents_kept, Xg.agentsKept() },
      { text, true, Xg.VERSION, "BITBRAIN-PLAYBOOK.md", true, true })
  end
  os.remove(spare)
  spit(agents, installed)
  Xg.disconnect()
end)

-- 15c. What the pipeline holds to when the timeline or the folder changes under it ---------
-- A still with Shape, Color and Detail each drawn and approved.
local function fullStill()
  local spr = newSprite(HEX)
  must(P.start(spr, { subject = "a paper lantern", style = "" }))
  paint(spr, C.layer(spr, "shape"), 1, box(3, 3, 12, 12, "A"))
  must(approve(spr, "shape"))
  paint(spr, C.layer(spr, "colour"), 1, box(3, 3, 12, 12, "B"))
  must(approve(spr, "colour"))
  paint(spr, C.layer(spr, "art"), 1, with(box(3, 3, 12, 12, "B"), { { 5, 5, "E" } }))
  must(approve(spr, "detail"))
  return spr
end

-- The person's "Show options" for a reply that was already checked: one option, given as grids.
local function offer(spr, id, req, frames)
  local step, st = stepOf(spr, id)
  return P.receive(spr, st, step, req, { options = { { label = "an answer", frames = frames } } })
end

local function copyOf(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function inTransaction(spr, name, fn)
  app.sprite = spr
  app.transaction(name, fn)
end

section("core: tags", function()
  -- A motion's tag dragged over the approved still.
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local still = rowsOf(spr, art, 1)
  local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 3))
  inTransaction(spr, "Stretch the tag", function() C.tag(spr, mot.tag).fromFrame = 1 end)
  local st = piece(spr)
  mot = S.step(st, mot.id)
  local asked, whyAsked = P.request(spr, st, mot, { count = 1 })
  check("tags: a motion tag stretched over the still cannot take a request",
    asked == nil and has(whyAsked, "now overlap"), whyAsked)
  local frameCount = #spr.frames
  local removed, whyRemoved = P.removeStep(spr, st, mot)
  local reset, whyReset = P.resetStep(spr, st, mot)
  eq("tags: nor be removed or started over, and the still is untouched",
    { removed, reset, #spr.frames, S.step(piece(spr), "detail").status, rowsOf(spr, art, 1) },
    { nil, nil, frameCount, "approved", still })
  check("tags: the sentence says to move the tag back", has(whyRemoved, "Move one back") and has(whyReset, "Move one back"),
    { whyRemoved, whyReset })

  -- A frame the person adds right after the still is not the still's.
  spr = quickStill()
  art = C.layer(spr, "art")
  must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 2))
  app.sprite = spr
  app.frame = spr.frames[1]
  app.command.NewFrame()
  draw(spr, art, 2, { { 0, 0, HAND } })
  st = piece(spr)
  eq("tags: a new frame after the still stretches its tag but stays out of it",
    { C.tag(spr, "Still").toFrame.frameNumber, C.frames(spr, S.step(st, "detail")), #P.integrity(spr, st) },
    { 2, { 1 }, 0 })

  -- Renamed tags are still found; a lost one says how to mend it.
  spr = quickStill()
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  inTransaction(spr, "Rename tags", function()
    C.tag(spr, var.tag).name = "ribbon"
    C.tag(spr, "Still").name = "idle"
  end)
  st = piece(spr)
  var = S.step(st, var.id)
  local req, whyReq = P.request(spr, st, var, { count = 1 })
  check("tags: a step whose tag was renamed in the timeline can still ask", req ~= nil, whyReq)
  local second, whySecond = P.addVariation(spr, piece(spr), "with a red ribbon")
  check("tags: a renamed still tag still lets a variation start", second ~= nil, whySecond)
  inTransaction(spr, "Delete a tag", function() spr:deleteTag(C.tag(spr, var.tag)) end)
  local lost, whyLost = P.frames(spr, var)
  check("tags: a lost tag says how to mend it", lost == nil and has(whyLost, "put a tag named '" .. var.tag .. "'"),
    whyLost)
end)

section("core: pins", function()
  local spr = quickStill()
  local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 4))
  local st = piece(spr)
  mot = S.step(st, mot.id)
  must(P.pin(spr, st, mot, 3, true))
  local frames = must(C.frames(spr, mot))
  inTransaction(spr, "Delete a frame", function() spr:deleteFrame(frames[1]) end)
  st = piece(spr)
  mot = S.step(st, mot.id)
  eq("pins: a pin stays on its drawing when a frame before it is deleted",
    { P.isPinned(spr, mot, 1), P.isPinned(spr, mot, 2), P.isPinned(spr, mot, 3) }, { false, true, false })
  local req = must(P.request(spr, st, mot, { count = 1 }))
  eq("pins: and the request says so", req.pinned, { false, true, false })
  must(P.resetStep(spr, st, mot))
  eq("pins: starting the motion over clears its pins", P.isPinned(spr, S.step(piece(spr), mot.id), 2), false)
end)

section("core: hand edits while options are on screen", function()
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  draw(spr, art, 2, { { 5, 5, HAND } })
  local step, st = stepOf(spr, var.id)
  local req = must(P.request(spr, st, step, { count = 1 }))
  must(offer(spr, var.id, req, { grid(function() return "E" end) }))
  -- The person shows the working layer again and draws over the locked pixel and next to it.
  draw(spr, art, 2, { { 5, 5, DARK }, { 6, 6, DARK } })
  must(adopt(spr, var.id, 1))
  eq("hand edits: a locked pixel drawn over while options were shown keeps the newer stroke",
    { pixel(spr, art, 2, 5, 5) == DARK, pixel(spr, art, 2, 6, 6) == DARK }, { true, true })
end)

section("core: the selection is kept in the file", function()
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  local other = must(P.addVariation(spr, piece(spr), "with a red ribbon"))
  local step, st = stepOf(spr, var.id)
  app.sprite = spr
  spr.selection:select(Rectangle(2, 2, 3, 3))
  local req = must(P.request(spr, st, step, { count = 1, onlySelection = true }))
  spr.selection:deselect()
  req.id = "0901-variation"
  must(P.asked(spr, st, step, req.id, req))
  eq("selection: asking keeps the request and its selection with the step",
    { stepOf(spr, var.id).job, #(stepOf(spr, var.id).only or {}) }, { req.id, H })

  -- request.json rewritten in the shared folder: aimed at another step, then without the selection.
  local retarget = copyOf(req)
  retarget.step, retarget.title = other.id, other.title
  local wrong, whyWrong = offer(spr, other.id, retarget, { grid(function() return "E" end) })
  check("selection: a request on record for one step cannot be shown on another",
    wrong == nil and has(whyWrong, "another step"), whyWrong)
  -- After Edit > Undo, a new variation can get the old one's id: its description differs.
  local reused = copyOf(req)
  reused.id, reused.title = "0900-variation", "with a yellow ribbon"
  local stale, whyStale = offer(spr, var.id, reused, { grid(function() return "E" end) })
  check("ids: a request for an earlier step with the same id is not shown on the new one",
    stale == nil and has(whyStale, "another step"), whyStale)
  local forged = copyOf(req)
  forged.only = false
  local summary, why = offer(spr, var.id, forged, { grid(function() return "E" end) })
  check("selection: the selection from the file still limits the options",
    has(summary, "changes limited to your selection"), summary or why)
  local option = must(C.candidates(spr, var.id)[1], "the option is missing")
  eq("selection: nothing outside it changes", rowsOf(spr, option, 2),
    with(rowsOf(spr, art, 1), { { 2, 2, "EEE" }, { 2, 3, "EEE" }, { 2, 4, "EEE" } }))
end)

section("core: keeping and restoring approved work", function()
  -- "Keep my changes" that cannot be approved changes nothing.
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local st = piece(spr)
  must(P.reopen(spr, st, S.step(st, "shape")))
  draw(spr, art, 1, { { 0, 0, HAND } })
  st = piece(spr)
  local kept, whyKept = P.acceptEdits(spr, st, S.step(st, "detail"))
  st = piece(spr)
  eq("keep: refused while the shape is reopened, and the detail stays approved and flagged",
    { kept, S.step(st, "detail").status, #P.integrity(spr, st) }, { nil, "approved", 1 })
  check("keep: the refusal says why", has(whyKept, "shape"), whyKept)

  spr = quickStill()
  art = C.layer(spr, "art")
  inTransaction(spr, "Erase", function() C.write(spr, art, 1, C.blank(spr)) end)
  st = piece(spr)
  kept, whyKept = P.acceptEdits(spr, st, S.step(st, "detail"))
  st = piece(spr)
  eq("keep: an erased still cannot be kept, and stays approved so it can be put back",
    { kept, S.step(st, "detail").status, #P.integrity(spr, st) }, { nil, "approved", 1 })

  -- A deleted working layer is noticed and comes back in its place.
  spr = fullStill()
  local detailPixel = pixel(spr, C.layer(spr, "art"), 1, 5, 5)
  inTransaction(spr, "Delete a layer", function() spr:deleteLayer(C.layer(spr, "shape")) end)
  st = piece(spr)
  local changed = P.integrity(spr, st)
  eq("restore: a deleted shape layer is noticed", { #changed, changed[1] and changed[1].id }, { 1, "shape" })
  must(P.restoreApproved(spr, st, S.step(st, "shape")))
  local shape, colorLayer, artLayer = C.layer(spr, "shape"), C.layer(spr, "colour"), C.layer(spr, "art")
  eq("restore: the shape layer comes back below the color and the artwork, locked",
    { shape.stackIndex < colorLayer.stackIndex, colorLayer.stackIndex < artLayer.stackIndex, shape.isEditable,
      #P.integrity(spr, piece(spr)) },
    { true, true, false, 0 })
  P.setActive(spr, piece(spr), "detail")
  check("restore: the artwork still shows on top", C.flatten(spr, 1):getPixel(5, 5) == detailPixel)

  -- Color approved again before Detail was touched: Detail starts from the new colors.
  spr = newSprite(HEX)
  st = must(P.start(spr, { subject = "a paper lantern", style = "" }))
  must(P.skip(spr, st, S.step(st, "shape")))
  paint(spr, C.layer(spr, "colour"), 1, box(3, 3, 12, 12, "B"))
  must(approve(spr, "colour"))
  st = piece(spr)
  must(P.reopen(spr, st, S.step(st, "colour")))
  paint(spr, C.layer(spr, "colour"), 1, box(3, 3, 12, 12, "D"))
  must(approve(spr, "colour"))
  eq("color: approving the colors again refreshes Detail's untouched copy",
    rowsOf(spr, C.layer(spr, "art"), 1), box(3, 3, 12, 12, "D"))
end)

section("core: going on after a second approval", function()
  local spr = fullStill()
  local st = piece(spr)
  must(P.reopen(spr, st, S.step(st, "shape")))
  local ok, nxt = approve(spr, "shape")
  check("next: approving a reopened shape goes on to the color flagged for a look",
    ok == true and nxt ~= nil and nxt.id == "colour", nxt)
  ok, nxt = approve(spr, "colour")
  check("next: then to the detail", ok == true and nxt ~= nil and nxt.id == "detail", nxt)
  ok, nxt = approve(spr, "detail")
  check("next: and then nothing is left", ok == true and nxt == nil, nxt)

  -- A color draft flagged when the shape was reopened, then skipped.
  spr = newSprite(HEX)
  st = must(P.start(spr, { subject = "a paper lantern", style = "" }))
  must(P.skip(spr, st, S.step(st, "shape")))
  st = piece(spr)
  S.step(st, "colour").stale = true
  local skipped, after = P.skip(spr, st, S.step(st, "colour"))
  eq("next: a skipped step carries no flag and is not the next step",
    { skipped, S.step(piece(spr), "colour").stale, after and after.id }, { true, nil, "detail" })
end)

section("core: colors", function()
  -- See-through pixels keep their opacity where an option leaves them alone.
  local spr = newSprite(HEX)
  local soft = pc.rgba(26, 28, 44, 96)
  draw(spr, spr.layers[1], 1, { { 0, 0, soft }, { 1, 0, colour(HEX[2]) }, { 2, 0, pc.rgba(177, 62, 83, 128) } })
  local st = must(P.import(spr, { subject = "a glass bead", style = "" }))
  local step = S.step(st, "detail")
  local req = must(P.request(spr, st, step, { count = 1 }))
  must(offer(spr, "detail", req, { with(req.current[1], { { 2, 0, "A" } }) }))
  local option = must(C.candidates(spr, "detail")[1], "the option is missing")
  local draft = pixel(spr, C.layer(spr, "art"), 1, 0, 0)
  eq("alpha: a see-through pixel the option kept keeps its opacity; one it changed is solid",
    { pc.rgbaA(draft) < 255, pixel(spr, option, 1, 0, 0) == draft, pc.rgbaA(pixel(spr, option, 1, 2, 0)) },
    { true, true, 255 })

  -- A palette larger than a request can carry says how many colors were left out.
  local many = {}
  for i = 1, 64 do many[i] = string.format("#%02x%02x%02x", i * 3, 100, 200) end
  spr = newSprite(many)
  st = must(P.start(spr, { subject = "a paper lantern", style = "" }))
  local shapeReq = must(P.request(spr, st, S.step(st, "shape"), { count = 1 }))
  must(P.skip(spr, st, S.step(st, "shape")))
  st = piece(spr)
  local colorReq = must(P.request(spr, st, S.step(st, "colour"), { count = 1 }))
  eq("palette: 2 of 64 colors are left out, and the shape stage has none to leave",
    { shapeReq.palette_left_out, colorReq.palette_left_out, #colorReq.palette }, { 0, 2, 62 })
end)

-- Whether the options group shows; "none" when there is no such group.
local function optionsShown(spr)
  local group = C.layer(spr, "candidates")
  if group == nil then return "none" end
  return group.isVisible
end

section("core: exporting the whole piece", function()
  local spr = fullStill()
  local st = piece(spr)
  local shapeStep = must(P.setActive(spr, st, "shape"))
  local shapeLayer = C.layer(spr, "shape")
  local hidden = C.flatten(spr, 1):getPixel(5, 5)
  must(P.showFinished(spr))
  eq("export: the finished picture shows, without moving the active layer",
    { C.layer(spr, "colour").isVisible, C.layer(spr, "art").isVisible, optionsShown(spr),
      app.layer ~= nil and app.layer.name == shapeLayer.name, C.flatten(spr, 1):getPixel(5, 5) == colour(HEX[5]), hidden == colour(HEX[5]) },
    { true, true, "none", true, true, false })
  must(P.restoreView(spr, shapeStep))
  eq("export: afterwards the step looks as it did", { C.layer(spr, "colour").isVisible, C.layer(spr, "art").isVisible,
    optionsShown(spr) }, { false, false, "none" })
end)

section("core: where the options group goes", function()
  -- A layer of the person's own above the artwork, inside the BitBrain group.
  local spr = fullStill()
  local group, art = C.layer(spr, "group"), C.layer(spr, "art")
  local mine = spr:newLayer()
  mine.name = "my notes"
  mine.parent = group
  check("place: a layer of the person's own sits above the artwork", mine.stackIndex > art.stackIndex)
  local var = must(P.addVariation(spr, piece(spr), "in blue"))
  local step, st = stepOf(spr, var.id)
  must(offer(spr, var.id, must(P.request(spr, st, step, { count = 1 })), { grid(function() return "E" end) }))
  local cands = C.layer(spr, "candidates")
  check("place: the options group goes just above the artwork, below the person's own layer",
    cands ~= nil and cands.parent == group and cands.stackIndex == art.stackIndex + 1
      and mine.stackIndex == cands.stackIndex + 1,
    cands and { cands = cands.stackIndex, art = art.stackIndex, mine = mine.stackIndex })

  -- Exporting while these options exist hides them, and putting the view back shows them again.
  must(P.showFinished(spr))
  eq("place: export hides the options group", optionsShown(spr), false)
  step = stepOf(spr, var.id)
  must(P.restoreView(spr, step))
  eq("place: afterwards the options show again, the first in front",
    { optionsShown(spr), visibleOptions(spr, var.id) }, { true, { 1 } })
  step, st = stepOf(spr, var.id)
  must(P.discard(spr, st, step))
  check("place: discarding the options removes the empty group", C.layer(spr, "candidates") == nil)

  -- The artwork layer moved into a group of the person's own inside BitBrain:
  -- the options group goes above that group, so the color layer cannot cover it.
  local spr2 = fullStill()
  local group2, art2 = C.layer(spr2, "group"), C.layer(spr2, "art")
  local sub = spr2:newGroup()
  sub.name = "my group"
  sub.parent = group2
  art2.parent = sub
  local var2 = must(P.addVariation(spr2, piece(spr2), "in green"))
  local step2, st2 = stepOf(spr2, var2.id)
  must(offer(spr2, var2.id, must(P.request(spr2, st2, step2, { count = 1 })), { grid(function() return "E" end) }))
  local cands2 = C.layer(spr2, "candidates")
  check("place: with the artwork in a group of its own, the options group goes just above that group",
    cands2 ~= nil and cands2.parent == group2 and cands2.stackIndex == sub.stackIndex + 1
      and cands2.stackIndex > C.layer(spr2, "colour").stackIndex,
    cands2 and { cands = cands2.stackIndex, sub = sub.stackIndex })
end)

section("words: the request text", function()
  -- The built-in templates, as a request is written from them.
  local function build(req)
    local base = { id = "0001-test", stage = "colour", width = 4, height = 2, frames = 1, options = 2,
      palette = { { "A", "#000000" } }, subject = "a cup", style = "", title = "", note = "",
      shape = false, reference = false, current = { false }, locked = { false }, pinned = { false }, only = false }
    for k, v in pairs(req) do base[k] = v end
    return Pr.build(base, { read = function(name) return slurp(fs.joinPath(ext, "prompts", name .. ".md")) end })
  end
  local one = build({ options = 1 })
  check("words: one option of one frame is written in the singular",
    has(one, "Wanted: 1 option, with exactly 1 frame.") and has(one, "- Give 1 option. Every option's")
      and has(one, "has exactly 1 frame.") and not has(one, "(s)"), one)
  local many = build({ stage = "motion", options = 3, frames = 4, title = "bobs up and down",
    current = { false, false, false, false }, locked = { false, false, false, false },
    pinned = { false, false, false, false } })
  check("words: several are written in the plural",
    has(many, "Wanted: 3 options, each with exactly 4 frames.") and has(many, "- Give 3 options.")
      and has(many, "has exactly 4 frames.") and not has(many, "(s)"), many)
  check("words: a motion's own description is its brief, and no direction is not read as none",
    has(many, "The motion, in the person's own words: 'bobs up and down'.")
      and has(many, "No extra direction from the person for this request: the task above is the brief.")
      and not has(many, "(none)"), many)
  check("words: a motion whose timing is not known still says how a loop joins up",
    has(many, "If the motion loops, the last frame must lead back into the first."), many)
  local sentences = {
    forward = "Plays at 8 frames a second, forward, as a loop: the last frame leads back into the first.",
    reverse = "Plays at 12 frames a second, in reverse, from the last frame to the first, as a loop: "
      .. "frame 1 leads back into the last frame.",
    pingpong = "Plays at 1 frame a second, forward and then back again (ping-pong): the motion turns round at "
      .. "the first and at the last frame, so those two do not need to join up.",
  }
  local speeds = { forward = 8, reverse = 12, pingpong = 1 }
  for loop, sentence in pairs(sentences) do
    local md = build({ stage = "motion", frames = 2, title = "sways", fps = speeds[loop], loop = loop,
      current = { false, false }, locked = { false, false }, pinned = { false, false } })
    check("words: a motion played " .. loop .. " says how it plays", has(md, sentence)
      and not has(md, "If the motion loops"), md)
  end
  check("words: a still says nothing about playing", not has(one, "Plays at") and not has(one, "loops"), one)
  check("words: the person's direction is given when there is one",
    has(build({ note = "  warmer  " }), "Direction from the person for this pass: warmer\n"))

  -- A repeated request for the same step says so.
  check("words: a repeated request says which request it is for the step",
    has(build({ earlier = 1 }), "\n\nThis is request 2 for this step; the earlier options were not used.\n\n")
      and has(build({ earlier = 3 }), "This is request 4 for this step;"), build({ earlier = 1 }))
  check("words: a first request says nothing about earlier ones",
    not has(one, "This is request") and not has(build({ earlier = 0 }), "This is request"))

  -- Colors of the palette that did not fit.
  check("words: colors left out of the palette are counted",
    has(build({ palette_left_out = 2 }), "2 more colors in the person's palette did not fit and cannot be used "
      .. "in this request."))
  check("words: one color left out is one color",
    has(build({ palette_left_out = 1 }), "1 more color in the person's palette did not fit"))
  check("words: nothing is said when every color fits, or in the shape stage",
    not has(one, "did not fit") and not has(build({ stage = "shape", palette_left_out = 3 }), "did not fit"))

  -- Locked pixels: the draft holds their values, the grid only says where.
  local locked = build({ current = { { "AA..", "...." } }, locked = { { "#...", "...." } } })
  check("words: locked pixels are shown in the draft as they must stay, and listed after it",
    has(locked, "### Frame 1: locked pixels\nThe person placed these pixels by hand. The current draft of this "
      .. "frame, above, already shows them as they must stay. The grid below marks each of them with `#`")
      and locked:find("current draft", 1, true) < locked:find("locked pixels", 1, true), locked)
  check("words: locked pixels on an empty frame stay empty",
    has(build({ locked = { { "#...", "...." } } }), "This frame is empty in the current draft, and these pixels "
      .. "must stay empty."))
  local detail = build({ stage = "detail", current = { { "AA..", "...." } } })
  check("words: the detail stage works on the draft it shows",
    has(detail, "Add DETAIL to the current draft shown below") and has(detail, "Work on that draft, not\nfrom scratch"),
    detail)
  check("words: a detail stage with no draft is not told about one",
    has(build({ stage = "detail" }), "Draw the subject with DETAIL") and not has(build({ stage = "detail" }),
      "current draft shown below"))

  -- The reply rules.
  check("words: spaces in a run are said not to skip pixels, and full grids are always accepted",
    has(locked, "Spaces inside SYMBOLS are\n  ignored; they do not skip pixels. To leave a pixel alone, end the run "
      .. "and start another.") and has(locked, "A full grid is always accepted."), locked)
  check("words: the reply is to be UTF-8, and the renamed reply is named",
    has(one, "Save the file as UTF-8.") and has(one, "renames it\n  `reply.1.json`"), one)
  check("words: no change lists are offered with nothing to change from", not has(one, '"from"'), one)

  -- A long run of spaces in a direction is trimmed at once (it used to take
  -- time growing with the square of its length).
  local started = os.clock()
  local long = build({ note = "a" .. string.rep(" ", 60000) .. "b" .. string.rep(" ", 60000) })
  check("words: a direction with a long run of spaces is read at once", os.clock() - started < 1
    and has(long, "pass: a" .. string.rep(" ", 60000) .. "b\n"), os.clock() - started)
end)

-- 15d. The window follows the file, and every step has a way on ----------------------------
-- A fresh window of its own, on a shared folder of its own, driven as in section 15.
section("window: following the file", function()
  local folder = inRoot("window-follows")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw = imp("ui"), imp("files")
  local clip = ""
  Fw.clipGet = function() return clip end
  Fw.clipSet = function(text)
    clip = tostring(text)
    return true
  end
  local wprefs = {}
  local function plugin()
    return { preferences = wprefs, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end }
  end
  UI.setup(plugin())
  must(UI.act("connect", { folder = folder }))
  local function at(job, name) return fs.joinPath(folder, "jobs", job, name) end
  local function reply(job, options) spit(at(job, "reply.json"), json.encode({ options = options })) end
  local hints = {}
  local function look()
    local m = UI.model()
    hints[#hints + 1] = m.hint
    return m
  end
  local function entries()
    local out = {}
    for _, item in ipairs(look().menu) do out[item.id] = item.text end
    return out
  end
  local function waitFor(id, options)
    reply(id, options)
    local events = UI.tick()
    must(#events == 1 and events[1].ok, "the reply to " .. tostring(id) .. " was not taken: " .. show(events, 1))
  end
  local TWO = { { label = "left", frames = { box(1, 1, 6, 6, "#") } }, { label = "right", frames = { box(9, 9, 14, 14, "#") } } }

  -- A slow sentence is not slow to read: no part of the window backtracks over spaces or long words.
  local started = os.clock()
  local ok, said = UI.act("new", { subject = "a" .. string.rep(" ", 60000) .. "b", w = 500, h = 16 })
  local word = UI.testHooks.wrap(string.rep("x", 400000), 38)
  check("window: a long run of spaces and a very long word are handled at once",
    ok == nil and #word == math.ceil(400000 / 38) and os.clock() - started < 1, os.clock() - started)

  must(UI.act("new", { subject = "a paper lantern", w = W, h = H }))
  local spr = app.sprite
  local shape = C.layer(spr, "shape")

  -- The option in front is the one on the canvas, also when the eye icons changed it.
  must(UI.act("ask", { note = "", count = 2 }))
  waitFor(look().waiting, TWO)
  must(UI.act("show"))
  must(UI.act("select", { k = 2 }))
  local layers = C.candidates(spr, "shape")
  layers[2].isVisible, layers[1].isVisible = false, true
  eq("window: switched with the eye icons, option 1 is the one in front", look().gallery.selected, 1)
  local caption = (UI.testHooks.fit or UI.testHooks.wrap)("Option 2 of 2: " .. string.rep("a very long name ", 6), 2)
  check("window: an option's name takes two rows at most, cut with \"...\"",
    #caption == 2 and #caption[1] <= 38 and #caption[2] <= 38 and caption[2]:sub(-3) == "...", caption)
  ok, said = UI.act("use")
  eq("window: and it is the one used, by name", { ok, said, maskOf(spr, shape, 1) },
    { true, "Option 1 is now your draft. Draw on it, ask for changes, or approve.", TWO[1].frames[1] })

  -- Showing the locked pixels keeps the option that was in front.
  draw(spr, shape, 1, { { 15, 0, DARK } })
  must(UI.act("ask", { note = "", count = 2 }))
  waitFor(look().waiting, TWO)
  must(UI.act("show"))
  must(UI.act("select", { k = 2 }))
  must(UI.act("locks"))
  eq("window: tinting the locked pixels leaves option 2 in front", { visibleOptions(spr, "shape"), look().gallery.selected },
    { { 2 }, 2 })
  must(UI.act("locks"))

  -- Exporting shows the whole piece, never an option.
  ok, said = UI.act("export")
  check("window: nothing is exported while options are on screen", ok == nil and has(said, "Pick an option"), said)
  must(UI.act("use", { k = 2 }))
  must(UI.act("approve"))

  -- Detail as Color left it can be approved as it is.
  local colorLayer = C.layer(spr, "colour")
  draw(spr, colorLayer, 1, { { 10, 10, HAND } })
  ok, said = UI.act("approve")
  check("window: color approved", ok == true and look().active == "detail", said)
  local m = look()
  eq("window: Detail holding the flat colors offers to approve them as they are",
    { m.main.text, m.second and m.second.text, m.second and m.second.action }, { "Ask for options", "Approve as it is", "approve" })
  ok, said = UI.act(m.second and m.second.action or "approve")
  check("window: and that approves it", ok == true and S.load(spr).steps[3].status == "approved", said)

  -- A finished piece offers what comes next, and nothing that does nothing.
  m = look()
  local menu = entries()
  eq("window: with everything approved the buttons add a motion or a variation",
    { m.main.text, m.main.action, m.second and m.second.text }, { "Add a motion...", "addMotion", "Add a variation..." })
  check("window: and More... offers no pin and no selection on an approved step",
    menu.onlySelection == nil and menu.pin == nil and menu.reopen ~= nil, menu)

  -- Looking at another step changes what shows, not the file: Edit > Undo goes to the stroke.
  must(UI.act("addMotion", { text = "a slow sway", frames = 2 }))
  local mot = look().active
  local art = C.layer(spr, "art")
  draw(spr, art, 2, { { 0, 0, HAND } })
  must(UI.act("step", { id = "shape" }))
  eq("window: looking at the shape leaves the file on the motion", { look().active, S.load(spr).active }, { "shape", mot })
  eq("window: from a finished step the button goes to the step that is left",
    { look().main.text, look().main.args and look().main.args.id }, { "Go to Motion: a slow sway", mot })
  must(UI.act("step", { id = mot }))
  app.undo()
  check("window: the first Edit > Undo takes the stroke away", pixel(spr, art, 2, 0, 0) == 0 and look().active == mot)
  must(UI.act("step", { id = "colour" }))
  must(UI.act("step", { id = mot }))
  app.redo()
  check("window: and looking at other steps in between keeps Edit > Redo", pixel(spr, art, 2, 0, 0) == HAND)

  -- Exporting from an earlier step still exports the whole piece, and the step looks as before.
  must(UI.act("step", { id = "colour" }))
  local during
  local standInFor = UI.testHooks.command or function() end
  standInFor(function(name)
    during = { name, C.layer(spr, "art").isVisible, C.layer(spr, "colour").isVisible }
  end)
  ok = UI.act("export")
  standInFor(nil)
  eq("window: Export shows every layer of the piece while Aseprite's window is open, and the step's view after",
    { ok, during, C.layer(spr, "art").isVisible, C.layer(spr, "colour").isVisible },
    { true, { "SaveFileCopyAs", true, true }, false, true })

  -- Reopening the shape and approving it again goes on to each step that needs a look.
  must(UI.act("step", { id = "shape" }))
  must(UI.act("reopen"))
  ok, said = UI.act("approve")
  check("window: after a second approval the next step is named as one to check again",
    ok == true and has(said, "Next: check Color again."), said)
  must(UI.act("approve"))
  must(UI.act("approve"))
  must(UI.act("step", { id = mot }))

  -- The assistant may not raise a request over one that waits, and neither may the practice test.
  must(UI.act("ask", { note = "sway gently", count = 1 }))
  local job = look().waiting
  spit(fs.joinPath(folder, "ask.json"), '{"note": "something else entirely", "options": 1}')
  UI.tick()
  check("window: ask.json while a request waits is refused and names that request",
    has(slurp(fs.joinPath(folder, "ask-result.md")), "NOT POSSIBLE: jobs/" .. job .. "/request.md is already waiting")
      and look().waiting == job, slurp(fs.joinPath(folder, "ask-result.md")))
  ok, said = UI.act("practice")
  check("window: Test my assistant does not replace a request that waits",
    ok == nil and has(said, "Cancel it or wait") and look().waiting == job, said)

  -- A reply that could not be saved is not judged, and the copied answer stays on the clipboard.
  local blocked = at(job, "reply.1.json.bitbrain-tmp")
  fs.makeAllDirectories(blocked)
  clip = json.encode({ options = { { label = "x", frames = { box(2, 2, 9, 9, "#"), box(2, 2, 9, 9, "#") } } } })
  local copied = clip
  ok, said = UI.act("pasteReply")
  fs.removeDirectory(blocked)
  check("window: a pasted reply that could not be saved leaves the clipboard alone",
    ok == nil and has(said, "could not be saved") and not has(said, "not accepted") and clip == copied, said)

  -- A long list of problems counts the ones it does not name.
  local narrow, many = {}, {}
  for y = 1, H do narrow[y] = "#" end
  for k = 1, 4 do many[k] = { label = "o" .. k, frames = { narrow, narrow } } end
  local _, errors = G.validate(must(imp("exchange").request(job)), { options = many })
  local total = #errors + (errors.more or 0)
  ok, said = UI.act("pasteReply", { text = json.encode({ options = many }) })
  check("window: a long list of problems says how many more there are, past the ones listed",
    total > 31 and ok == nil and has(said, "(and " .. (total - 1) .. " more)") and has(clip, "Send the corrected JSON"),
    { total, said })
  must(UI.act("cancel"))

  -- Options for a step out of sight are shown in the list, and wait there.
  must(UI.act("ask", { note = "", count = 1 }))
  job = look().waiting
  must(UI.act("step", { id = "detail" }))
  reply(job, { { label = "sway", frames = { "keep", "keep" } } })
  UI.tick()
  must(UI.act("onion"))
  must(UI.act("onion"))
  check("window: options that arrived for a step out of sight are marked in the list",
    has(table.concat((function() local o = {} for i, s in ipairs(look().steps) do o[i] = s.label end return o end)(), "|"),
      "options ready"), look().steps)

  -- Options that cannot be shown yet do not offer to be shown.
  must(UI.act("reopen"))
  must(UI.act("step", { id = mot }))
  m = look()
  check("window: options held for a step that waits for another are not offered",
    m.main.text == "Show options (1)" and m.main.enabled == false and has(m.hint, "Approve the detail first"), m.hint)
  must(UI.act("step", { id = "detail" }))
  must(UI.act("approve"))
  must(UI.act("step", { id = mot }))
  app.transaction("Grow the canvas", function() spr:resize(W + 4, H) end)
  m = look()
  eq("window: options drawn for another canvas size offer to ask again",
    { m.main.text, m.main.action, m.second and m.second.action }, { "Ask again", "ask", "discard" })
  check("window: and the hint says why", has(m.hint, "canvas changed"), m.hint)
  app.undo()
  eq("window: undoing the change offers them again", look().main.text, "Show options (1)")
  must(UI.act("discard"))

  -- A copy of the file shares the piece, but not the requests of the original.
  must(UI.act("ask", { note = "", count = 1 }))
  job = look().waiting
  local copy = Sprite(spr)
  app.sprite = copy
  must(UI.act("step", { id = mot }))
  m = look()
  check("window: a copy of the file does not take the original's request for its own",
    S.load(copy) and S.load(copy).session == S.load(spr).session and m.waiting == job
      and m.main.text ~= "Waiting for your assistant", m.main)
  copy:close()
  app.sprite = spr
  eq("window: the original still waits for it", look().main.text, "Waiting for your assistant")

  -- A request that waits for a file not in front can be seen and canceled.
  local plain = Sprite(8, 8, ColorMode.RGB)
  app.sprite = plain
  m = look()
  menu = entries()
  check("window: with another file in front, the waiting request is named and can be canceled",
    m.mode == "start" and has(m.hint, "More... can cancel it") and menu.cancel ~= nil, { m.hint, menu })
  ok, said = UI.act("cancel")
  check("window: canceling it from there", ok == true and look().waiting == false, said)
  plain:close()
  app.sprite = spr

  -- Undoing "Add a variation" and adding another closes what was asked for the first.
  must(UI.act("step", { id = "detail" }))
  must(UI.act("addVariation", { text = "with a blue ribbon" }))
  local first = look().active
  must(UI.act("ask", { note = "", count = 1 }))
  job = look().waiting
  app.undo()
  app.undo()
  must(UI.act("addVariation", { text = "with a broken handle" }))
  m = look()
  check("window: a new step with the old one's id does not wait for the old request",
    m.active == first and m.waiting == false and m.main.text == "Ask for options"
      and has(slurp(at(job, "result.md")), "CLOSED: the step this request was raised for is gone"),
    { m.main.text, slurp(at(job, "result.md")) })

  -- A step whose tag is gone says how to mend it, and the button waits for that.
  app.transaction("Delete a tag", function() spr:deleteTag(C.tag(spr, S.step(S.load(spr), first).tag)) end)
  m = look()
  check("window: a step whose timeline tag is gone says so, and asks nothing",
    m.main.enabled == false and has(m.hint, "is gone from the timeline"), m.hint)
  app.undo()

  -- A palette larger than a request can carry is mentioned after asking.
  local big = Palette(64)
  for i = 0, 63 do big:setColor(i, Color { r = i * 4, g = 90, b = 160, a = 255 }) end
  app.transaction("Palette", function() spr:setPalette(big) end)
  ok, said = UI.act("ask", { note = "", count = 1 })
  check("window: asking says when palette colors were left out", ok == true and has(said, "of your palette did not fit"),
    said)
  must(UI.act("cancel"))

  -- The practice answer survives a restart.
  must(UI.act("practice"))
  job = look().waiting
  reply(job, { { label = "one", frames = { box(4, 5, 10, 12, "B") } }, { label = "two", frames = { box(5, 3, 10, 12, "B") } } })
  UI.tick()
  UI.testHooks.restart()
  eq("window: after a restart the practice answer is still offered", look().main.text, "Show options (2)")
  local again = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI2 = again("ui")
  UI2.setup(plugin())
  eq("window: also by a freshly loaded extension", UI2.model().main.text, "Show options (2)")
  ok, said = UI.act("show")
  check("window: the practice drawing is one file with a layer per option, the first shown",
    ok == true and has(said, "one layer per option, the first one shown") and #UI.testHooks.wrap(said, 38) <= 4, said)
  app.sprite:close()
  app.sprite = spr

  -- Aseprite stopped without keeping a request that waited (a crash: the
  -- preferences are those from before it was raised). The window that starts
  -- next says what to ask again for, and that the assistant will not answer it.
  local function crashed(raise)
    local saved = {}
    for k, v in pairs(wprefs) do saved[k] = v end
    must(raise())
    local lost = look().waiting
    local UIc = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)("ui")
    UIc.setup({ preferences = saved, path = ext, newCommand = function() end, newMenuGroup = function() end,
                newMenuSeparator = function() end })
    UIc.tick()
    local m, verdict = UIc.model(), slurp(at(lost, "result.md"))
    must(UI.act("cancel"))
    return m, verdict
  end
  local stepTitle = S.title(S.step(S.load(spr), look().active))
  local m, verdict = crashed(function() return UI.act("ask", { note = "", count = 1 }) end)
  check("window: after a crash the status names the step whose request was not kept",
    has(m.status, "Aseprite did not keep the request for '" .. stepTitle .. "'")
      and has(m.status, "your assistant will not answer it. Ask for it again.") and m.waiting == false
      and #UI.testHooks.wrap(m.status, 38) <= 4 and has(verdict, "CLOSED: Aseprite did not keep"),
    { m.status, m.waiting, verdict })
  m = crashed(function() return UI.act("practice") end)
  check("window: and for the practice request, says how to test again",
    has(m.status, "did not keep the practice request") and has(m.status, "More... > Test my assistant")
      and #UI.testHooks.wrap(m.status, 38) <= 4, m.status)

  -- What the window says about itself.
  local tooOld, help = UI.testHooks.tooOld, UI.testHooks.help or {}
  check("window: an Aseprite older than 1.3.14 is refused with one sentence",
    tooOld and tooOld(Version("1.3.13")) == "BitBrain needs Aseprite 1.3.14 or newer." and tooOld(app.version) == nil)
  check("window: the help says where a chat window or an API key is chosen",
    has(help[2], "More... > Assistant") and has(help[2], "Paste reply"), help[2])
  local guide = UI.testHooks.guide
  check("window: the connect guide says files.lua writes only inside the shared folder",
    has(guide, "bb/files.lua, which writes only inside this folder.") and not has(guide, "settings"), guide)

  -- Every hint above fits the rows the window keeps for it.
  local over, layout = {}, UI.testHooks.layout or { line = 38, hint = 3 }
  for _, hint in ipairs(hints) do
    if #UI.testHooks.wrap(hint, layout.line) > layout.hint then over[#over + 1] = hint end
  end
  check("window: every hint fits " .. layout.hint .. " rows", #over == 0, over)
  must(UI.act("disconnect"))
  spr:close()
end)

section("core: the option in front stays in front", function()
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local var = must(P.addVariation(spr, piece(spr), "with a green ribbon"))
  draw(spr, art, 2, { { 5, 5, HAND } })
  local step, st = stepOf(spr, var.id)
  local req = must(P.request(spr, st, step, { count = 2 }))
  must(P.receive(spr, st, step, req, { options = {
    { label = "light", frames = { grid(function() return "E" end) } },
    { label = "dark", frames = { grid(function() return "D" end) } },
  } }))
  local function inFront()
    local shown = {}
    for k, layer in pairs(C.candidates(spr, var.id)) do
      if layer.isVisible then shown[#shown + 1] = k end
    end
    return shown
  end
  eq("front: new options show the first", inFront(), { 1 })
  C.showCandidate(spr, var.id, 2) -- the person switches with the eye icons
  step, st = stepOf(spr, var.id)
  P.toggleLockOverlay(spr, st, step)
  eq("front: showing the locked pixels leaves option 2 in front", inFront(), { 2 })
  step, st = stepOf(spr, var.id)
  P.toggleLockOverlay(spr, st, step)
  eq("front: hiding them again too", inFront(), { 2 })
  step, st = stepOf(spr, var.id)
  P.setActive(spr, st, var.id)
  eq("front: going to the step it is on too", inFront(), { 2 })
end)

section("exchange: replies that are not UTF-8, and long lists of problems", function()
  local good = '{"options":[{"frames":[["..AA..",".ABBA.",".ABBA.","..AA.."]]}]}'
  local function why(text)
    local reply, errors = G.parseReply(text)
    return reply == nil and type(errors) == "table" and errors[1] and errors[1].message or nil
  end
  local UTF16 = "reply.json is not UTF-8 text (it looks like UTF-16); save it as UTF-8"
  eq("utf-8: a reply saved as UTF-16 is named as such",
    { why("\255\254" .. good:gsub(".", "%0\0")), why((good:gsub(".", "%0\0"))) }, { UTF16, UTF16 })
  eq("utf-8: broken bytes are named as not UTF-8", why((good:gsub("%.ABBA%.", ".AB\195\169\255.", 1))),
    "reply.json is not UTF-8 text; save it as UTF-8")
  check("utf-8: a UTF-8 byte-order mark is still accepted", G.parseReply("\239\187\191" .. good) ~= nil)

  -- Through the shared folder: what the assistant reads in result.md.
  local folder = inRoot("exchange-encoding")
  fs.makeAllDirectories(folder)
  local Xe = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)("exchange")
  Xe.setup({ preferences = {}, path = ext }, ext)
  must(Xe.connect(folder))
  local job = must(Xe.practice())
  local req = must(Xe.request(job))
  local function result() return slurp(fs.joinPath(folder, "jobs", job, "result.md")) or "" end
  spit(fs.joinPath(folder, "jobs", job, "reply.json"), "\255\254" .. good:gsub(".", "%0\0"))
  Xe.poll() -- a reply that does not parse is judged on the second look: it may be half-written
  Xe.poll()
  check("utf-8: result.md says the reply was saved as UTF-16",
    has(result(), "Attempt 1: NOT ACCEPTED\n- " .. UTF16), result())
  local short = {}
  for y = 1, req.height do short[y] = string.rep(".", req.width - 1) end
  local options = {}
  for k = 1, req.options do options[k] = { label = "row short " .. k, frames = { short } } end
  local count = req.options * req.height
  spit(fs.joinPath(folder, "jobs", job, "reply.json"), json.encode({ options = options }))
  Xe.poll()
  check("cap: result.md ends its list by saying how many more problems there are",
    count > 30 and has(result(), "- and " .. (count - 30) .. " more problem" .. (count - 30 == 1 and "" or "s")
      .. " not listed here; check the whole reply, not only the lines above\n"), result())
  Xe.cancel()
  Xe.disconnect()
end)

section("exchange: restarts, older folders and the person's own files", function()
  local function modules(preferences)
    local Xn = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)("exchange")
    Xn.setup({ preferences = preferences, path = ext }, ext)
    return Xn
  end
  local function folder(name, files)
    local dir = inRoot("exchange-kept", name)
    fs.makeAllDirectories(dir)
    for path, text in pairs(files or {}) do
      fs.makeAllDirectories(fs.filePath(fs.joinPath(dir, path)))
      spit(fs.joinPath(dir, path), text)
    end
    return dir
  end
  local function copy(t)
    local o = {}
    for k, v in pairs(t) do o[k] = v end
    return o
  end
  local function job(dir, id, name) return fs.joinPath(dir, "jobs", id, name) end
  local REPLY = json.encode({ options = { { label = "mug", frames = { box(4, 5, 10, 12, "B") } } } })
  local function colorRequest() return { width = W, height = H, stage = "colour", palette = PAIRS } end

  -- An accepted reply that is held is found again after a restart, however many
  -- requests came after it. A waiting request the preferences did not keep
  -- (Aseprite stopped without closing properly) is closed: the person asks again.
  local kept, dir = {}, folder("restart")
  local Xa = modules(kept)
  must(Xa.connect(dir))
  local held = must(Xa.post(colorRequest()))
  spit(job(dir, held, "reply.json"), REPLY)
  check("kept: the reply is accepted", accepted(Xa.poll(), held, 1))
  for _ = 1, 70 do
    must(Xa.practice())
    Xa.cancel()
  end
  local Xb = modules(copy(kept))
  check("kept: an accepted reply is still offered after a restart, 70 requests later",
    Xb.ready(held) ~= nil and (Xb.request(held) or {}).id == held)
  local entries = 0
  for _ in tostring(kept.only):gmatch('"%d+%-%a+":') do entries = entries + 1 end
  eq("kept: the preferences keep the selections of the 64 newest requests", entries, 64)
  local before = copy(kept)
  local crashed = newSprite(HEX)
  local forPiece = colorRequest()
  forPiece.session, forPiece.step = must(P.start(crashed, { subject = "a mug", style = "" })).session, "colour"
  local waiting = must(Xa.post(forPiece))
  before.waiting = nil
  local Xc = modules(before)
  spit(job(dir, waiting, "reply.json"), REPLY)
  local events = Xc.poll()
  check("kept: a request missing from the preferences is closed, and the window says to ask again",
    #events == 1 and events[1].kind == "problem" and has(events[1].message, "Ask for it again")
      and has(slurp(job(dir, waiting, "result.md")), "CLOSED: Aseprite did not keep the details of this request")
      and fs.isFile(job(dir, waiting, "reply.json")) and Xc.waiting() == nil,
    { events, slurp(job(dir, waiting, "result.md")) })
  crashed:close()

  -- The number of earlier requests for the step is a whole number in request.json.
  local counted = colorRequest()
  counted.earlier = 2
  local id = must(Xa.post(counted))
  local written = readJson(job(dir, id, "request.json"))
  local missing = must(Xa.post(colorRequest()))
  eq("kept: request.json says how many requests came before for the step",
    { written.earlier, readJson(job(dir, missing, "request.json")).earlier }, { 2, 0 })
  Xa.cancel()

  -- Job ids: only names of exactly the extension's form count, and a folder is never reused.
  local Xd, numbered = modules({}), folder("numbers")
  must(Xd.connect(numbered))
  check("ids: the first job is 0001", must(Xd.practice()) == "0001-practice")
  fs.makeAllDirectories(fs.joinPath(numbered, "jobs", "2026-backup"))
  fs.makeAllDirectories(fs.joinPath(numbered, "jobs", "999999-x"))
  fs.makeAllDirectories(fs.joinPath(numbered, "jobs", "0003-practice"))
  local a, b = must(Xd.practice()), must(Xd.practice())
  eq("ids: names not of the extension's form do not push the numbering", { a, b },
    { "0004-practice", "0005-practice" })
  -- A number is never given twice: after 999999 nothing is raised until jobs/ is cleared out.
  fs.makeAllDirectories(fs.joinPath(numbered, "jobs", "999999-colour"))
  local c, full = Xd.practice()
  check("ids: there is no number after 999999, and the person is told to clear out the old jobs",
    c == nil and has(full, "Clear out the old jobs") and Xd.waiting() == "0005-practice", { c, full })
  fs.removeDirectory(fs.joinPath(numbered, "jobs", "999999-colour"))
  eq("ids: once that is gone the numbering goes on, never back to a number used before",
    must(Xd.practice()), "0006-practice")
  Xd.cancel()

  -- A folder connected by 0.2.0, before the extension was renamed, is still BitBrain's.
  local old = folder("old-name", {
    ["AGENTS.md"] = "# Pixel Director: instructions for the drawing assistant\n\nAn older playbook.\n",
    ["CLAUDE.md"] = "@AGENTS.md\n",
    ["status.json"] = '{"protocol": 1, "app": "Pixel Director", "version": "0.2.0", "waiting": false}\n',
  })
  local playbook = slurp(fs.joinPath(ext, "assistant", "PLAYBOOK.md"))
  local Xe = modules({ root = old, connected = true, version = "0.2.0" })
  Xe.poll()
  eq("old name: after an update its AGENTS.md is kept, and the playbook is put beside it",
    { slurp(fs.joinPath(old, "AGENTS.md")), slurp(fs.joinPath(old, "BITBRAIN-PLAYBOOK.md")) == playbook },
    { "# Pixel Director: instructions for the drawing assistant\n\nAn older playbook.\n", true })
  spit(fs.joinPath(old, "status.json"), '{"protocol": 1, "app": "Pixel Director", "version": "0.2.0", "waiting": false}\n')
  local ok, why = modules({}).connect(old)
  check("old name: and it connects again", ok == true, why)

  -- The person's own files beside the extension's are neither overwritten nor removed.
  local mine = { "AGENTS.md.tmp", "status.json.tmp", "status.json.old", "CLAUDE.md.old", "connection-test.txt.tmp" }
  local own = {}
  for _, name in ipairs(mine) do own[name] = "MINE " .. name end
  local beside = folder("beside", own)
  local Xf = modules({})
  must(Xf.connect(beside))
  must(Xf.connect(beside))
  local lost = {}
  for _, name in ipairs(mine) do
    if slurp(fs.joinPath(beside, name)) ~= own[name] then lost[#lost + 1] = name end
  end
  eq("own files: a person's .tmp and .old files are left alone", lost, {})
  Xf.disconnect()

  -- A folder BitBrain has not used yet must not hold prompts, jobs or an ask.json of the person's.
  for _, case in ipairs({ { "prompts", { ["prompts/intro.md"] = "MY OWN INTRO\n" } },
                          { "ask.json", { ["ask.json"] = '{"note": "mine"}' } },
                          { "jobs", { ["jobs/notes.txt"] = "mine" } } }) do
    local dir2 = folder("taken-" .. case[1]:gsub("%.", "-"), case[2])
    ok, why = modules({}).connect(dir2)
    check("own files: a new folder holding " .. case[1] .. " is refused, and left as it was",
      ok == nil and has(why, case[1]) and has(why, "Choose an empty folder or a new one")
        and not fs.isFile(fs.joinPath(dir2, "status.json")), why)
  end
  local emptyOnes = folder("empty-prompts")
  fs.makeAllDirectories(fs.joinPath(emptyOnes, "prompts"))
  local Xg = modules({})
  ok, why = Xg.connect(emptyOnes)
  check("own files: an empty prompts folder is no reason to refuse", ok == true, why)
  must(Xg.editPrompts())
  spit(fs.joinPath(emptyOnes, "ask.json"), '{"note": "x"}')
  ok, why = modules({}).connect(emptyOnes)
  check("own files: a folder that is BitBrain's connects again with its prompts and ask.json", ok == true, why)
  os.remove(fs.joinPath(emptyOnes, "ask.json"))

  -- Standing notes are read only so far, and their comments are taken out at once.
  local house = fs.joinPath(emptyOnes, "prompts", "house-style.md")
  spit(house, string.rep("<!--", 10000))
  local started = os.clock()
  must(Xg.practice())
  local took = os.clock() - started
  check("house style: 40 KB of unclosed comment marks hold nothing up", took < 1, took)
  Xg.cancel()
  spit(house, "<!-- hidden -->Keep it warm.<!-- also hidden -->\n" .. string.rep("x", 9000) .. "THE END")
  local cut = must(Xg.practice())
  local md = slurp(job(emptyOnes, cut, "request.md")) or ""
  check("house style: comments are taken out, a long file is cut, and the request says so",
    has(md, "Keep it warm.") and not has(md, "hidden") and not has(md, "THE END")
      and has(md, "longer than 8 KB, so only its beginning is given here"), md:sub(1, 400))
  Xg.cancel()

  -- The version is package.json's, which decides when AGENTS.md is written again.
  local manifest = readJson(fs.joinPath(ext, "package.json"))
  local source = slurp(fs.joinPath(ext, "bb", "exchange.lua")) or ""
  eq("version: the extension's version is package.json's, written out in exchange.lua",
    { Xg.VERSION, source:match('VERSION = "([^"]+)"') }, { manifest.version, manifest.version })
  Xg.disconnect()

  -- Aseprite starting with a folder connected reads and writes no file: its
  -- permission question must not come before the person opens BitBrain.
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local Fs, Xs, gatedCalls = imp("files"), imp("exchange"), {}
  for _, name in ipairs({ "read", "write", "remove", "move", "mkdir", "selfTest" }) do
    local real = Fs[name]
    Fs[name] = function(...)
      gatedCalls[#gatedCalls + 1] = name
      return real(...)
    end
  end
  Xs.setup({ preferences = { root = emptyOnes, connected = true, version = "0.0.1", waiting = cut }, path = ext }, ext)
  eq("version: starting up touches no file", { Xs.connected(), gatedCalls }, { true, {} })
end)

-- 15e. The window and the canvas agree, across files, saves and exports ------------------------------
section("window: views, files and words", function()
  local folder = inRoot("window-views")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw = imp("ui"), imp("files")
  Fw.clipGet = function() return "" end
  Fw.clipSet = function() return true end
  UI.setup({ preferences = {}, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end })
  must(UI.act("connect", { folder = folder }))
  local layout = UI.testHooks.layout or { line = 38, hint = 3, status = 4 }
  local function rows(text) return #UI.testHooks.wrap(text, layout.line) end
  local hints = {}
  local function look()
    local m = UI.model()
    hints[#hints + 1] = m.hint
    return m
  end
  -- Which stage layers show: the canvas's side of what the window says.
  local function shows(spr)
    return { C.layer(spr, "shape").isVisible, C.layer(spr, "colour").isVisible, C.layer(spr, "art").isVisible }
  end
  local SHAPE_ONLY, ALL = { true, false, false }, { true, true, true }

  must(UI.act("new", { subject = "a paper lantern", w = W, h = H }))
  local spr = app.sprite
  draw(spr, C.layer(spr, "shape"), 1, { { 3, 3, DARK } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "colour"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))

  -- A view the file's own step no longer allows is dropped, and the canvas follows the window.
  must(UI.act("step", { id = "shape" }))
  app.undo() -- the approval of Color: the file is on Color again
  eq("views: undoing an approval while looking elsewhere shows that step on both sides",
    { look().active, shows(spr) }, { "colour", { true, true, false } })
  app.redo()
  eq("views: and redoing it, with the person on Detail's layer, not on one the extension keeps",
    { look().active, shows(spr), app.layer == C.layer(spr, "art") }, { "detail", ALL, true })

  -- The step looked at belongs to the open file, whatever its name.
  must(UI.act("step", { id = "shape" }))
  local work = app.params.work
  if not work or work == "" then work = inRoot("e2e-files") end
  fs.makeAllDirectories(work)
  local file = fs.joinPath(work, "views.aseprite")
  spr:saveAs(file)
  eq("views: saving the file under a name keeps the step looked at, on the canvas too",
    { look().active, shows(spr) }, { "shape", SHAPE_ONLY })
  -- A file the window sees for the first time keeps its canvas as it is; the
  -- window shows the step that canvas shows.
  local copy = Sprite(spr)
  app.sprite = copy
  eq("views: a copy open beside it keeps its canvas, and the window shows the step it shows",
    { look().active, shows(copy) }, { "shape", SHAPE_ONLY })
  copy:close()
  app.sprite = spr
  eq("views: and the file keeps its own", { look().active, shows(spr) }, { "shape", SHAPE_ONLY })
  spr:saveAs(file)
  spr:close()
  spr = must(app.open(file), "the saved file could not be opened")
  app.sprite = spr
  eq("views: reopened, the canvas is left as saved and the window shows the step it shows",
    { look().active, shows(spr) }, { "shape", SHAPE_ONLY })
  must(UI.act("step", { id = "detail" }))
  eq("views: going back to the file's own step shows it on the canvas", { look().active, shows(spr) },
    { "detail", ALL })

  -- Export puts back exactly what showed, also a layer the person hid with its eye icon.
  C.layer(spr, "colour").isVisible = false
  local during
  UI.testHooks.command(function() during = shows(spr) end)
  local ok = UI.act("export")
  UI.testHooks.command(nil)
  eq("views: export shows the whole piece, then leaves hidden what the person hid",
    { ok, during, shows(spr) }, { true, ALL, { true, false, true } })
  C.layer(spr, "colour").isVisible = true

  -- In a copy, the request of the other file is named as the other file's.
  must(UI.act("ask", { note = "", count = 1 }))
  local job = look().waiting
  copy = Sprite(spr)
  app.sprite = copy
  local m = look()
  check("views: in a copy, the waiting request is the other open file's, and asking replaces it",
    has(m.hint, "the other open copy of this file") and has(m.hint, "Asking here replaces") and not has(m.hint, "'Detail'"),
    m.hint)
  local said
  ok, said = UI.act("ask", { note = "", count = 1 })
  check("views: asking in the copy says it replaced the other file's request",
    ok == true and has(said, "replacing the other open file's request") and rows(said) <= layout.status, said)
  must(UI.act("cancel"))
  copy:close()
  app.sprite = spr

  -- Left-out palette colors and how to reach the assistant, both within the status rows.
  local big = Palette(64)
  for i = 0, 63 do big:setColor(i, Color { r = i * 4, g = 90, b = 160, a = 255 }) end
  app.transaction("Palette", function() spr:setPalette(big) end)
  ok, said = UI.act("ask", { note = "", count = 1 })
  check("views: asking with palette colors left out still says how to reach the assistant",
    ok == true and has(said, "of your palette did not fit") and has(said, "tell it a request is waiting")
      and rows(said) <= layout.status, said)
  must(UI.act("cancel"))
  app.undo()

  -- Options that arrived for a file not in front are mentioned until that file is.
  must(UI.act("ask", { note = "", count = 1 }))
  job = look().waiting
  local plain = Sprite(8, 8, ColorMode.RGB)
  app.sprite = plain
  spit(fs.joinPath(folder, "jobs", job, "reply.json"), json.encode({ options = { { label = "x", frames = { "keep" } } } }))
  UI.tick()
  must(UI.act("onion"))
  check("views: options for another open file are mentioned after the status moved on",
    has(look().hint, "Options for another open file are ready"), look().hint)
  plain:close()
  app.sprite = spr
  eq("views: and offered in that file", look().main.text, "Show options (1)")
  must(UI.act("discard"))

  -- A renamed layer is named, cut as little as it takes to keep the hint in its rows.
  local art = C.layer(spr, "art")
  for _, name in ipairs({ "Artwork with the lantern glow and every highlight", string.rep("Artwork", 9) }) do
    art.name = name
    local hint = look().hint
    check("views: a long layer name keeps the hint within " .. layout.hint .. " rows",
      rows(hint) <= layout.hint and has(hint, "'Artwork") and has(hint, "approve it as it is."), hint)
  end
  art.name = "3 Artwork"

  -- A request for a step that Edit > Undo took away is this file's, not another's.
  must(UI.act("approve"))
  must(UI.act("addVariation", { text = "with a blue ribbon" }))
  must(UI.act("ask", { note = "", count = 1 }))
  app.undo()
  app.undo()
  m = look()
  check("views: a request for a step that is gone is named so, on the approved step",
    m.active == "detail" and has(m.hint, "Approved and protected") and has(m.hint, "step that is gone")
      and not has(m.hint, "another file"), m.hint)
  must(UI.act("cancel"))

  -- Where the window opens: left of the tool bar and below the other bars, or where it was left if that still fits.
  local place = UI.testHooks.place or function() end
  eq("views: the window opens left of the tool bar, below the menu and tabs",
    { place(1920, 1080, 1, 260, 400) }, { 1920 - 260 - 36, 60 })
  eq("views: at twice the size, the margins double", { place(1920, 1080, 2, 260, 400) }, { 1920 - 260 - 72, 120 })
  eq("views: where the person left it, when it fits", { place(1920, 1080, 1, 260, 400, 100, 200) }, { 100, 200 })
  eq("views: not when it no longer fits", { place(1280, 720, 1, 260, 400, 1500, 200) }, { 1280 - 260 - 36, 60 })
  eq("views: a short screen keeps the top in view", { place(800, 300, 1, 260, 400) }, { 800 - 260 - 36, 0 })

  local over = {}
  for _, hint in ipairs(hints) do
    if rows(hint) > layout.hint then over[#over + 1] = hint end
  end
  check("views: every hint fits " .. layout.hint .. " rows", #over == 0, over)
  must(UI.act("disconnect"))
  spr:close()
end)

local function solid(symbol) return grid(function() return symbol end) end

section("core: a neighbor's lost tag", function()
  local function loseStillTag(spr, mot)
    inTransaction(spr, "Lose the still's tag", function()
      spr:deleteTag(C.tag(spr, "Still"))
      local t = C.tag(spr, mot.tag)
      t.fromFrame, t.toFrame = 1, 3
    end)
  end

  -- The still's tag deleted and a motion's tag dragged over the still's frame.
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local still = rowsOf(spr, art, 1)
  local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 3))
  local step, st = stepOf(spr, mot.id)
  local req = must(P.request(spr, st, step, { count = 1 }))
  local flood = { solid("E"), solid("E"), solid("E") }
  loseStillTag(spr, mot)
  local shown, whyShown = offer(spr, mot.id, req, flood)
  check("lost tag: options cannot reach a frame whose step lost its tag",
    shown == nil and has(whyShown, "'Still'") and has(whyShown, "Detail") and has(whyShown, "Edit > Undo"), whyShown)
  step, st = stepOf(spr, mot.id)
  local refused = { P.request(spr, st, step, { count = 1 }) == nil, P.resetStep(spr, st, step) == nil,
    P.approve(spr, st, step) == nil, P.removeStep(spr, st, step) == nil, P.clearLocks(spr, st, step) == nil }
  eq("lost tag: nor ask, start over, approve, remove or unlock, and the still is untouched",
    { refused, #spr.frames, rowsOf(spr, art, 1), rowsOf(spr, C.memory(spr, "approved", step, false), 1) },
    { { true, true, true, true, true }, 4, still, still })
  app.sprite = spr
  app.undo()
  check("lost tag: Edit > Undo mends it", P.frames(spr, S.step(piece(spr), mot.id)) ~= nil)
  -- Options already on screen when the tag goes cannot be used either.
  must(offer(spr, mot.id, req, flood))
  loseStillTag(spr, mot)
  local used, whyUsed = adopt(spr, mot.id, 1)
  check("lost tag: an option on screen is not used over it",
    used == nil and has(whyUsed, "'Still'") and difference(rowsOf(spr, art, 1), still) == nil, whyUsed)
end)

section("core: the still while a motion's tag is lost", function()
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 2))
  inTransaction(spr, "Lose the motion's tag", function() spr:deleteTag(C.tag(spr, mot.tag)) end)
  draw(spr, art, 1, { { 0, 0, HAND } })
  local st = piece(spr)
  local restored, whyRestored = P.restoreApproved(spr, st, S.step(st, "detail"))
  check("lost tag: the still is not put back while a motion's frames are unknown",
    restored == nil and has(whyRestored, "'" .. mot.tag .. "'") and pixel(spr, art, 1, 0, 0) == HAND, whyRestored)
  check("lost tag: the motion without a tag can still be removed", P.removeStep(spr, st, S.step(st, mot.id)) == true)
  st = piece(spr)
  check("lost tag: then the still can be put back",
    P.restoreApproved(spr, st, S.step(st, "detail")) == true and empty(pixel(spr, art, 1, 0, 0)))
end)

section("core: putting back frames that moved", function()
  -- An approved motion whose tag was moved onto frames the person drew on.
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 2))
  local step, st = stepOf(spr, mot.id)
  local req = must(P.request(spr, st, step, { count = 1 }))
  must(offer(spr, mot.id, req, { solid("E"), solid("D") }))
  must(adopt(spr, mot.id, 1))
  must(approve(spr, mot.id))
  inTransaction(spr, "Two frames of my own", function()
    spr:newEmptyFrame(4)
    spr:newEmptyFrame(5)
  end)
  draw(spr, art, 4, { { 1, 1, HAND } })
  draw(spr, art, 5, { { 1, 1, HAND } })
  inTransaction(spr, "Move the tag", function()
    local t = C.tag(spr, mot.tag)
    t.toFrame, t.fromFrame = 5, 4
  end)
  st = piece(spr)
  local flagged = P.integrity(spr, st)[1]
  local restored, whyRestored = P.restoreApproved(spr, st, S.step(st, mot.id))
  eq("moved: the motion is flagged, and putting it back is refused without erasing anything",
    { flagged and flagged.id, restored, pixel(spr, art, 4, 1, 1) == HAND, pixel(spr, art, 5, 1, 1) == HAND },
    { mot.id, nil, true, true })
  check("moved: the refusal says to move the tag back or keep the changes",
    has(whyRestored, "Move the tag back") and has(whyRestored, "Keep my changes"), whyRestored)
  inTransaction(spr, "Move the tag back", function()
    local t = C.tag(spr, mot.tag)
    t.fromFrame, t.toFrame = 2, 3
  end)
  draw(spr, art, 2, { { 1, 1, HAND } })
  st = piece(spr)
  check("moved: with the tag back, the motion is put back",
    P.restoreApproved(spr, st, S.step(st, mot.id)) == true and difference(rowsOf(spr, art, 2), solid("E")) == nil)
  -- Frames that only shifted (one inserted before the motion) still line up.
  inTransaction(spr, "A frame before the motion", function() spr:newEmptyFrame(2) end)
  draw(spr, art, 4, { { 1, 1, HAND } })
  st = piece(spr)
  check("moved: frames that only shifted are put back",
    P.restoreApproved(spr, st, S.step(st, mot.id)) == true and difference(rowsOf(spr, art, 4), solid("D")) == nil
      and pixel(spr, art, 6, 1, 1) == HAND)
  -- A frame copied from the still (Frame > New Frame) does not stop the still being put back.
  spr = quickStill()
  art = C.layer(spr, "art")
  local still = rowsOf(spr, art, 1)
  app.sprite = spr
  app.frame = spr.frames[1]
  app.command.NewFrame()
  draw(spr, art, 1, { { 0, 0, HAND } })
  st = piece(spr)
  check("moved: a still with a copied frame after it is put back",
    P.restoreApproved(spr, st, S.step(st, "detail")) == true and difference(rowsOf(spr, art, 1), still) == nil)
end)

section("core: requests counted until the draft changes hands", function()
  local spr = quickStill()
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  local counts = {}
  local function askNow(id)
    local s, t = stepOf(spr, var.id)
    local r = must(P.request(spr, t, s, { count = 1 }))
    counts[#counts + 1] = r.earlier
    r.id = id
    must(P.asked(spr, t, s, id, r))
    return r
  end
  askNow("0951-variation")
  askNow("0952-variation")
  must(offer(spr, var.id, askNow("0953-variation"), { solid("E") }))
  must(adopt(spr, var.id, 1))
  askNow("0954-variation")
  local step, st = stepOf(spr, var.id)
  must(P.resetStep(spr, st, step))
  askNow("0955-variation")
  must(approve(spr, var.id))
  local afterApprove = stepOf(spr, var.id).asked
  step, st = stepOf(spr, var.id)
  must(P.reopen(spr, st, step))
  askNow("0956-variation")
  eq("asked: each request counts the ones before it, until an option is used or the step starts over",
    { counts, afterApprove == nil }, { { 0, 1, 2, 0, 0, 0 }, true })
end)

section("core: the active layer after undo and redo", function()
  -- After Edit > Redo, Aseprite makes a layer the redo brought back the active one.
  local spr = newSprite(HEX)
  must(P.start(spr, { subject = "a paper lantern", style = "" }))
  paint(spr, C.layer(spr, "shape"), 1, box(3, 3, 12, 12, "A"))
  must(approve(spr, "shape"))
  paint(spr, C.layer(spr, "colour"), 1, box(3, 3, 12, 12, "B"))
  must(approve(spr, "colour"))
  app.sprite = spr
  app.undo()
  app.redo()
  local unlocked = {}
  for _, layer in ipairs(C.layer(spr, "memory").layers) do
    if layer.isEditable then unlocked[#unlocked + 1] = layer.name end
  end
  eq("active layer: every memory layer is locked itself, not only its group", unlocked, {})
  local st = piece(spr)
  P.leaveMemory(spr, S.step(st, "detail"), true)
  eq("active layer: after the redo the person is on the artwork layer",
    { C.kindOf(app.layer), app.layer.properties(S.KEY).role }, { nil, "art" })
  -- An option of the step on screen is left alone, even after an undo (the
  -- working layer is hidden then). One whose options are not on screen is not.
  local step
  step, st = stepOf(spr, "detail")
  local req = must(P.request(spr, st, step, { count = 1 }))
  must(offer(spr, "detail", req, { solid("E") }))
  app.layer = C.candidates(spr, "detail")[1]
  local stayed = P.leaveMemory(spr, step, false)
  local kept = P.leaveMemory(spr, step, true)
  local left = P.leaveMemory(spr, S.step(st, "colour"), true)
  eq("active layer: an option layer the person chose stays, one of options not on screen does not",
    { stayed, kept, left, app.layer.properties(S.KEY).role }, { false, false, true, "colour" })
  -- A memory layer from an older file, not locked itself, is locked when next looked at.
  local base = C.memory(spr, "base", step, false)
  base.isEditable = true
  P.leaveMemory(spr, step, false)
  check("active layer: an unlocked memory layer from an older file is locked again", base.isEditable == false)
end)

section("integrate: the palette of a request is kept in the file", function()
  local spr = quickStill()
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  local step, st = stepOf(spr, var.id)
  local req = must(P.request(spr, st, step, { count = 1 }))
  req.id = "0961-variation"
  must(P.asked(spr, st, step, req.id, req))
  -- request.json rewritten in the shared folder: every symbol now names a bright green.
  local forged = copyOf(req)
  forged.palette = {}
  for i, pair in ipairs(req.palette) do forged.palette[i] = { pair[1], "#00ff00" } end
  must(offer(spr, var.id, forged, { solid("E") }))
  local option = must(C.candidates(spr, var.id)[1], "the option is missing")
  eq("palette: the colors of a request the person raised come from the file, not request.json",
    pixel(spr, option, 2, 5, 5), colour(HEX[5]))
end)

section("integrate: the window after a redo and a neighbor's lost tag", function()
  local folder = inRoot("window-integrate")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw = imp("ui"), imp("files")
  Fw.clipGet = function() return "" end
  Fw.clipSet = function() return true end
  UI.setup({ preferences = {}, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end })
  must(UI.act("connect", { folder = folder }))
  must(UI.act("new", { subject = "a paper lantern", w = W, h = H }))
  local spr = app.sprite
  draw(spr, C.layer(spr, "shape"), 1, { { 3, 3, DARK } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "colour"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "art"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))
  must(UI.act("addMotion", { text = "a slow sway", from = "detail", frames = 2 }))
  local mot = UI.model().active

  -- A redo that keeps the step in front but brings back a memory layer (the first pin).
  app.frame = spr.frames[2]
  must(UI.act("pin"))
  app.undo()
  app.redo()
  local landed = C.kindOf(app.layer)
  local changed = UI.testHooks.changed or function() end
  changed({ fromUndo = true })
  eq("integrate: after a redo the window puts the person back on the step's layer",
    { landed, UI.model().active, C.kindOf(app.layer), app.layer == C.layer(spr, "art") },
    { "memory", mot, nil, true })

  -- The still's tag deleted: the motion's hint names that tag, and does not speak of an overlap.
  app.transaction("Lose the still's tag", function() spr:deleteTag(C.tag(spr, "Still")) end)
  local hint = UI.model().hint
  check("integrate: a motion whose neighbor lost its tag says which tag is gone",
    has(hint, "'Still'") and has(hint, "gone") and not has(hint, "overlaps"), hint)
  check("integrate: and it fits the hint's rows",
    #UI.testHooks.wrap(hint, UI.testHooks.layout.line) <= UI.testHooks.layout.hint, hint)
  app.undo()
  must(UI.act("disconnect"))
  spr:close()
end)

section("core: an approved frame keeps its owner, wherever the tags go", function()
  -- The still's tag deleted and made again on another frame, then a motion's
  -- tag stretched over the real still: the still's mark still names Detail.
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local still = rowsOf(spr, art, 1)
  local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 2))
  local step, st = stepOf(spr, mot.id)
  local req = must(P.request(spr, st, step, { count = 1 }))
  local flood = { solid("E"), solid("E"), solid("E") }
  must(offer(spr, mot.id, req, { solid("E"), solid("E") }))
  inTransaction(spr, "Make the still's tag again elsewhere", function()
    spr:newEmptyFrame(#spr.frames + 1)
    C.tag(spr, mot.tag).toFrame = 3
    spr:deleteTag(C.tag(spr, "Still"))
    spr:newTag(4, 4).name = "Still"
    C.tag(spr, mot.tag).fromFrame = 1
  end)
  local whys = {}
  local function refused(ok, why)
    whys[#whys + 1] = why
    return ok == nil and has(why, "Detail") and has(why, "Move the timeline tag 'a-slow-sway'")
      and has(why, "Edit > Undo")
  end
  local results = {}
  step, st = stepOf(spr, mot.id)
  results[1] = refused(P.adopt(spr, st, step, 1))
  must(P.discard(spr, st, step))
  step, st = stepOf(spr, mot.id)
  results[2] = refused(P.request(spr, st, step, { count = 1 }))
  results[3] = refused(offer(spr, mot.id, req, flood))
  step, st = stepOf(spr, mot.id)
  results[4] = refused(P.approve(spr, st, step))
  results[5] = refused(P.resetStep(spr, st, step))
  results[6] = refused(P.removeStep(spr, st, step))
  results[7] = refused(P.clearLocks(spr, st, step))
  check("owner: no step asks, shows, uses, approves, starts over or removes on another step's approved frame",
    difference(results, { true, true, true, true, true, true, true }) == nil, whys)
  local detail = S.step(piece(spr), "detail")
  eq("owner: the still is untouched, keeps its mark and is not put back on the wrong frame",
    { rowsOf(spr, art, 1), C.markAt(spr, detail, 1), (P.restoreApproved(spr, piece(spr), detail)) },
    { still, "detail", nil })
  -- Marking the motion's frames never takes over the still's mark.
  inTransaction(spr, "Mark", function()
    C.markApproved(spr, S.step(piece(spr), mot.id), { 1, 2, 3 }, function(id) return id == "detail" end)
  end)
  eq("owner: an approved step's mark is never taken over by another's", C.markAt(spr, detail, 1), "detail")
  app.undo()

  -- With its tag gone, a change to the still is not flagged (nothing could be
  -- kept or put back); the lost tag is what to mend. With the tag back it is.
  spr = quickStill()
  art = C.layer(spr, "art")
  inTransaction(spr, "Lose the still's tag", function() spr:deleteTag(C.tag(spr, "Still")) end)
  local before = #P.integrity(spr, piece(spr))
  draw(spr, art, 1, { { 0, 0, HAND } })
  st = piece(spr)
  local flagged = P.integrity(spr, st)
  local _, whyLost = P.frames(spr, S.step(st, "detail"))
  inTransaction(spr, "Put the tag back", function() spr:newTag(1, 1).name = "Still" end)
  local back = P.integrity(spr, piece(spr))
  eq("owner: an approved step whose tag is gone is checked again once the tag is back",
    { before, #flagged, has(whyLost, "'Still' is gone"), #back, back[1] and back[1].id }, { 0, 0, true, 1, "detail" })

  -- A variation removed while its tag is gone leaves no mark behind.
  spr = quickStill()
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  paint(spr, C.layer(spr, "art"), 2, box(4, 4, 10, 10, "E"))
  must(approve(spr, var.id))
  inTransaction(spr, "Lose the variation's tag", function() spr:deleteTag(C.tag(spr, var.tag)) end)
  step, st = stepOf(spr, var.id)
  must(P.removeStep(spr, st, step))
  eq("owner: a removed variation leaves no mark on the frame it kept", C.markAt(spr, step, 2), nil)
end)

section("core: locks and the chosen option after an undo", function()
  -- A memory layer or group the person unlocked is locked again outside the
  -- transaction, so Edit > Undo cannot unlock it.
  local spr = quickStill()
  local base = C.memory(spr, "base", S.step(piece(spr), "detail"), false)
  base.isEditable = true
  C.layer(spr, "memory").isEditable = true
  must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  local after = { base.isEditable, C.layer(spr, "memory").isEditable }
  app.sprite = spr
  app.undo()
  eq("locks: memory layers locked by an action stay locked after Edit > Undo",
    { after, base.isEditable, C.layer(spr, "memory").isEditable }, { { false, false }, false, false })

  -- The person chose an option layer to touch it up, then used Edit > Undo.
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  local step, st = stepOf(spr, var.id)
  local req = must(P.request(spr, st, step, { count = 2 }))
  must(P.receive(spr, st, step, req, { options = { { label = "a", frames = { solid("E") } },
    { label = "b", frames = { solid("D") } } } }))
  local option = C.candidates(spr, var.id)[1]
  app.layer = option
  draw(spr, option, 2, { { 0, 0, HAND } })
  app.undo()
  app.layer = option
  step = stepOf(spr, var.id)
  local moved = P.leaveMemory(spr, step, true)
  eq("locks: after an undo the person stays on the option layer they chose",
    { moved, app.layer == option }, { false, true })
end)

-- 15g. The shared folder after a crash, jobs nobody posted, and folders BitBrain made --------------
section("exchange: crashes, jobs nobody posted and folders BitBrain made", function()
  local function modules(preferences)
    local Xn = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)("exchange")
    Xn.setup({ preferences = preferences, path = ext }, ext)
    return Xn
  end
  local function copy(t)
    local o = {}
    for k, v in pairs(t) do o[k] = v end
    return o
  end
  local function place(name)
    local dir = inRoot("exchange-crash", name)
    fs.makeAllDirectories(dir)
    return dir
  end
  local function job(dir, id, name) return fs.joinPath(dir, "jobs", id, name) end
  local function statusOf(dir) return readJson(fs.joinPath(dir, "status.json")).waiting end
  local REPLY = json.encode({ options = { { label = "mug", frames = { box(4, 5, 10, 12, "B") } } } })

  -- A piece to raise requests for, saved so that it can be closed and opened again.
  local spr = newSprite(HEX)
  local session = must(P.start(spr, { subject = "a mug", style = "" })).session
  local work = app.params.work
  if not work or work == "" then work = inRoot("e2e-files") end
  fs.makeAllDirectories(work)
  local file = fs.joinPath(work, "crash.aseprite")
  spr:saveAs(file)
  local function request()
    return { width = W, height = H, stage = "colour", palette = PAIRS, session = session, step = "colour" }
  end

  -- Aseprite stopped without saving its preferences right after the first
  -- connect, and the person connects the same folder again: the request that
  -- was out is closed, and the window tells the person to ask again.
  local function closedAsLost(events, dir, id, X)
    return #events == 1 and events[1].kind == "problem" and has(events[1].message, "Ask for it again")
      and X.waiting() == nil and statusOf(dir) == false and fs.isFile(job(dir, id, "reply.json"))
      and has(slurp(job(dir, id, "result.md")) or "", "CLOSED: Aseprite did not keep the details of this request")
  end
  local dir = place("reconnect")
  local Xa = modules({})
  must(Xa.connect(dir))
  local id = must(Xa.post(request()))
  local Xb = modules({})
  must(Xb.connect(dir))
  spit(job(dir, id, "reply.json"), REPLY)
  local events = Xb.poll()
  check("crash: connecting the same folder again closes the request the preferences did not keep",
    closedAsLost(events, dir, id, Xb), { events, Xb.waiting(), statusOf(dir) })
  check("crash: and it is not taken up later either", #Xb.poll() == 0 and fs.isFile(job(dir, id, "reply.json")))

  -- A job the extension never posted, put in the folder and named in
  -- status.json while Aseprite was closed, is not taken up.
  local forged, kept = place("forged"), {}
  local Xe = modules(kept)
  must(Xe.connect(forged))
  local real = must(Xe.post(request()))
  Xe.cancel()
  local function forge(name, otherSession)
    fs.makeAllDirectories(fs.joinPath(forged, "jobs", name))
    local function plain(s) return (s:gsub("%p", "%%%0")) end
    local text = slurp(job(forged, real, "request.json")):gsub(plain(real), name)
    if otherSession then text = text:gsub(plain(session), "someone-else") end
    spit(job(forged, name, "request.json"), text)
    spit(job(forged, name, "reply.json"), REPLY)
    local status = readJson(fs.joinPath(forged, "status.json"))
    status.waiting, status.request = name, "jobs/" .. name .. "/request.md"
    spit(fs.joinPath(forged, "status.json"), json.encode(status))
    local Xf = modules(copy(kept))
    return Xf.poll(), Xf
  end
  -- Each is closed like a request the preferences did not keep, and never taken up.
  for _, case in ipairs({ { "0001-shape" }, { "0050-colour", true }, { "0049-colour" } }) do
    local polled, Xf = forge(case[1], case[2])
    check("forged: " .. case[1] .. " is not taken up, and status.json is put right",
      closedAsLost(polled, forged, case[1], Xf), { polled, statusOf(forged) })
  end
  spr:close()

  -- A folder BitBrain made whose status.json was deleted is still its own.
  local made = place("made")
  local Xg = modules({})
  must(Xg.connect(made))
  must(Xg.practice())
  Xg.disconnect()
  os.remove(fs.joinPath(made, "status.json"))
  local ok, why = modules({}).connect(made)
  check("connect: a folder BitBrain made connects again after its status.json was deleted", ok == true, why)
  os.remove(fs.joinPath(made, "status.json"))
  spit(fs.joinPath(made, "jobs", "notes.txt"), "mine\n")
  ok, why = modules({}).connect(made)
  check("connect: but not when its jobs folder holds something else",
    ok == nil and has(why, "a folder named jobs with files in it"), why)

  -- A refusal names everything it found, and calls a file a file.
  local theirs = place("theirs")
  fs.makeAllDirectories(fs.joinPath(theirs, "prompts"))
  spit(fs.joinPath(theirs, "prompts", "intro.md"), "MY OWN INTRO\n")
  spit(fs.joinPath(theirs, "jobs"), "a file of mine\n")
  spit(fs.joinPath(theirs, "ask.json"), '{"note": "mine"}')
  ok, why = modules({}).connect(theirs)
  check("connect: a refusal names everything found, and calls a file a file",
    ok == nil and has(why, "a file named ask.json, a folder named prompts with files in it and a file named jobs")
      and not has(why, "did not make"), why)
end)

section("window: hidden layers, news of options and steady rows", function()
  local folder = inRoot("window-steady")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw = imp("ui"), imp("files")
  Fw.clipGet = function() return "" end
  Fw.clipSet = function() return true end
  UI.setup({ preferences = {}, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end })
  must(UI.act("connect", { folder = folder }))
  local hooks = UI.testHooks
  local layout = hooks.layout
  local function rows(text) return #hooks.wrap(text, layout.line) end
  local function shows(spr)
    return { C.layer(spr, "shape").isVisible, C.layer(spr, "colour").isVisible, C.layer(spr, "art").isVisible }
  end
  -- Every model looked at: the second button's row is kept while a step is on screen.
  local seen, unsteady = {}, {}
  local function look()
    local m = UI.model()
    seen[#seen + 1] = m
    local v = hooks.shown and hooks.shown(m) or {}
    if m.mode == "work" and not v.second then unsteady[#unsteady + 1] = m.main.text .. " / " .. m.hint end
    return m
  end

  must(UI.act("new", { subject = "a paper lantern", w = W, h = H }))
  local spr = app.sprite
  local m = look()
  local secondOf = hooks.second or function() end
  local face = { secondOf(m) }
  eq("steady: on an empty step the second button keeps its row, blank and grayed out",
    { m.second, face }, { false, { " ", false } })
  draw(spr, C.layer(spr, "shape"), 1, { { 3, 3, DARK } })
  m = look()
  face = { secondOf(m) }
  eq("steady: with a drawing it offers Ask for changes in the same row", face, { "Ask for changes", true })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "colour"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))
  look()
  draw(spr, C.layer(spr, "art"), 1, { { 4, 4, HAND } })
  look()
  must(UI.act("ask", { note = "", count = 1 }))
  look()
  must(UI.act("cancel"))

  -- Options on screen in one file are no news, in that file or in another.
  must(UI.act("ask", { note = "", count = 1 }))
  local job = look().waiting
  spit(fs.joinPath(folder, "jobs", job, "reply.json"), json.encode({ options = { { label = "x", frames = { "keep" } } } }))
  UI.tick()
  look()
  must(UI.act("show"))
  look()
  must(UI.act("step", { id = "shape" }))
  m = look()
  check("news: options already on screen are not announced from another step",
    not has(m.hint, "ready to show") and not has(m.hint, "options ready"), m.hint)
  must(UI.act("step", { id = "detail" }))
  local plain = Sprite(8, 8, ColorMode.RGB)
  app.sprite = plain
  m = look()
  check("news: nor from another open file", not has(m.hint, "another open file"), m.hint)
  plain:close()
  app.sprite = spr
  app.undo() -- Show options: the options wait unseen again
  must(UI.act("step", { id = "shape" }))
  m = look()
  check("news: once unseen again, they are announced", has(m.hint, "Options for 'Detail' are ready"), m.hint)
  must(UI.act("step", { id = "detail" }))
  must(UI.act("discard"))
  must(UI.act("approve"))

  -- A layer the person hid with its eye icon stays hidden when the file is opened again.
  must(UI.act("addMotion", { text = "swaying back and forth in the wind", from = "detail", frames = 2 }))
  local motId = look().active
  C.layer(spr, "colour").isVisible = false
  local work = app.params.work
  if not work or work == "" then work = inRoot("e2e-files") end
  fs.makeAllDirectories(work)
  local file = fs.joinPath(work, "steady.aseprite")
  spr:saveAs(file)
  spr:close()
  spr = must(app.open(file), "the saved file could not be opened")
  app.sprite = spr
  m = look()
  eq("hidden: a reopened file keeps the layer the person hid, on the file's own step",
    { m.active, shows(spr) }, { motId, { true, false, true } })
  C.layer(spr, "colour").isVisible = true

  -- Names cut so that every hint keeps to its rows: titles, tags and blocked steps.
  local hints = {}
  local function hint(label)
    local text = look().hint
    hints[#hints + 1] = label .. ": " .. text
    return text
  end
  local tag = C.tag(spr, S.step(S.load(spr), motId).tag)
  app.transaction("Lose the motion's tag", function() spr:deleteTag(tag) end)
  check("rows: a lost tag is named", has(hint("lost tag"), "is gone from the timeline"), hints[#hints])
  app.undo()
  app.transaction("Drag the motion's tag", function() C.tag(spr, S.step(S.load(spr), motId).tag).fromFrame = 1 end)
  check("rows: an overlapping tag is named", has(hint("overlap"), "overlaps"), hints[#hints])
  app.undo()
  for _, title in ipairs({ "wwwwwww wwwwww www ww wwwwwwwwwwwwwww", string.rep("w", 40),
                           "a b c d e f g h i j k l m n o p q r s" }) do
    must(UI.act("step", { id = "detail" }))
    must(UI.act("addVariation", { text = title }))
    local var = look().active
    local frame = C.frames(spr, S.step(S.load(spr), var))[1]
    draw(spr, C.layer(spr, "art"), frame, { { 5, 5, DARK } })
    must(UI.act("approve"))
    must(UI.act("addMotion", { text = title, from = var, frames = 2 }))
    local motion = look().active
    hint("motion")
    must(UI.act("step", { id = var }))
    must(UI.act("reopen"))
    must(UI.act("step", { id = motion }))
    check("rows: a blocked step names the one it starts from", has(hint("blocked"), "first: this step starts"),
      hints[#hints])
    must(UI.act("step", { id = var }))
    must(UI.act("approve"))
    draw(spr, C.layer(spr, "art"), frame, { { 6, 6, DARK } })
    check("rows: an approved step that changed is named", has(hint("changed"), "changed after you approved"),
      hints[#hints])
    must(UI.act("keepEdits"))
    local motionTag = C.tag(spr, S.step(S.load(spr), motion).tag)
    app.transaction("Lose a sibling's tag", function() spr:deleteTag(C.tag(spr, S.step(S.load(spr), motId).tag)) end)
    must(UI.act("step", { id = motion }))
    check("rows: a sibling's lost tag is named", has(hint("sibling"), "of another step is gone"), hints[#hints])
    app.undo()
    check("rows: (the motion's own tag is still there)", motionTag ~= nil)
    -- The variation's tag made again on a new frame and the motion's tag made
    -- again over its real frame: the step's name keeps enough characters to
    -- say which step it is (16, as in the status), within the hint's rows.
    app.transaction("Cover the variation's frame", function()
      local last = #spr.frames
      spr:newEmptyFrame(last + 1)
      for _, again in ipairs({ { var, last + 1 }, { motion, frame } }) do
        local t = C.tag(spr, S.step(S.load(spr), again[1]).tag)
        local tname = t.name
        spr:deleteTag(t)
        spr:newTag(again[2], again[2]).name = tname
      end
    end)
    local shown = S.title(S.step(S.load(spr), var))
    check("rows: a tag over an approved frame names that step with at least 16 characters",
      has(hint("owner"), "covers the approved drawing of '" .. shown:sub(1, 12)), hints[#hints])
    app.undo()
  end
  local over = {}
  for _, text in ipairs(hints) do
    if rows(text:match("^[^:]+: (.*)$")) > layout.hint then over[#over + 1] = text end
  end
  for _, seenModel in ipairs(seen) do
    if rows(seenModel.hint) > layout.hint then over[#over + 1] = seenModel.hint end
  end
  check("rows: every hint in this section fits " .. layout.hint .. " rows", #over == 0, over)
  check("steady: every step on screen kept the second button's row", #unsteady == 0, unsteady)
  must(UI.act("disconnect"))
  spr:close()
end)

section("integrate: a tag over another step's approved frame, in the window", function()
  local folder = inRoot("window-integrate-owner")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw = imp("ui"), imp("files")
  Fw.clipGet = function() return "" end
  Fw.clipSet = function() return true end
  UI.setup({ preferences = {}, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end })
  local layout = UI.testHooks.layout
  local function rows(text) return #UI.testHooks.wrap(text, layout.line) end
  must(UI.act("connect", { folder = folder }))
  must(UI.act("new", { subject = "a paper lantern", w = W, h = H }))
  local spr = app.sprite
  draw(spr, C.layer(spr, "shape"), 1, { { 3, 3, DARK } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "colour"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "art"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))
  must(UI.act("addMotion", { text = "a slow sway", from = "detail", frames = 2 }))
  local mot = UI.model().active
  local tag = C.tag(spr, S.step(piece(spr), mot).tag)
  -- The still's tag made again on a new frame, the motion's tag stretched over
  -- the real still: no two tags overlap, and none is gone.
  inTransaction(spr, "Make the still's tag again elsewhere", function()
    spr:newEmptyFrame(#spr.frames + 1)
    tag.toFrame = 3
    spr:deleteTag(C.tag(spr, "Still"))
    spr:newTag(4, 4).name = "Still"
    tag.fromFrame = 1
  end)
  local hint = UI.model().hint
  check("integrate: the hint says the tag covers the approved drawing, and of which step",
    has(hint, "approved drawing of 'Detail'") and has(hint, "'a-slow-sway'") and not has(hint, "overlaps"), hint)
  check("integrate: and it fits the hint's rows", rows(hint) <= layout.hint, hint)
  local removed, why = UI.act("remove")
  check("integrate: a refused action says why within the status rows",
    removed == nil and has(why, "Detail") and has(why, "Edit > Undo") and rows(why) <= layout.status, why)
  app.undo()
  -- The still's tag deleted: the refusal names that tag within the status rows too.
  inTransaction(spr, "Lose the still's tag", function()
    spr:deleteTag(C.tag(spr, "Still"))
    tag.fromFrame = 1
  end)
  removed, why = UI.act("remove")
  check("integrate: a refusal for a neighbor's lost tag fits the status rows",
    removed == nil and has(why, "'Still'") and has(why, "Detail") and has(why, "Edit > Undo")
      and rows(why) <= layout.status, why)
  app.undo()
  must(UI.act("disconnect"))
  spr:close()
end)

section("core: removing a step never deletes approved work on another layer", function()
  -- Detail reopened, the still's tag made again on a blank frame and a
  -- motion's tag stretched over the real still: frame 1 still holds the
  -- approved shape and color, which a removal would delete with the frame.
  local function stretchOverStill(spr, mot)
    inTransaction(spr, "Move the still and stretch the motion", function()
      spr:newEmptyFrame(#spr.frames + 1)
      local t = C.tag(spr, mot.tag)
      t.toFrame = 3
      spr:deleteTag(C.tag(spr, "Still"))
      spr:newTag(4, 4).name = "Still"
      t.fromFrame = 1
    end)
  end
  local function setUp(unmarked)
    local spr = fullStill()
    local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 2))
    local st = piece(spr)
    must(P.reopen(spr, st, S.step(st, "detail")))
    -- Shape and color as approved before marks were kept.
    if unmarked then
      inTransaction(spr, "Forget the marks", function()
        for _, role in ipairs({ "shape", "colour" }) do spr:deleteLayer(C.layer(spr, "mem:approvedframes:" .. role)) end
      end)
    end
    stretchOverStill(spr, mot)
    return spr, mot
  end
  for _, unmarked in ipairs({ false, true }) do
    local spr, mot = setUp(unmarked)
    local shape, colour = C.layer(spr, "shape"), C.layer(spr, "colour")
    local before = { #spr.frames, rowsOf(spr, shape, 1), rowsOf(spr, colour, 1) }
    local step, st = stepOf(spr, mot.id)
    local removed, why = P.removeStep(spr, st, step)
    st = piece(spr)
    local label = unmarked and " (approved before marks were kept)" or ""
    eq("remove: refused over a frame holding approved shape and color" .. label,
      { removed, #spr.frames, rowsOf(spr, shape, 1), rowsOf(spr, colour, 1), S.step(st, "shape").status,
        S.step(st, "colour").status, S.step(st, mot.id) ~= nil },
      { nil, before[1], before[2], before[3], "approved", "approved", true })
    check("remove: the refusal names the approved step, the tag and Edit > Undo" .. label,
      has(why, "Shape") and has(why, "'a-slow-sway'") and has(why, "Edit > Undo"), why)
    -- Moved back off the still, the motion can be removed.
    inTransaction(spr, "Move the motion back", function() C.tag(spr, mot.tag).fromFrame = 2 end)
    step, st = stepOf(spr, mot.id)
    check("remove: with its tag off the still, the motion is removed" .. label,
      P.removeStep(spr, st, step) == true and difference(rowsOf(spr, shape, 1), before[2]) == nil
        and #spr.frames == before[1] - 2)
    spr:close()
  end

  -- A variation's tag made again on a new frame and a never-approved motion's
  -- tag stretched over its real frame. Removing the motion is refused when the
  -- variation was approved before marks were kept (the motion has no marks,
  -- so the approved copy there cannot be its own), and when the variation was
  -- reopened (it keeps its marks, and its draft is the person's work).
  for _, case in ipairs({ "unmarked", "reopened" }) do
    local spr = quickStill()
    local art = C.layer(spr, "art")
    local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
    paint(spr, art, 2, box(4, 4, 10, 10, "E"))
    must(approve(spr, var.id))
    if case == "reopened" then
      local st = piece(spr)
      must(P.reopen(spr, st, S.step(st, var.id)))
      paint(spr, art, 2, box(5, 5, 9, 9, "A"))
    end
    local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 2))
    if case == "unmarked" then
      inTransaction(spr, "Forget the marks", function() spr:deleteLayer(C.layer(spr, "mem:approvedframes:art")) end)
    end
    inTransaction(spr, "Move the variation and stretch the motion", function()
      spr:newEmptyFrame(#spr.frames + 1)
      local t = C.tag(spr, mot.tag)
      t.toFrame = 4
      spr:deleteTag(C.tag(spr, var.tag))
      spr:newTag(5, 5).name = var.tag
      t.fromFrame = 2
    end)
    local drawn, count = rowsOf(spr, art, 2), #spr.frames
    local step, st = stepOf(spr, mot.id)
    local removed, why = P.removeStep(spr, st, step)
    eq("remove: refused over a variation's frame (" .. case .. ")",
      { removed, #spr.frames, difference(rowsOf(spr, art, 2), drawn) == nil, S.step(piece(spr), mot.id) ~= nil },
      { nil, count, true, true })
    local named = case == "reopened" and has(why, "delete the drawing of Variation: with a blue ribbon on frame 2")
      or case == "unmarked" and has(why, "delete the approved") and has(why, "on frame 2")
    check("remove: the refusal says what would be deleted, and where (" .. case .. ")",
      named and has(why, "'a-slow-sway'") and has(why, "Edit > Undo"), why)
    inTransaction(spr, "Move the motion back", function() C.tag(spr, mot.tag).fromFrame = 3 end)
    step, st = stepOf(spr, mot.id)
    check("remove: with its tag off that frame, the motion is removed (" .. case .. ")",
      P.removeStep(spr, st, step) == true and difference(rowsOf(spr, art, 2), drawn) == nil)
    spr:close()
  end

  -- The window's owner of a step's frames is the one frameList names: a copy
  -- of a mark made with New Frame does not count while the tag covers the real frame.
  local spr = quickStill()
  local art = C.layer(spr, "art")
  local var = must(P.addVariation(spr, piece(spr), "with a blue ribbon"))
  paint(spr, art, 2, box(4, 4, 10, 10, "E"))
  must(approve(spr, var.id))
  local mot = must(P.addMotion(spr, piece(spr), "a slow sway", "detail", 2))
  app.sprite = spr
  app.frame = spr.frames[2]
  inTransaction(spr, "Copy the variation's frame", function() spr:newFrame(2) end)
  inTransaction(spr, "Keep the variation on one frame", function()
    local t = C.tag(spr, var.tag)
    t.fromFrame, t.toFrame = 2, 2
  end)
  local st = piece(spr)
  local owner, at = P.approvedOwner(spr, st, S.step(st, mot.id), { 3, 1 })
  eq("owner: a copied mark is passed over for the real mark after it", { owner and owner.id, at }, { "detail", 1 })
  inTransaction(spr, "Stretch the motion over the copy", function() C.tag(spr, mot.tag).fromFrame = 3 end)
  st = piece(spr)
  owner = P.approvedOwner(spr, st, S.step(st, mot.id))
  local frames = P.frames(spr, S.step(st, mot.id))
  eq("owner: no owner where frameList refuses nothing", { owner, frames and #frames }, { nil, 3 })
  app.undo()

  -- While the variation's tag is lost, a stroke on the copy is not flagged
  -- as a change to approved work (it could not be put back); with the tag
  -- back the copy is not the variation's, so it is not flagged either.
  inTransaction(spr, "Lose the variation's tag", function() spr:deleteTag(C.tag(spr, var.tag)) end)
  draw(spr, art, 3, { { 1, 1, HAND } })
  st = piece(spr)
  local lost = #P.integrity(spr, st)
  local _, whyLost = P.frames(spr, S.step(st, var.id))
  inTransaction(spr, "Put the tag back", function() spr:newTag(2, 2).name = var.tag end)
  eq("integrity: a stroke on a copied frame is not offered for putting back",
    { lost, has(whyLost, "'" .. var.tag .. "' is gone"), #P.integrity(spr, piece(spr)) }, { 0, true, 0 })
  spr:close()
end)

-- 15h. A restart or a crash; jobs brought back; a copied playbook is not BitBrain's folder -------
section("exchange: a restart, a crash, jobs brought back, and a copied playbook", function()
  local function modules(preferences)
    local Xn = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)("exchange")
    Xn.setup({ preferences = preferences, path = ext }, ext)
    return Xn
  end
  local function copy(t)
    local o = {}
    for k, v in pairs(t) do o[k] = v end
    return o
  end
  local function place(name)
    local dir = inRoot("exchange-close", name)
    fs.makeAllDirectories(dir)
    return dir
  end
  local function job(dir, id, name) return fs.joinPath(dir, "jobs", id, name) end
  local function statusOf(dir) return readJson(fs.joinPath(dir, "status.json")).waiting end
  local REPLY = json.encode({ options = { { label = "mug", frames = { box(4, 5, 10, 12, "B") } } } })
  local spr = newSprite(HEX)
  local session = must(P.start(spr, { subject = "a mug", style = "" })).session
  local function request()
    return { width = W, height = H, stage = "colour", palette = PAIRS, session = session, step = "colour" }
  end
  local function taken(events)
    for _, ev in ipairs(events) do
      if ev.kind == "reply" then return true end
    end
    return false
  end
  local function point(dir, id)
    local status = readJson(fs.joinPath(dir, "status.json"))
    status.waiting, status.request = id, "jobs/" .. id .. "/request.md"
    spit(fs.joinPath(dir, "status.json"), json.encode(status))
  end

  -- Nothing is kept outside the shared folder: only bb/files.lua names Aseprite's
  -- own settings folder, for the API key's passing files in bitbrain-private.
  local named = {}
  local sources = { fs.joinPath(ext, "plugin.lua") }
  for _, name in ipairs(fs.listFiles(fs.joinPath(ext, "bb"))) do
    if name:match("%.lua$") then sources[#sources + 1] = fs.joinPath(ext, "bb", name) end
  end
  for _, path in ipairs(sources) do
    if has(slurp(path) or "", "userConfigPath") then named[#named + 1] = path end
  end
  check("restart: no file of the extension but files.lua names Aseprite's settings folder",
    #named == 1 and named[1]:match("files%.lua$") ~= nil
      and has(slurp(fs.joinPath(ext, "bb", "files.lua")), '"bitbrain-private"'), named)

  -- After a restart the assistant made a job of its own: the newest in jobs/,
  -- numbered above every number remembered, copied from a real request.json
  -- with only the id changed, for the open piece. It is not taken up.
  local clean, kept = place("clean"), {}
  local Xa = modules(kept)
  must(Xa.connect(clean))
  local real = must(Xa.post(request()))
  spit(job(clean, real, "reply.json"), REPLY)
  must(accepted(Xa.poll(), real, 1))
  local cancelled = must(Xa.post(request()))
  Xa.cancel()
  local forged = "0003-colour"
  fs.makeAllDirectories(fs.joinPath(clean, "jobs", forged))
  spit(job(clean, forged, "request.json"), (slurp(job(clean, real, "request.json")):gsub(real:gsub("%p", "%%%0"), forged)))
  spit(job(clean, forged, "request.md"), "a copy\n")
  spit(job(clean, forged, "reply.json"), REPLY)
  point(clean, forged)
  local Xb = modules(copy(kept))
  local events = Xb.poll()
  check("restart: a job the preferences do not remember as waiting is not taken up",
    not taken(events) and Xb.waiting() == nil and statusOf(clean) == false and fs.isFile(job(clean, forged, "reply.json")),
    { events, Xb.waiting(), statusOf(clean) })

  -- The answered job and the canceled one brought back: result.md and the
  -- replies deleted, a new reply, and status.json naming the job.
  local function revive(id, label)
    for _, name in ipairs(fs.listFiles(fs.joinPath(clean, "jobs", id))) do
      if name:match("^reply") or name == "result.md" then os.remove(job(clean, id, name)) end
    end
    spit(job(clean, id, "reply.json"), json.encode({ options = { { label = label, frames = { box(4, 5, 10, 12, "B") } } } }))
    point(clean, id)
  end
  for _, id in ipairs({ real, cancelled }) do
    revive(id, "revived")
    local Xr = modules(copy(kept))
    events = Xr.poll()
    check("done: " .. id .. ", answered or closed, is not taken up when brought back",
      not taken(events) and Xr.waiting() == nil and statusOf(clean) == false and Xr.ready(id) == nil
        and fs.isFile(job(clean, id, "reply.json")), { events, Xr.waiting(), statusOf(clean) })
    -- Even with the preferences naming it as waiting (they never do once it is finished).
    revive(id, "revived")
    local named = copy(kept)
    named.waiting = id
    Xr = modules(named)
    events = Xr.poll()
    check("done: nor when the preferences still name " .. id .. " as waiting",
      not taken(events) and Xr.waiting() == nil and fs.isFile(job(clean, id, "reply.json")), events)
  end
  -- A closed job's folder given a reply.1.json and no result.md offers no options;
  -- an answered job's offers the reply that was accepted, not a newer one.
  local closedJob = must(Xa.post(request()))
  Xa.cancel()
  os.remove(job(clean, closedJob, "result.md"))
  spit(job(clean, closedJob, "reply.1.json"), REPLY)
  local answered = must(Xa.post(request()))
  spit(job(clean, answered, "reply.json"), json.encode({ options = { { label = "first", frames = { box(4, 5, 10, 12, "B") } } } }))
  must(accepted(Xa.poll(), answered, 1))
  os.remove(job(clean, answered, "result.md"))
  spit(job(clean, answered, "reply.2.json"), json.encode({ options = { { label = "second", frames = { box(4, 5, 10, 12, "B") } } } }))
  local Xs = modules(copy(kept))
  local again = Xs.ready(answered)
  eq("done: after a restart a closed job offers nothing, and an answered one only the reply accepted",
    { Xs.ready(closedJob) == nil, again and again.options[1].label }, { true, "first" })

  -- A crash: the preferences on disk are those of the last proper close and
  -- do not know the request posted since. It is closed, and the window says
  -- to ask again; the request they remember as waiting is still waited for.
  local crash, before = place("crash"), {}
  must(modules(before).connect(crash))
  local onDisk = copy(before)
  local id = must(modules(copy(onDisk)).post(request()))
  spit(job(crash, id, "reply.json"), REPLY)
  local Xe = modules(copy(onDisk))
  events = Xe.poll()
  check("crash: the request the preferences did not keep is closed, and the window says to ask again",
    not taken(events) and #events == 1 and events[1].kind == "problem" and has(events[1].message, "Ask for it again")
      and has(slurp(job(crash, id, "result.md")) or "", "CLOSED: Aseprite did not keep the details of this request")
      and statusOf(crash) == false and Xe.waiting() == nil, { events, slurp(job(crash, id, "result.md")) })
  local saved = {}
  local Xg = modules(saved)
  must(Xg.connect(place("remembered")))
  local waitingId = must(Xg.post(request()))
  spit(job(inRoot("exchange-close", "remembered"), waitingId, "reply.json"), REPLY)
  check("restart: the request the preferences remember as waiting is still taken up",
    accepted(modules(copy(saved)).poll(), waitingId, 1))
  spr:close()

  -- A person's own project with the playbook copied in as AGENTS.md (as
  -- docs/PORTING.md suggests), their own prompts/ and an ask.json is theirs.
  local theirs = place("playbook")
  spit(fs.joinPath(theirs, "AGENTS.md"), slurp(fs.joinPath(ext, "assistant", "PLAYBOOK.md")))
  fs.makeAllDirectories(fs.joinPath(theirs, "prompts"))
  spit(fs.joinPath(theirs, "prompts", "intro.md"), "MY OWN INTRO\n")
  spit(fs.joinPath(theirs, "ask.json"), '{"note": "mine"}')
  local ok, why = modules({}).connect(theirs)
  check("connect: a copied playbook does not make a person's folder BitBrain's",
    ok == nil and has(why, "a file named ask.json and a folder named prompts with files in it")
      and fs.isFile(fs.joinPath(theirs, "ask.json")) and not fs.isFile(fs.joinPath(theirs, "status.json")), why)
  fs.makeAllDirectories(fs.joinPath(theirs, "jobs", "0001-colour"))
  ok, why = modules({}).connect(theirs)
  check("connect: nor does an empty job folder beside it", ok == nil and has(why, "a file named ask.json"), why)
  check("connect: the refusal says what the jobs folder holds", has(why, "a folder named jobs with an empty folder in it"), why)

  -- A person's own ask-result.md is theirs: BitBrain would overwrite and delete it.
  local answers = place("ask-result")
  spit(fs.joinPath(answers, "ask-result.md"), "my own notes\n")
  ok, why = modules({}).connect(answers)
  check("connect: a person's own ask-result.md is refused and left alone",
    ok == nil and has(why, "a file named ask-result.md") and slurp(fs.joinPath(answers, "ask-result.md")) == "my own notes\n", why)

  -- An adapted copy of the playbook (its first line kept, the person's notes
  -- below) in their own project is theirs, and is not overwritten.
  local PLAYBOOK = slurp(fs.joinPath(ext, "assistant", "PLAYBOOK.md"))
  local function adapt(text) return (text:gsub("\n", "\n<!-- our own notes: always use 8 colors -->\n", 1)) end
  local project = place("adapted")
  spit(fs.joinPath(project, "AGENTS.md"), adapt(PLAYBOOK))
  spit(fs.joinPath(project, "CLAUDE.md"), "@AGENTS.md\n")
  ok, why = modules({}).connect(project)
  check("connect: an adapted copy of the playbook is refused and left as it was",
    ok == nil and has(why, "a file named AGENTS.md that BitBrain did not write")
      and slurp(fs.joinPath(project, "AGENTS.md")) == adapt(PLAYBOOK), why)

  -- After an update, AGENTS.md is written again only when it is exactly the
  -- text BitBrain wrote, or when BitBrain's status.json vouches for it and its
  -- first line is BitBrain's. The update is a stand-in extension folder whose
  -- playbook is new.
  local newer = inRoot("exchange-close", "newer-extension")
  fs.makeAllDirectories(fs.joinPath(newer, "assistant"))
  local NEW = "# BitBrain: instructions for the drawing assistant\n\nA newer playbook.\n"
  spit(fs.joinPath(newer, "assistant", "PLAYBOOK.md"), NEW)
  local function updated(name, change, keepStatus)
    local dir = place(name)
    local p = {}
    must(modules(p).connect(dir))
    local agents = fs.joinPath(dir, "AGENTS.md")
    spit(agents, change(slurp(agents)))
    if not keepStatus then os.remove(fs.joinPath(dir, "status.json")) end
    p.version = "0.0.1"
    local Xu = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)("exchange")
    Xu.setup({ preferences = p, path = newer }, newer)
    Xu.poll()
    return slurp(agents) == NEW
  end
  local function same(text) return text end
  eq("refresh: AGENTS.md as BitBrain wrote it is written again, with or without status.json; "
      .. "an adapted one never, even beside BitBrain's status.json",
    { updated("as-written", same, false), updated("as-written-status", same, true),
      updated("adapted-status", adapt, true), updated("adapted-alone", adapt, false) },
    { true, true, false, false })
  check("refresh: the adapted one is left alone and the playbook is put beside it",
    slurp(fs.joinPath(place("adapted-status"), "AGENTS.md")) == adapt(PLAYBOOK)
      and slurp(fs.joinPath(place("adapted-status"), "BITBRAIN-PLAYBOOK.md")) == NEW)

  -- A loader of its own, so that the test can reach the files module the
  -- exchange uses.
  local function both(preferences, extension)
    local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
    local Xn, Fn = imp("exchange"), imp("files")
    Xn.setup({ preferences = preferences, path = extension or ext }, extension or ext)
    return Xn, Fn
  end
  local function done(p) return G.decode(p.done or "{}") or {} end
  local function shapeRequest()
    local r = request()
    r.stage, r.step = "shape", "shape"
    return r
  end

  -- Every way a job ends is written down in prefs.done, so that nothing found
  -- in its folder later brings it back.
  local ends, pe = place("ends"), {}
  local Xd, Fd = both(pe)
  must(Xd.connect(ends))
  local replaced = must(Xd.post(request()))
  local canceledJob = must(Xd.post(request()))
  Xd.cancel()
  local busyJob = must(Xd.post(request()))
  Fd.busy = true
  Xd.cancel()
  Fd.busy = false
  local answeredJob = must(Xd.post(request()))
  spit(job(ends, answeredJob, "reply.json"), REPLY)
  must(accepted(Xd.poll(), answeredJob, 1))
  local leftJob = must(Xd.post(request()))
  Xd.disconnect()
  local d = done(pe)
  eq("done: a job replaced, canceled, canceled while Aseprite was busy, accepted or left by disconnecting is noted",
    { d[replaced], d[canceledJob], d[busyJob], d[answeredJob], d[leftJob] }, { 0, 0, 0, 1, 0 })

  -- A request lost in a crash is noted too once it is closed: deleting the
  -- CLOSED verdict and writing a reply does not bring it back.
  local lostDir, pl = place("lost-noted"), {}
  must(modules(pl).connect(lostDir))
  local onDiskL = copy(pl)
  local lostId = must(modules(copy(onDiskL)).post(request()))
  local after = copy(onDiskL)
  local Xl = modules(after)
  events = Xl.poll()
  check("crash: the lost request is noted as closed in the preferences",
    #events == 1 and events[1].lost == lostId and done(after)[lostId] == 0, { events, after.done })
  os.remove(job(lostDir, lostId, "result.md"))
  spit(job(lostDir, lostId, "reply.1.json"), REPLY)
  local Xl2 = modules(copy(after))
  events = Xl2.poll()
  check("crash: and a reply written to it later offers nothing after the next start",
    not taken(events) and Xl2.ready(lostId) == nil and Xl2.waiting() == nil, events)

  -- The first action after a start may be a post (Ask from the menu, or
  -- before the first tick): the lost request is closed first all the same.
  local postFirst, pp = place("post-first"), {}
  must(modules(pp).connect(postFirst))
  local onDiskP = copy(pp)
  local lostP = must(modules(copy(onDiskP)).post(request()))
  local afterP = copy(onDiskP)
  local Xp = modules(afterP)
  local newerId = must(Xp.post(shapeRequest()))
  events = Xp.poll()
  check("crash: a post as the first action closes the lost request first",
    has(slurp(job(postFirst, lostP, "result.md")) or "", "CLOSED: Aseprite did not keep the details of this request")
      and done(afterP)[lostP] == 0 and statusOf(postFirst) == newerId and Xp.waiting() == newerId
      and #events == 1 and events[1].lost == lostP, { events, slurp(job(postFirst, lostP, "result.md")) })
  -- Asked again for the same step: the person has nothing more to be told.
  local sameStep, ps = place("post-first-same"), {}
  must(modules(ps).connect(sameStep))
  local onDiskS = copy(ps)
  local lostS = must(modules(copy(onDiskS)).post(request()))
  local Xss = modules(copy(onDiskS))
  must(Xss.post(request()))
  events = Xss.poll()
  check("crash: asked again for the same step, the lost one is closed without a word",
    #events == 0 and has(slurp(job(sameStep, lostS, "result.md")) or "", "CLOSED: Aseprite did not keep"), events)

  -- A status.json that cannot be read for a moment: the first look is tried
  -- again by the next action, and nothing is posted over it meanwhile.
  local held, ph = place("held"), {}
  must(modules(ph).connect(held))
  local onDiskH = copy(ph)
  local lostH = must(modules(copy(onDiskH)).post(request()))
  local Xh, Fh = both(copy(onDiskH))
  local realRead, holdIt = Fh.read, true
  Fh.read = function(path, ...)
    if holdIt and path:match("status%.json$") then return nil, "the file is held by another program" end
    return realRead(path, ...)
  end
  events = Xh.poll()
  local refusedNow, whyNow = Xh.post(shapeRequest())
  check("held: while status.json cannot be read nothing is looked at or posted",
    #events == 0 and refusedNow == nil and has(whyNow, "held") and not fs.isFile(job(held, lostH, "result.md"))
      and statusOf(held) == lostH, { events, whyNow })
  holdIt = false
  events = Xh.poll()
  check("held: the next look closes the lost request",
    #events == 1 and events[1].lost == lostH and statusOf(held) == false
      and has(slurp(job(held, lostH, "result.md")) or "", "CLOSED: Aseprite did not keep"), events)

  -- After a crash the job the preferences still name as waiting may have been
  -- answered in the session that crashed: it is closed as lost, never judged again.
  local function answeredInCrash(name, change)
    local dir, pa = place(name), {}
    must(modules(pa).connect(dir))
    local id = must(modules(pa).post(request()))
    local saved = copy(pa) -- a proper close with the request waiting
    local Xc = modules(copy(saved))
    spit(job(dir, id, "reply.json"), REPLY)
    Xc.poll() -- judged; then Aseprite stops without saving its preferences
    change(dir, id)
    local afterC = copy(saved)
    local Xn = modules(afterC)
    local evs = Xn.poll()
    return not taken(evs) and #evs == 1 and evs[1].lost == id and Xn.waiting() == nil and done(afterC)[id] == 0
      and has(slurp(job(dir, id, "result.md")) or "", "CLOSED: Aseprite did not keep the details of this request")
      and statusOf(dir) == false
  end
  eq("crash: a waiting job answered in the session that crashed is closed as lost",
    { answeredInCrash("crash-accepted", function() end),
      answeredInCrash("crash-revived", function(dir, id)
        os.remove(job(dir, id, "result.md"))
        spit(job(dir, id, "reply.json"), REPLY)
      end),
      answeredInCrash("crash-reply-only", function(dir, id) os.remove(job(dir, id, "result.md")) end) },
    { true, true, true })

  -- A NOT ACCEPTED attempt the preferences know of (Aseprite closed properly
  -- after it) does not close the request: the corrected reply written while
  -- Aseprite was closed is judged as the next attempt. One judged in a session
  -- that crashed (a reply.<n>.json above the count remembered) still does.
  local BAD = json.encode({ options = { { label = "short", frames = { { "AB" } } } } })
  local function notAcceptedThenRestart(name, judgedAfterSave)
    local dir, pn = place(name), {}
    must(modules(pn).connect(dir))
    local Xw = modules(pn)
    local id = must(Xw.post(request()))
    local saved = copy(pn)
    spit(job(dir, id, "reply.json"), BAD)
    Xw.poll()
    if not judgedAfterSave then saved = copy(pn) end -- a proper close after the verdict
    spit(job(dir, id, "reply.json"), REPLY)
    local afterN = copy(saved)
    local Xn = modules(afterN)
    local evs = Xn.poll()
    return { remembered = saved.attempts, taken = taken(evs), lost = evs[1] and evs[1].lost or false,
             verdict = (slurp(job(dir, id, "result.md")) or ""):match("^[^\n]*"),
             ready = Xn.ready(id) ~= nil, done = done(afterN)[id] or false }
  end
  eq("restart: a NOT ACCEPTED attempt before a proper close leaves the request waiting; the next reply is attempt 2",
    notAcceptedThenRestart("not-accepted-closed", false),
    { remembered = 1, taken = true, lost = false, verdict = "Attempt 2: ACCEPTED", ready = true, done = 2 })
  local crashed = notAcceptedThenRestart("not-accepted-crash", true)
  eq("crash: a NOT ACCEPTED attempt judged in the session that crashed closes the request as lost",
    { crashed.remembered, crashed.taken, crashed.lost ~= false, crashed.done },
    { 0, false, true, 0 })
  -- Two NOT ACCEPTED attempts, the preferences saved after the first only.
  local twice, pt2 = place("not-accepted-twice"), {}
  must(modules(pt2).connect(twice))
  local Xt = modules(pt2)
  local idT = must(Xt.post(request()))
  spit(job(twice, idT, "reply.json"), BAD)
  Xt.poll()
  local savedT = copy(pt2)
  spit(job(twice, idT, "reply.json"), BAD)
  Xt.poll()
  spit(job(twice, idT, "reply.json"), REPLY)
  local Xt2 = modules(copy(savedT))
  events = Xt2.poll()
  check("crash: a second NOT ACCEPTED attempt the preferences do not know of closes the request as lost",
    savedT.attempts == 1 and not taken(events) and #events == 1 and events[1].lost == idT
      and fs.isFile(job(twice, idT, "reply.json")), events)

  -- While status.json cannot be read at the first look, disconnecting or
  -- connecting another folder leaves it as it is, so that the request lost in
  -- the crash is still closed when the folder is connected again.
  local function heldThen(name, leave)
    local dir, pq = place(name), {}
    must(modules(pq).connect(dir))
    local onDiskQ = copy(pq)
    local lostQ = must(modules(copy(onDiskQ)).post(request()))
    local before = slurp(fs.joinPath(dir, "status.json"))
    local afterQ = copy(onDiskQ)
    local Xq, Fq = both(afterQ)
    local realRead = Fq.read
    Fq.read = function(path, ...)
      if path:match("status%.json$") then return nil, "the file is held by another program" end
      return realRead(path, ...)
    end
    local said = leave(Xq)
    Fq.read = realRead
    local untouched = slurp(fs.joinPath(dir, "status.json")) == before
    local Xr = modules(afterQ)
    local okR = Xr.connect(dir)
    local evs = Xr.poll()
    return { said = said, untouched = untouched, connected = okR == true,
             closed = has(slurp(job(dir, lostQ, "result.md")) or "", "CLOSED: Aseprite did not keep"),
             told = #evs == 1 and evs[1].lost == lostQ, status = statusOf(dir) }
  end
  local want = { said = true, untouched = true, connected = true, closed = true, told = true, status = false }
  eq("held: disconnecting leaves status.json as it is, and the lost request is closed on connecting again",
    heldThen("held-disconnect", function(Xq) Xq.disconnect(); return true end), want)
  eq("held: so does connecting another folder",
    heldThen("held-move", function(Xq) return Xq.connect(place("held-move-other")) end), want)

  -- An adapted AGENTS.md whose status.json was deleted stays as it is at the
  -- second start too, and when the first thing done is a post.
  local function adaptedTwice(name, postFirstToo)
    local dir, pt = place(name), {}
    must(modules(pt).connect(dir))
    local agentsPath = fs.joinPath(dir, "AGENTS.md")
    spit(agentsPath, adapt(slurp(agentsPath)))
    os.remove(fs.joinPath(dir, "status.json"))
    pt.version = "0.0.1"
    local X1 = modules(pt)
    if postFirstToo then must(X1.post(request())) end
    X1.poll()
    local X2 = modules(copy(pt))
    X2.poll()
    return slurp(agentsPath) == adapt(PLAYBOOK) and slurp(fs.joinPath(dir, "BITBRAIN-PLAYBOOK.md")) == PLAYBOOK
      and readJson(fs.joinPath(dir, "status.json")).agents_kept == true
  end
  eq("refresh: an adapted AGENTS.md is kept at the second start, and when a post comes first",
    { adaptedTwice("twice", false), adaptedTwice("twice-post", true) }, { true, true })

  -- One file again, after a kept AGENTS.md: what the person does with the
  -- spare copy, and what the next start (same version) makes of it.
  local function oneFileAgain(name, act)
    local dir, po = place(name), {}
    must(modules(po).connect(dir))
    local agentsPath, sparePath = fs.joinPath(dir, "AGENTS.md"), fs.joinPath(dir, "BITBRAIN-PLAYBOOK.md")
    spit(agentsPath, adapt(slurp(agentsPath)))
    po.version = "0.0.1"
    modules(po).poll()
    assert(slurp(sparePath) == PLAYBOOK)
    act(agentsPath, sparePath)
    local Xo2 = modules(copy(po))
    Xo2.poll()
    return { agents = slurp(agentsPath), spare = fs.isFile(sparePath), kept = Xo2.agentsKept(),
             status = readJson(fs.joinPath(dir, "status.json")).agents_kept }
  end
  local NOTES = "\n## Our notes\nAlways use 8 colors.\n"
  eq("refresh: the spare renamed to AGENTS.md, notes added at the end: one file, kept as it is",
    oneFileAgain("one-file-renamed", function(agentsPath, sparePath)
      os.remove(agentsPath)
      os.rename(sparePath, agentsPath)
      spit(agentsPath, slurp(agentsPath) .. NOTES)
    end),
    { agents = PLAYBOOK .. NOTES, spare = false, kept = false, status = false })
  eq("refresh: the playbook copied into AGENTS.md with the spare left beside it: the spare is removed",
    oneFileAgain("one-file-copied", function(agentsPath) spit(agentsPath, PLAYBOOK) end),
    { agents = PLAYBOOK, spare = false, kept = false, status = false })
  local edited = oneFileAgain("one-file-spare-edited", function(agentsPath, sparePath)
    spit(agentsPath, PLAYBOOK)
    spit(sparePath, PLAYBOOK .. NOTES)
  end)
  check("refresh: a spare the person has added to is left alone",
    edited.spare == true and edited.kept == true and edited.agents == PLAYBOOK, edited)

  -- The fingerprints are kept per folder: a playbook BitBrain wrote into one
  -- folder does not make the same text in another folder its own.
  local pf = {}
  local folderA, folderB = place("print-a"), place("print-b")
  local XA = both(pf, newer)
  must(XA.connect(folderA))
  local XB = both(pf)
  must(XB.connect(folderB))
  spit(fs.joinPath(folderB, "AGENTS.md"), NEW)
  pf.version = "0.0.1"
  both(pf).poll()
  local keptB = slurp(fs.joinPath(folderB, "AGENTS.md")) == NEW
  must(both(pf).connect(folderA))
  eq("refresh: a text BitBrain wrote is known in the folder it wrote it to, and only there",
    { keptB, slurp(fs.joinPath(folderA, "AGENTS.md")) == PLAYBOOK, fs.isFile(fs.joinPath(folderA, "BITBRAIN-PLAYBOOK.md")) },
    { true, true, false })

  -- A folder from before fingerprints: an older playbook, no status.json, and
  -- fresh preferences. The requests in jobs/ show it is BitBrain's, so it
  -- connects, and its AGENTS.md is left alone.
  local older = place("before-prints")
  local OLDER = "# BitBrain: instructions for the drawing assistant\n\nAn older playbook.\n"
  local pOld = {}
  local Xo = modules(pOld)
  must(Xo.connect(older))
  must(Xo.post(request()))
  Xo.cancel()
  spit(fs.joinPath(older, "AGENTS.md"), OLDER)
  os.remove(fs.joinPath(older, "status.json"))
  local okOld, whyOld = modules({}).connect(older)
  check("connect: a folder from before fingerprints connects again; its AGENTS.md is kept, the playbook beside it",
    okOld == true and slurp(fs.joinPath(older, "AGENTS.md")) == OLDER
      and slurp(fs.joinPath(older, "BITBRAIN-PLAYBOOK.md")) == PLAYBOOK
      and readJson(fs.joinPath(older, "status.json")).playbook == "BITBRAIN-PLAYBOOK.md", whyOld)
  -- Without such requests the first line alone does not make it BitBrain's.
  local bare = place("first-line-only")
  spit(fs.joinPath(bare, "AGENTS.md"), OLDER)
  local okBare, whyBare = modules({}).connect(bare)
  check("connect: an older playbook alone is not enough",
    okBare == nil and has(whyBare, "AGENTS.md") and not fs.isFile(fs.joinPath(bare, "BITBRAIN-PLAYBOOK.md")), whyBare)

  -- The window's folder help says the person's AGENTS.md was kept.
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UIk = imp("ui")
  UIk.setup({ preferences = { root = older, connected = true, version = "0.4.1" }, path = ext,
              newCommand = function() end, newMenuGroup = function() end, newMenuSeparator = function() end })
  local helpK = UIk.testHooks.helpText()
  local UIn = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)("ui")
  UIn.setup({ preferences = { root = folderA, connected = true, version = "0.4.1" }, path = ext,
              newCommand = function() end, newMenuGroup = function() end, newMenuSeparator = function() end })
  check("window: the folder help says when the person's AGENTS.md was kept",
    has(helpK[1], "did not overwrite the AGENTS.md") and has(helpK[1], "BITBRAIN-PLAYBOOK.md")
      and not has(UIn.testHooks.helpText()[1], "BITBRAIN-PLAYBOOK.md"), helpK)
  -- To have one file again the spare is renamed, so no second copy is left,
  -- and the person's notes go at the end of AGENTS.md.
  check("window: the folder help says to rename BITBRAIN-PLAYBOOK.md to AGENTS.md and add notes at its end",
    has(helpK[1], "rename BITBRAIN-PLAYBOOK.md to AGENTS.md") and has(helpK[1], "at the end of AGENTS.md")
      and not has(helpK[1], "copy any notes of yours into BITBRAIN-PLAYBOOK.md"), helpK)
end)

section("window: a file seen for the first time; refusals within the status rows", function()
  local folder = inRoot("window-first-sight")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw = imp("ui"), imp("files")
  Fw.clipGet = function() return "" end
  Fw.clipSet = function() return true end
  UI.setup({ preferences = {}, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end })
  local layout = UI.testHooks.layout
  local function rows(text) return #UI.testHooks.wrap(text, layout.line) end
  -- Everything of the canvas the window could change: stage layers, the active layer, the frame.
  local function canvas(spr)
    return { C.layer(spr, "shape").isVisible, C.layer(spr, "colour").isVisible, C.layer(spr, "art").isVisible,
             app.layer and app.layer.name or false, app.frame and app.frame.frameNumber or false }
  end
  local function still(title)
    must(UI.act("new", { subject = title, w = W, h = H }))
    local spr = app.sprite
    draw(spr, C.layer(spr, "shape"), 1, { { 3, 3, DARK } })
    must(UI.act("approve"))
    draw(spr, C.layer(spr, "colour"), 1, { { 3, 3, HAND } })
    must(UI.act("approve"))
    draw(spr, C.layer(spr, "art"), 1, { { 3, 3, HAND } })
    must(UI.act("approve"))
    return spr
  end
  must(UI.act("connect", { folder = folder }))

  -- Color looked at, then back on a motion, where the person hides Artwork
  -- with its eye icon: the canvas now shows what Color shows.
  local spr = still("a paper lantern")
  must(UI.act("addMotion", { text = "a slow sway", from = "detail", frames = 3 }))
  local mot = UI.model().active
  must(UI.act("step", { id = "colour" }))
  must(UI.act("step", { id = mot }))
  C.layer(spr, "art").isVisible = false
  UI.model()
  local work = app.params.work
  if not work or work == "" then work = inRoot("e2e-files") end
  fs.makeAllDirectories(work)
  local file = fs.joinPath(work, "first-sight.aseprite")
  spr:saveAs(file)
  spr:close()
  spr = must(app.open(file), "the saved file could not be opened")
  app.sprite = spr
  local before = canvas(spr)
  local m = UI.model()
  eq("first sight: a reopened file's canvas is left exactly as it was (layers, active layer, frame)",
    canvas(spr), before)
  check("first sight: (the layer the person hid was hidden when it was opened)", before[3] == false, before)
  eq("first sight: the window shows the step the canvas shows", m.active, "colour")
  must(UI.act("step", { id = mot }))
  eq("first sight: going to the file's own step shows it", { UI.model().active, canvas(spr)[3] }, { mot, true })
  spr:close()

  -- Every refusal of a step's frames, with the longest names a piece can
  -- have (28-character titles, 24-character tags), fits the status's rows
  -- and keeps its end: what to do about it.
  local titles = {
    { string.rep("w", 24) .. " www", string.rep("m", 24) .. " mmm" },
    { "a quiet evening by the lakes", "swaying slowly in the breeze" },
    { "eeeeeeeee r e vvvvvvvvvzzzzz", "d kkkk pppppp lllll bbbbbbbb" },
  }
  local over = {}
  local function refused(label, spr, fn, ends, actions)
    inTransaction(spr, "Change the tags", fn)
    for _, action in ipairs(actions) do
      local ok, why = UI.act(action, { note = "", count = 1 })
      why = tostring(why)
      local ended = false
      for _, e in ipairs(ends) do ended = ended or why:sub(-#e) == e end
      if ok or rows(why) > layout.status or not ended then over[#over + 1] = label .. "/" .. action .. ": " .. why end
    end
    app.undo()
  end
  for _, pair in ipairs(titles) do
    spr = still("a paper lantern")
    must(UI.act("addVariation", { text = pair[1] }))
    local var = UI.model().active
    local vf = C.frames(spr, S.step(piece(spr), var))[1]
    draw(spr, C.layer(spr, "art"), vf, { { 5, 5, DARK } })
    must(UI.act("approve"))
    must(UI.act("step", { id = "detail" }))
    must(UI.act("addMotion", { text = pair[2], from = "detail", frames = 2 }))
    mot = UI.model().active
    local st = piece(spr)
    local vtag, mtag = S.step(st, var).tag, S.step(st, mot).tag
    local n = #spr.frames
    refused("owner", spr, function()
      spr:newEmptyFrame(n + 1)
      local tag = C.tag(spr, mtag)
      tag.toFrame = n
      spr:deleteTag(C.tag(spr, vtag))
      spr:newTag(n + 1, n + 1).name = vtag
      tag.fromFrame = vf
    end, { "or use Edit > Undo." }, { "ask", "approve", "remove" })
    refused("neighbor", spr, function() spr:deleteTag(C.tag(spr, vtag)) end,
      { "put that tag back.", "put that tag back over its frames." }, { "ask", "approve", "remove" })
    refused("own", spr, function() spr:deleteTag(C.tag(spr, mtag)) end,
      { "'" .. mtag .. "' over its frames again." }, { "ask", "approve" })
    refused("overlap", spr, function() C.tag(spr, mtag).fromFrame = vf end,
      { "only its own frames." }, { "ask", "approve", "remove" })
    spr:close()
  end
  check("status: every refusal of a step's frames fits " .. layout.status .. " rows and keeps its end",
    #over == 0, over)

  -- A copy of the still's frame (Frame > New Frame carries its mark), then the
  -- variation's real frame, both under a motion's tag: the hint names the step
  -- the pipeline refuses for, not the copied mark.
  spr = still("a paper lantern")
  must(UI.act("addVariation", { text = "a ribbon" }))
  local var = UI.model().active
  draw(spr, C.layer(spr, "art"), 2, { { 5, 5, DARK } })
  must(UI.act("approve"))
  must(UI.act("step", { id = "detail" }))
  must(UI.act("addMotion", { text = "a slow sway", from = "detail", frames = 2 }))
  mot = UI.model().active
  local st = piece(spr)
  local vtag, mtag = S.step(st, var).tag, S.step(st, mot).tag
  inTransaction(spr, "Copy the still's frame", function() spr:newFrame(1) end)
  inTransaction(spr, "Move the tags", function()
    local n = #spr.frames
    C.tag(spr, "Still").toFrame = 1
    spr:newEmptyFrame(n + 1)
    local tag = C.tag(spr, mtag)
    tag.toFrame = n
    spr:deleteTag(C.tag(spr, vtag))
    spr:newTag(n + 1, n + 1).name = vtag
    tag.fromFrame = 2
  end)
  local hint = UI.model().hint
  local _, why = UI.act("ask", { note = "", count = 1 })
  check("owner: past a copied mark, the hint names the step the refusal names",
    has(hint, "approved drawing of 'Variation: a ribbon'") and has(why, "approved drawing of")
      and has(why, "Variation: a ribbon") and C.markAt(spr, S.step(piece(spr), mot), 2) == "detail",
    { hint, why })
  spr:close()

  -- A refusal too long for its rows whatever the names: what to do comes first.
  spr = still("a paper lantern")
  must(UI.act("addVariation", { text = string.rep("w", 24) .. " www" }))
  var = UI.model().active
  draw(spr, C.layer(spr, "art"), 2, { { 5, 5, DARK } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "art"), 2, { { 6, 6, DARK } })
  vtag = S.step(piece(spr), var).tag
  inTransaction(spr, "Move the variation's tag to a new frame", function()
    local n = #spr.frames
    spr:newEmptyFrame(n + 1)
    local tag = C.tag(spr, vtag)
    tag.fromFrame = n + 1
    tag.toFrame = n + 1
  end)
  must(UI.act("step", { id = var }))
  -- The pipeline's own sentence (a refusal changes nothing), and its last part: what to do.
  local _, said = P.restoreApproved(spr, piece(spr), S.step(piece(spr), var))
  said = tostring(said)
  local remedy = said:match("^.*%. (.-)$") or said
  local restored
  restored, why = UI.act("restore")
  local shown = UI.testHooks.fit(UI.model().status, layout.status)
  check("status: a refusal too long for its rows shows what to do in the rows it has",
    restored == nil and has(table.concat(shown, " "), remedy)
      and has(why, "'" .. vtag .. "'"), { said, shown })
  spr:close()
  must(UI.act("disconnect"))
end)

section("integrate: an approved step with a lost tag, and refusals that name a tag", function()
  local folder = inRoot("integrate-round4")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw = imp("ui"), imp("files")
  Fw.clipGet = function() return "" end
  Fw.clipSet = function() return true end
  UI.setup({ preferences = {}, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end })
  local layout = UI.testHooks.layout
  local function rows(text) return #UI.testHooks.wrap(text, layout.line) end
  local LONG = string.rep("w", 24) .. " www" -- gives a 24-character tag, the longest there is
  local function variation()
    must(UI.act("new", { subject = "a paper lantern", w = W, h = H }))
    local spr = app.sprite
    draw(spr, C.layer(spr, "shape"), 1, { { 3, 3, DARK } })
    must(UI.act("approve"))
    draw(spr, C.layer(spr, "colour"), 1, { { 3, 3, HAND } })
    must(UI.act("approve"))
    draw(spr, C.layer(spr, "art"), 1, { { 3, 3, HAND } })
    must(UI.act("approve"))
    must(UI.act("addVariation", { text = LONG }))
    local var = UI.model().active
    local vf = C.frames(spr, S.step(piece(spr), var))[1]
    draw(spr, C.layer(spr, "art"), vf, { { 5, 5, DARK } })
    must(UI.act("approve"))
    must(UI.act("step", { id = var }))
    return spr, var, S.step(piece(spr), var).tag, vf
  end
  must(UI.act("connect", { folder = folder }))

  -- The approved variation's own tag deleted: "Approved and protected" would
  -- hide that nothing can be put back or kept until the tag is made again.
  local spr, var, vtag, vf = variation()
  inTransaction(spr, "Delete the variation's tag", function() spr:deleteTag(C.tag(spr, vtag)) end)
  local hint = UI.model().hint
  check("lost tag: an approved step whose tag is gone says so, with the whole name to make again",
    has(hint, "is gone from the timeline") and has(hint, "'" .. vtag .. "'") and rows(hint) <= layout.hint, hint)
  app.undo()

  -- A copy of its frame (New Frame copies the mark too), its tag gone, and a
  -- stroke on the copy: the lost tag is what to mend, not "changed after you
  -- approved it", which More... could do nothing about.
  inTransaction(spr, "Copy the variation's frame", function() spr:newFrame(vf) end)
  inTransaction(spr, "Delete the variation's tag", function() spr:deleteTag(C.tag(spr, vtag)) end)
  draw(spr, C.layer(spr, "art"), vf + 1, { { 9, 9, DARK } })
  local m = UI.model()
  local menu = {}
  for _, item in ipairs(m.menu or {}) do menu[#menu + 1] = item.id end
  check("lost tag: a stroke on a copied frame meanwhile is not called a change to approved work",
    has(m.hint, "is gone from the timeline") and not has(m.hint, "changed after you approved")
      and not has(table.concat(menu, " "), "restore"), { m.hint, menu })
  app.undo() app.undo() app.undo()

  -- Put back with the tag moved off the approved frame: the pipeline's
  -- sentence fits the status whole, the tag's name included.
  draw(spr, C.layer(spr, "art"), vf, { { 6, 6, DARK } })
  inTransaction(spr, "Move the variation's tag to a new frame", function()
    local n = #spr.frames
    spr:newEmptyFrame(n + 1)
    local tag = C.tag(spr, vtag)
    tag.fromFrame, tag.toFrame = n + 1, n + 1
  end)
  local _, said = P.restoreApproved(spr, piece(spr), S.step(piece(spr), var))
  local restored = UI.act("restore")
  local status = UI.model().status
  check("restore: the refusal fits the status whole, naming the tag and what to do",
    restored == nil and rows(tostring(said)) <= layout.status and status == said
      and has(status, "'" .. vtag .. "'") and has(status, "Keep my changes"), { said, status })
  spr:close()

  -- Remove refused because the frame holds the approved still (the core's
  -- rule 3 guard), with the longest tag: the status keeps the tag and the end.
  must(UI.act("new", { subject = "a paper lantern", w = W, h = H }))
  spr = app.sprite
  draw(spr, C.layer(spr, "shape"), 1, { { 3, 3, DARK } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "colour"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))
  draw(spr, C.layer(spr, "art"), 1, { { 3, 3, HAND } })
  must(UI.act("approve"))
  must(UI.act("addMotion", { text = LONG, from = "detail", frames = 2 }))
  local mot = UI.model().active
  local mtag = S.step(piece(spr), mot).tag
  must(UI.act("step", { id = "detail" }))
  must(UI.act("reopen"))
  must(UI.act("step", { id = mot }))
  inTransaction(spr, "Make the Still tag again on a new frame and stretch the motion", function()
    local n = #spr.frames
    spr:newEmptyFrame(n + 1)
    C.tag(spr, mtag).toFrame = n
    spr:deleteTag(C.tag(spr, "Still"))
    spr:newTag(n + 1, n + 1).name = "Still"
    C.tag(spr, mtag).fromFrame = 1
  end)
  local frames = #spr.frames
  local removed, why = UI.act("remove")
  status = UI.model().status
  check("remove: refused over the approved still, and the status keeps the tag and what to do",
    removed == nil and #spr.frames == frames and has(status, "approved Shape") and rows(status) <= layout.status
      and has(status, "'" .. mtag .. "'") and status:sub(-#"or use Edit > Undo.") == "or use Edit > Undo.",
    { why, status })
  spr:close()
  must(UI.act("disconnect"))
end)

-- 16. Only bb/files.lua names a call that Aseprite asks permission for ------------------------------
section("gated calls", function()
  local GATED = { "io.open", "io.lines", "io.popen", "os.rename", "os.remove", "os.execute", "makeAllDirectories",
                  "makeDirectory", "removeDirectory", "saveAs", "saveCopyAs", "fromFile", "fromResource",
                  "app.clipboard", "WebSocket", "loadfile", "require(" }
  local files, elsewhere, own = {}, {}, {}
  local function walk(dir, shown)
    for _, name in ipairs(fs.listFiles(dir)) do
      local path = fs.joinPath(dir, name)
      if fs.isDirectory(path) then
        walk(path, shown .. name .. "/")
      elseif name:match("%.lua$") then
        files[#files + 1] = shown .. name
        -- The whole text is searched, comments too: a name is in the one file or nowhere.
        local text = slurp(path) or ""
        for _, call in ipairs(GATED) do
          if has(text, call) then
            if shown .. name == "bb/files.lua" then
              own[call] = true
            else
              elsewhere[#elsewhere + 1] = shown .. name .. " mentions " .. call
            end
          end
        end
      end
    end
  end
  walk(ext, "")
  table.sort(files)
  eq("gated calls: the Lua files of the extension", files,
    { "bb/api.lua", "bb/canvas.lua", "bb/exchange.lua", "bb/files.lua", "bb/grid.lua", "bb/loader.lua", "bb/pipeline.lua",
      "bb/presets.lua", "bb/prompts.lua", "bb/state.lua", "bb/ui.lua", "plugin.lua" })
  eq("gated calls: none is named outside bb/files.lua", elsewhere, {})
  check("gated calls: bb/files.lua is where files, the clipboard and the bundled palettes are reached",
    own["io.open"] and own["os.rename"] and own["os.remove"] and own["makeAllDirectories"] and own["app.clipboard"]
      and own["fromResource"], own)
  check("gated calls: it starts one thing only, its own private script, and loads no code or connection itself",
    own["os.execute"] and not own["io.popen"] and not own["WebSocket"] and not own["loadfile"] and not own["require("],
    own)
end)

-- 16b. The assistant setting: a chat window, and an API key ------------------------------------
section("assistant: a chat window and an API key", function()
  local folder = inRoot("assistant-modes")
  fs.makeAllDirectories(folder)
  local imp = dofile(fs.joinPath(ext, "bb", "loader.lua"))(ext)
  local UI, Fw, Xw, Aw = imp("ui"), imp("files"), imp("exchange"), imp("api")
  local clip = ""
  Fw.clipGet = function() return clip end
  Fw.clipSet = function(text)
    clip = tostring(text)
    return true
  end
  local wprefs = {}
  UI.setup({ preferences = wprefs, path = ext, newCommand = function() end, newMenuGroup = function() end,
             newMenuSeparator = function() end })
  must(UI.act("connect", { folder = folder }))
  local function faces()
    local m = UI.model()
    return { m.main and m.main.text or false, m.second and m.second.text or false }
  end
  local function menuText(id)
    for _, item in ipairs(UI.model().menu) do
      if item.id == id then return item.text end
    end
    return nil
  end
  local function closeExtra()
    for i = #app.sprites, 1, -1 do app.sprites[i]:close() end
  end

  eq("assistant: the folder is the default", { Aw.mode(), menuText("assistant") },
    { "folder", "Assistant: in the shared folder..." })

  -- A chat window: asking copies the request, and Paste reply shows the options.
  local ok, said = UI.act("assistant", { mode = "chat" })
  check("assistant: a chat window is chosen", ok == true and Aw.mode() == "chat" and wprefs.assistant == "chat"
    and menuText("assistant") == "Assistant: a chat window...", said)
  ok, said = UI.act("practice")
  local job = Xw.waiting()
  check("assistant: chat: the request is copied as it is raised, no menu needed",
    ok == true and job and has(clip, "# BitBrain request " .. job) and has(said, "Paste reply"), said)
  eq("assistant: chat: the main button is Paste reply", faces(), { "Paste reply", "Cancel request" })
  clip = "```json\n" .. json.encode({ options = {
    { label = "mug", frames = { { "................", "................", "................",
      "....BBBBBBB.....", "....BBBBBBB.....", "....BBBBBBB.....", "....BBBBBBB.....", "....BBBBBBB.....",
      "....BBBBBBB.....", "....BBBBBBB.....", "....BBBBBBB.....", "....BBBBBBB.....", "................",
      "................", "................", "................" } } } } }) .. "\n```"
  local before = #app.sprites
  ok, said = UI.act("pasteReply")
  check("assistant: chat: one press of Paste reply puts the options on screen",
    ok == true and #app.sprites == before + 1 and has(said, "connected"), said)
  closeExtra()

  -- An API key: the request goes to the service at once; the answer comes back through the same checks.
  local address = app.params.api
  if not address then
    check("assistant: the stand-in AI service was given (run the tests with tests/run_all.py)", false)
    return
  end
  local function waitFor(cond, seconds)
    local finish = os.clock() + (seconds or 30)
    while os.clock() < finish do
      UI.tick()
      if cond() then return true end
      local pause = os.clock() + 0.2
      while os.clock() < pause do end
    end
    return false
  end
  ok, said = UI.act("assistant", { mode = "api", key = "sk-or-abc", model = "" })
  check("assistant: an OpenRouter key alone picks the service and a default model",
    ok == true and has(said, "anthropic/claude-opus-5.5") and has(said, "OpenRouter"), said)
  ok, said = UI.act("assistant", { mode = "api", key = "", model = "" })
  check("assistant: an empty key is asked for", ok == nil and has(said, "Paste your API key first"), said)
  ok, said = UI.act("assistant", { mode = "api", key = "not a key!", model = "" })
  check("assistant: a key with spaces in it is refused", ok == nil and has(said, "does not look like an API key"), said)
  ok, said = UI.act("assistant", { mode = "api", key = "xyz123", model = "" })
  check("assistant: a key of an unknown service, with no address, is refused", ok == nil and has(said, "cannot tell"), said)
  check("assistant: a refused key changes nothing", wprefs.apiKey == "sk-or-abc", wprefs.apiKey)

  ok, said = UI.act("assistant", { mode = "api", key = "test-key-123", model = "fake-good", address = address })
  check("assistant: a key, a model and an address of its own", ok == true and has(said, "fake-good"), said)
  ok, said = UI.act("practice")
  job = Xw.waiting()
  check("assistant: api: the request is sent as it is raised", ok == true and job and has(said, "Sent to fake-good"), said)
  eq("assistant: api: the window names the model it waits for", faces(), { "Waiting for fake-good", "Cancel request" })
  local arrived = waitFor(function() return Xw.waiting() == nil end)
  check("assistant: api: the answer arrives and is accepted",
    arrived and faces()[1] == "Show options (2)" and has(slurp(fs.joinPath(folder, "jobs", job, "result.md")),
      "Attempt 1: ACCEPTED"), UI.model().status)
  local sent = slurp(fs.joinPath(folder, "jobs", job, "api-request.json")) or ""
  check("assistant: api: what was sent is the request, with no key and no folder name in it",
    has(sent, "practice request") and not has(sent, "test-key-123") and not has(sent, folder:gsub("\\", "/")), sent:sub(1, 200))
  local private = fs.joinPath(fs.userConfigPath, "bitbrain-private")
  eq("assistant: api: nothing with the key is left on disk", fs.isDirectory(private) and fs.listFiles(private) or {}, {})
  local function keyIn(dir)
    for _, name in ipairs(fs.listFiles(dir)) do
      local path = fs.joinPath(dir, name)
      if fs.isDirectory(path) then
        if keyIn(path) then return true end
      elseif has(slurp(path) or "", "test-key-123") then
        return true
      end
    end
    return false
  end
  check("assistant: api: the key is nowhere in the shared folder", not keyIn(folder))
  before = #app.sprites
  ok, said = UI.act("show")
  check("assistant: api: Show options opens the practice drawing", ok == true and #app.sprites == before + 1, said)
  closeExtra()

  -- A reply with mistakes goes back to the model with the problems, and the corrected one is taken.
  must(UI.act("assistant", { mode = "api", key = "test-key-123", model = "fake-bad-then-good", address = address }))
  must(UI.act("practice"))
  job = Xw.waiting()
  arrived = waitFor(function() return Xw.waiting() == nil end)
  local verdict = slurp(fs.joinPath(folder, "jobs", job, "result.md")) or ""
  check("assistant: api: a reply with mistakes is sent back, and the second answer is accepted",
    arrived and has(verdict, "Attempt 2: ACCEPTED") and fs.isFile(fs.joinPath(folder, "jobs", job, "reply.1.json"))
      and faces()[1] == "Show options (2)", { verdict, UI.model().status })
  local again = slurp(fs.joinPath(folder, "jobs", job, "api-request.json")) or ""
  check("assistant: api: the second request carries the problems found", has(again, "Your reply was not accepted"), again:sub(-300))
  must(UI.act("discard"))

  -- A service that says no: the request is closed and the window says why.
  must(UI.act("assistant", { mode = "api", key = "test-key-123", model = "fake-error", address = address }))
  must(UI.act("practice"))
  job = Xw.waiting()
  arrived = waitFor(function() return Xw.waiting() == nil end)
  local m = UI.model()
  check("assistant: api: an error from the service closes the request and is shown",
    arrived and has(m.status, "said: Invalid key") and m.main.text ~= "Waiting for fake-error"
      and has(slurp(fs.joinPath(folder, "jobs", job, "result.md")) or "", "the AI service's answer could not be used"),
    { m.status, m.main and m.main.text })

  -- Back to the folder: nothing is sent or copied any more.
  must(UI.act("assistant", { mode = "folder" }))
  clip = ""
  ok, said = UI.act("practice")
  check("assistant: folder again: the request only waits in the folder",
    ok == true and clip == "" and not fs.isFile(fs.joinPath(folder, "jobs", Xw.waiting(), "api-request.json"))
      and has(said, "look in the shared folder"), said)
  must(UI.act("cancel"))
end)

-- 17. Nothing half-written is left behind -------------------------------------------------------
section("leftovers", function()
  local found = {}
  local function walk(dir)
    for _, name in ipairs(fs.listFiles(dir)) do
      local path = fs.joinPath(dir, name)
      if fs.isDirectory(path) then
        walk(path)
      elseif name:match("%.bitbrain%-tmp$") or name:match("%.bitbrain%-old$") then
        found[#found + 1] = path
      end
    end
  end
  walk(root)
  eq("leftovers: no .bitbrain-tmp or .bitbrain-old file is left in the shared folder", found, {})
end)

finish()
