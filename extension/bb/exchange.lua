-- The shared folder: the only way BitBrain and the drawing assistant
-- talk. The extension writes requests into it and judges the replies it finds
-- there; docs/PROTOCOL.md is the contract for every file.
--
-- Nothing here changes or looks at a sprite. An accepted reply is only held
-- (X.ready) until the person asks to see it. Every file call goes through
-- bb/files.lua, and no file is read or written before the person has opened
-- the window or connected a folder.
--
-- What must survive a restart is kept where it can be found again without
-- asking: the folder, the running job number, the waiting job and which recent
-- jobs were answered or closed in the extension's preferences, everything else
-- in the job folders themselves.
return function(import)
  local F, G, Pr = import("files"), import("grid"), import("prompts")
  local fs = app.fs
  -- VERSION must be package.json's (tests/test_tools.py checks it). It is not
  -- read from there: X.setup runs as Aseprite starts, and reading a file then
  -- could put Aseprite's permission question to the person at every start.
  local X = { PROTOCOL = 1, APP = "BitBrain", VERSION = "0.4.0" }

  local STAGES = { shape = true, colour = true, detail = true, variation = true, motion = true, practice = true }
  local NOT_CONNECTED = "Connect a shared folder first."
  local BUSY = "Aseprite is waiting for an answer in another window. Answer it, then try again."
  local CLOSED = "this request is closed; nothing is waiting for it"
  local NOTE_MOST = 2000 -- characters of an ask.json note that are used
  local HOUSE_MOST = 8192 -- bytes of prompts/house-style.md that are used
  local MAX_SEQ = 999999 -- the highest running number of a job
  local NO_PLAYBOOK = "BitBrain: the assistant playbook (assistant/PLAYBOOK.md) was not found in the "
    .. "extension. Install the extension again, then connect this folder again.\n"
  local HOUSE_STARTER = "<!-- Standing notes for your assistant. Whatever you write below this comment goes into\n"
    .. "     every request, for example: Light comes from the top-left. Never use pure black. -->\n"

  local REQUEST_KEYS = { "protocol", "id", "session", "step", "stage", "width", "height", "frames", "options",
                         "fps", "loop", "palette", "palette_left_out", "subject", "style", "title", "note",
                         "earlier", "shape", "reference", "current", "locked", "pinned", "only" }
  local LOOPS = { forward = true, reverse = true, pingpong = true }
  local STATUS_KEYS = { "protocol", "app", "version", "waiting", "request", "playbook", "agents_kept", "updated" }
  -- Where the playbook goes when the folder's AGENTS.md is not one BitBrain
  -- wrote (see writeInstructions): beside it, never over it.
  local SPARE = "BITBRAIN-PLAYBOOK.md"

  -- Why a request was closed because the preferences did not remember it (see
  -- syncWaiting): LOST for the assistant, in result.md; LOST_SAID for the
  -- person, when the window cannot name the step the request was for.
  local LOST = "Aseprite did not keep the details of this request; the person needs to ask again"
  local LOST_SAID = "Aseprite did not keep the request that was waiting, so your assistant will not answer it. "
    .. "Ask for it again."

  local prefs = {}     -- the extension's preferences: root, connected, seq, waiting, attempts (of
                       -- the waiting job, judged so far), only, done, version, playbooks (and
                       -- playbook, from before playbooks)
  local extRoot        -- the extension's own folder
  local jobs = {}      -- by id: { req =, attempts =, result = options | false, seen = text }
  local dropped = {}   -- ids given to X.close
  local waiting        -- id of the one job a reply is awaited for
  local askSeen       -- text of an ask.json that did not parse on the last poll
  local synced         -- true once the first look after a start or a connect has succeeded
  local refreshed      -- true once AGENTS.md was looked at after a restart
  local late = {}      -- path -> text of a verdict or status that could not be written yet
  local lost           -- id of a forgotten request that was closed, until the window is told (else false)
  local agentsKept     -- true when the folder's AGENTS.md is the person's and the playbook is in SPARE

  -- Small helpers ---------------------------------------------------------------
  -- Space, tab and line ends, spelled out: Lua's own "%s" follows the system's
  -- language settings and would also bite into characters outside ASCII.
  local SPACE = "[ \t\r\n\v\f]"

  -- Found from both ends, never with "^%s*(.-)%s*$": that pattern backtracks
  -- over every run of spaces inside the text and takes minutes on a long one.
  local function trim(text)
    text = tostring(text or "")
    local first = text:find("[^ \t\r\n\v\f]")
    if not first then return "" end
    local last = #text
    while text:find("^" .. SPACE, last) do last = last - 1 end
    return text:sub(first, last)
  end

  -- At most `most` characters, cut on a character boundary so that no broken
  -- UTF-8 travels on into request.json.
  local function cut(text, most)
    local after = utf8.offset(text, most + 1)
    if not after or after > #text then return text end
    return text:sub(1, after - 1)
  end

  local function lower(text)
    return (text:gsub("[A-Z]", string.lower))
  end

  local function slashed(path)
    return (path:gsub("\\", "/"))
  end

  local function at(...)
    local path = F.root()
    for _, part in ipairs({ ... }) do path = fs.joinPath(path, part) end
    return path
  end

  local function builtIn(folder, name)
    return fs.joinPath(fs.joinPath(extRoot, folder), name)
  end

  local function whole(v)
    if type(v) ~= "number" or v % 1 ~= 0 then return nil end
    return math.floor(v)
  end

  local function clamp(v, low, high, default)
    v = whole(tonumber(v))
    if not v then return default end
    return math.max(low, math.min(high, v))
  end

  -- Any JSON object in the text, as plain tables (the reply reader does exactly
  -- this, wrappers and all).
  local function decode(text)
    return (G.parseReply(text))
  end

  -- JSON out ----------------------------------------------------------------------
  -- Written here so that the files come out the same every time and are easy on
  -- the eye: keys in a fixed order, one grid row per line.
  local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

  local function quote(text)
    return '"' .. text:gsub('[\0-\31\127"\\]', function(c)
      return ESCAPES[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
  end

  local function isList(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    for i = 1, n do
      if t[i] == nil then return false end
    end
    return true
  end

  local encode

  local function encodeList(list, pad)
    local items, long = {}, #list > 4
    for i, item in ipairs(list) do
      items[i] = encode(item, nil, pad .. "  ")
      long = long or type(item) == "table" and #list > 1
    end
    if not long then return "[" .. table.concat(items, ", ") .. "]" end
    return "[\n" .. pad .. "  " .. table.concat(items, ",\n" .. pad .. "  ") .. "\n" .. pad .. "]"
  end

  local function encodeObject(object, order, pad)
    local keys, listed = {}, {}
    for _, key in ipairs(order or {}) do
      if object[key] ~= nil then keys[#keys + 1], listed[key] = key, true end
    end
    local others = {}
    for key in pairs(object) do
      if type(key) == "string" and not listed[key] then others[#others + 1] = key end
    end
    table.sort(others)
    for _, key in ipairs(others) do keys[#keys + 1] = key end
    local lines = {}
    for i, key in ipairs(keys) do
      lines[i] = pad .. "  " .. quote(key) .. ": " .. encode(object[key], nil, pad .. "  ")
    end
    return "{\n" .. table.concat(lines, ",\n") .. "\n" .. pad .. "}"
  end

  function encode(value, order, pad)
    pad = pad or ""
    local kind = type(value)
    if kind == "string" then return quote(value) end
    if kind == "boolean" then return tostring(value) end
    if kind == "number" then
      if value ~= value or value == math.huge or value == -math.huge then return "0" end
      return whole(value) and string.format("%d", whole(value)) or string.format("%.14g", value)
    end
    if kind ~= "table" then return "false" end -- "absent" is false in every file here
    if isList(value) then return encodeList(value, pad) end
    return encodeObject(value, order, pad)
  end

  -- What the assistant waits to read (a verdict, the status) must not be lost
  -- because another program held the file for a moment: it is kept and written
  -- again on the next poll.
  local function put(path, text)
    local ok, err = F.write(path, text)
    late[path] = not ok and text or nil
    return ok, err
  end

  local function putLate()
    for path, text in pairs(late) do
      if F.write(path, text) then late[path] = nil end
    end
  end

  -- Folder and preferences ----------------------------------------------------------
  -- This runs as Aseprite starts, so it reads and writes no file: looking
  -- whether a folder or file is there asks no permission.
  --
  -- The job the preferences remember as waiting is the only one that can wait
  -- after a restart (see syncWaiting). Aseprite saves them only when it closes
  -- properly, so after a crash they may not know the newest request: that one
  -- is closed, and the person asks again.
  function X.setup(plugin, extensionRoot)
    prefs = plugin.preferences
    extRoot = extensionRoot or plugin.path
    jobs, dropped, waiting, askSeen, synced, refreshed, late, lost = {}, {}, nil, nil, false, false, {}, false
    agentsKept = false
    if prefs.connected == true and type(prefs.root) == "string" and F.isDir(prefs.root) then
      F.setRoots(prefs.root, extRoot)
      agentsKept = F.exists(at(SPARE))
      local id = prefs.waiting
      -- syncWaiting checks it further on the first look into the folder.
      if type(id) == "string" and F.exists(at("jobs", id, "request.json")) then waiting = id end
    else
      prefs.connected, prefs.waiting, prefs.attempts = false, nil, nil
      F.setRoots(nil, extRoot)
    end
  end

  -- The home folder, or nil when it cannot be named safely. On Windows
  -- os.getenv gives the system's code page, not UTF-8, so a profile folder
  -- with an accent in its name comes out as another folder's name; such a
  -- value is not used. `getenv` is os.getenv except in the tests.
  local function home(getenv)
    getenv = getenv or os.getenv
    for _, name in ipairs({ "USERPROFILE", "HOME" }) do
      local path = getenv(name)
      if type(path) == "string" and utf8.len(path) and fs.isDirectory(path) then return path end
    end
    return nil
  end

  -- <home>/BitBrain, else BitBrain in the person's documents folder (which
  -- Aseprite gives in UTF-8). The window shows the one actually used.
  function X.defaultRoot(getenv)
    return fs.joinPath(home(getenv) or fs.userDocsPath, "BitBrain")
  end

  -- The folder last connected, also while disconnected (to offer it again).
  function X.root()
    return type(prefs.root) == "string" and prefs.root or nil
  end

  function X.connected()
    return prefs.connected == true and F.root() ~= nil
  end

  -- True when the folder's AGENTS.md is the person's own, kept as it was, and
  -- this version's playbook is in BITBRAIN-PLAYBOOK.md beside it.
  function X.agentsKept()
    return X.connected() and agentsKept == true
  end

  -- prefs.attempts goes with prefs.waiting: how many replies to that job were
  -- judged so far. After a restart it tells a reply judged in a session whose
  -- preferences were saved from one judged in a session that crashed.
  local function setWaiting(id)
    if id ~= prefs.waiting then prefs.attempts = id and 0 or nil end
    waiting = id
    prefs.waiting = id
  end

  -- The attempts the preferences remember judging for the waiting job.
  local function rememberedAttempts()
    local n = whole(prefs.attempts)
    return n and n > 0 and n or 0
  end

  -- Never before the first look has succeeded (see started): status.json may
  -- still name a request lost in a crash, and only that look closes it. Until
  -- then status.json is left exactly as it is, whatever else happens.
  local function writeStatus()
    if not synced then return true end
    local id = waiting
    local status = {
      protocol = X.PROTOCOL, app = X.APP, version = X.VERSION,
      waiting = id or false,
      request = id and ("jobs/" .. id .. "/request.md") or false,
      -- Which file holds this version's playbook, and whether the AGENTS.md
      -- beside it is the person's own, kept as it was.
      playbook = agentsKept and SPARE or "AGENTS.md",
      agents_kept = agentsKept == true,
      -- In UTC, marked so ("Z"), so that nobody reads it in the wrong time zone.
      updated = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    }
    return put(at("status.json"), encode(status, STATUS_KEYS) .. "\n")
  end

  -- Jobs --------------------------------------------------------------------------
  local function jobFile(id, name)
    return at("jobs", id, name)
  end

  local function attemptsOnDisk(id)
    local most = 0
    for _, name in ipairs(F.list(at("jobs", id))) do
      most = math.max(most, tonumber(name:match("^reply%.(%d+)%.json$")) or 0)
    end
    return most
  end

  local function within(v, low, high)
    v = whole(v)
    return v ~= nil and v >= low and v <= high
  end

  -- A request.json read back from the folder, which the assistant can write to
  -- as well: only one of the shape the extension writes is used, so that an
  -- edited one cannot make a reply build millions of rows.
  local function plausible(req, id)
    return type(req) == "table" and req.id == id and STAGES[req.stage] == true
      and within(req.width, 1, G.MAX_SIDE) and within(req.height, 1, G.MAX_SIDE) and within(req.frames, 1, 999)
  end

  -- The selection each recent request may change ("only": rows, or false), kept
  -- in Aseprite's own preferences, because request.json lies in the shared
  -- folder, which the assistant can rewrite. A request raised from the window
  -- also has its selection in the sprite (P.asked), which the pipeline holds to;
  -- this copy matters for requests raised from ask.json. Preferences are saved
  -- only when Aseprite closes properly, so a job may be missing here: it is
  -- still used, with the selection its request.json names.
  --
  -- prefs.done is kept the same way: for each recent job that was answered
  -- (the attempt that was accepted) or closed (0). result.md lies in the shared
  -- folder too, and deleting it must not bring such a job back.
  local KEPT = 64

  local function kept(key)
    local map = type(prefs[key]) == "string" and decode(prefs[key]) or nil
    return type(map) == "table" and map or {}
  end

  local function keep(key, id, value)
    local map, ids = kept(key), {}
    map[id] = value
    for name in pairs(map) do ids[#ids + 1] = name end
    -- Ids start with the running number: keep the newest few.
    table.sort(ids, function(a, b) return (tonumber(a:match("^%d+")) or 0) > (tonumber(b:match("^%d+")) or 0) end)
    for i = KEPT + 1, #ids do map[ids[i]] = nil end
    prefs[key] = encode(map)
  end

  local function keptOnly()
    return kept("only")
  end

  local function keepOnly(id, only)
    keep("only", id, type(only) == "table" and only or false)
  end

  -- The attempt that was accepted, 0 for a job that was closed, or nil.
  local function finished(id)
    local value = kept("done")[id]
    if value == nil then return nil end
    return math.max(0, whole(value) or 0)
  end

  -- Every job that ends, however it ends (accepted, canceled, replaced by a
  -- newer request, closed as lost, its step gone), ends here: it is written
  -- down in prefs.done first, so that nothing found in its folder later, a
  -- result.md deleted or a reply written afterwards, can bring it back.
  -- `attempt` is the attempt that was accepted, or 0 for a job that was closed.
  local function ended(id, attempt)
    if type(id) ~= "string" then return end
    keep("done", id, attempt)
    if waiting == id then setWaiting(nil) end
  end

  local function gridOrFalse(v)
    return type(v) == "table" and v or false
  end

  -- Every field request.json promises, with false for "absent".
  local function complete(req)
    req.protocol = X.PROTOCOL
    req.frames = clamp(req.frames, 1, 999, 1)
    req.options = clamp(req.options, 1, 4, 2)
    for _, key in ipairs({ "session", "step", "subject", "style", "title", "note" }) do
      req[key] = type(req[key]) == "string" and req[key] or ""
    end
    req.palette = type(req.palette) == "table" and req.palette or {}
    req.palette_left_out = math.max(0, whole(req.palette_left_out) or 0)
    -- How many requests were raised for the step before, since its draft last changed.
    req.earlier = math.max(0, whole(req.earlier) or 0)
    -- How a motion plays; false for every other stage.
    local motion = req.stage == "motion"
    req.fps = motion and within(req.fps, 1, 60) and whole(req.fps) or false
    req.loop = motion and LOOPS[req.loop] and req.loop or false
    for _, key in ipairs({ "shape", "reference", "only" }) do req[key] = gridOrFalse(req[key]) end
    local current, locked, pinned = {}, {}, {}
    for i = 1, req.frames do
      current[i] = gridOrFalse(type(req.current) == "table" and req.current[i])
      locked[i] = gridOrFalse(type(req.locked) == "table" and req.locked[i])
      pinned[i] = type(req.pinned) == "table" and req.pinned[i] == true
    end
    req.current, req.locked, req.pinned = current, locked, pinned
  end

  -- What is known about a job: from memory, else from its folder, with the
  -- selection kept in the preferences when there is one.
  local function known(id)
    if type(id) ~= "string" or not X.connected() then return nil end
    if jobs[id] then return jobs[id] end
    local path = jobFile(id, "request.json")
    if not F.exists(path) then return nil end
    local req = decode(F.read(path))
    if not plausible(req, id) then return nil end
    complete(req)
    local only = keptOnly()[id]
    if only == false or type(only) == "table" then req.only = only end
    -- The next reply is judged as the attempt after the last one judged, even
    -- when a reply.<n>.json was deleted since.
    local attempts = attemptsOnDisk(id)
    if id == prefs.waiting then attempts = math.max(attempts, rememberedAttempts()) end
    jobs[id] = { req = req, attempts = attempts }
    return jobs[id]
  end

  -- Closes job `id`: noted as ended, and result.md tells the assistant why.
  local function closeJob(id, reason)
    ended(id, 0)
    if jobs[id] then jobs[id].seen = nil end
    return put(jobFile(id, "result.md"), "CLOSED: " .. reason .. ". Do not answer it.\n")
  end

  local function closeWaiting(reason)
    if not waiting then return true end
    return closeJob(waiting, reason)
  end

  -- The running number of a name of exactly the form the extension gives
  -- ("%04d-<stage>", 0001 to 999999), else nil: any other entry in jobs/, such
  -- as "2026-backup" or "999999-x", must not push the numbering off.
  local function jobNumber(name)
    local digits, stage = tostring(name):match("^(%d+)%-([a-z]+)$")
    if not digits or not STAGES[stage] then return nil end
    local n = tonumber(digits)
    if n < 1 or n > MAX_SEQ or string.format("%04d", n) ~= digits then return nil end
    return n
  end

  -- The highest running number in jobs/.
  local function highestJobNumber()
    local most = 0
    for _, name in ipairs(F.list(at("jobs"))) do
      local n = jobNumber(name)
      if n and n > most then most = n end
    end
    return most
  end

  -- The highest running number the preferences remember.
  local function highestRemembered()
    local seq = tonumber(prefs.seq)
    local most = within(seq, 0, MAX_SEQ) and whole(seq) or 0
    for id in pairs(keptOnly()) do most = math.max(most, jobNumber(id) or 0) end
    return most
  end

  -- Which job waits ----------------------------------------------------------------------
  -- A job that can still be waiting: a name of the shape the extension gives,
  -- a request, and no verdict yet other than NOT ACCEPTED. A request that was
  -- canceled (CLOSED) or answered (ACCEPTED) is never taken up again.
  local function open(id)
    if type(id) ~= "string" or not jobNumber(id) then return false end
    if not F.exists(jobFile(id, "request.json")) then return false end
    if not F.exists(jobFile(id, "result.md")) then return true end
    local verdict = F.read(jobFile(id, "result.md"))
    return verdict ~= nil and verdict:match("^Attempt %d+: NOT ACCEPTED") ~= nil
  end

  -- The assistant can write status.json and the job folders too, so after a
  -- start or a connect only the job the preferences remember as waiting is
  -- waited for, and only while it can still wait: never one they remember as
  -- answered or closed, whatever its result.md says now.
  local function remembered(id)
    return type(id) == "string" and id == prefs.waiting and finished(id) == nil and open(id)
  end

  local function verdictOf(id)
    local path = jobFile(id, "result.md")
    return F.exists(path) and F.read(path) or ""
  end

  local function closeLost(id)
    closeJob(id, LOST)
    lost = id
  end

  -- The first look after a start or a connect, before anything else is done
  -- in the folder (see started). Only the job the preferences remember as
  -- waiting can still wait, and only when nothing was judged for it that they
  -- do not know of: after a crash it may have been answered and judged in the
  -- session that crashed, so a job whose folder holds more judged attempts
  -- than prefs.attempts (a reply.<n>.json numbered above it), or an ACCEPTED
  -- verdict, is closed and asked for again. A NOT ACCEPTED attempt they do
  -- know of (Aseprite closed properly after it) does not close it: the next
  -- reply.json is judged as the attempt after it. Any other job status.json
  -- names is not taken up. One
  -- of those that could still be waiting is most likely the request that was
  -- out when Aseprite stopped without saving its preferences: it is closed, so
  -- that the assistant does not answer it, and the window tells the person to
  -- ask again. status.json is then written again with what the preferences
  -- say. Returns true, or nil and the reason when status.json could not be
  -- read; the look is then tried again by the next thing done.
  local function syncWaiting()
    local path = at("status.json")
    local text, err
    if F.exists(path) then
      text, err = F.read(path)
      if not text then return nil, err end
    end
    if waiting and finished(waiting) ~= nil then
      setWaiting(nil)
    elseif waiting then
      local verdict = verdictOf(waiting)
      if verdict:match("^Attempt %d+: ACCEPTED") or attemptsOnDisk(waiting) > rememberedAttempts() then
        closeLost(waiting)
      elseif verdict:match("^CLOSED:") or not remembered(waiting) then
        -- Closed in a session whose preferences were not saved, or it cannot wait any more.
        ended(waiting, 0)
      end
    end
    local status = text and decode(text)
    local named = type(status) == "table" and type(status.waiting) == "string" and status.waiting or nil
    if named and named ~= waiting and finished(named) == nil and open(named) then closeLost(named) end
    synced = true
    if type(status) ~= "table" or status.waiting ~= (waiting or false) or status.agents_kept ~= agentsKept then
      writeStatus()
    end
    return true
  end

  -- Connecting ------------------------------------------------------------------------
  local function chosenFolder(path)
    path = trim(path)
    if path == "" then return nil, "Type or paste the folder to use." end
    if path == "~" or path:match("^~[/\\]") then
      if not home() then return nil, "Give the whole path of the folder, starting from the drive or from /." end
      path = home() .. path:sub(2)
    end
    if not (path:match("^[A-Za-z]:[/\\]") or path:match("^[/\\]")) then
      return nil, "Give the whole path of the folder, starting from the drive or from /."
    end
    path = fs.normalizePath(path):gsub("[/\\]+$", "")
    if path == "" or path:match("^[A-Za-z]:$") then
      return nil, "Choose a folder, not a whole drive."
    end
    local chosen, own = lower(slashed(path)), lower(slashed(extRoot)):gsub("/+$", "")
    if chosen == own or chosen:sub(1, #own + 1) == own .. "/" then
      return nil, "Choose a folder outside the extension's own folder."
    end
    return path
  end

  local function firstLine(text)
    return text:match("^[^\r\n]*")
  end

  -- The first lines of every AGENTS.md BitBrain has written: the playbook of
  -- this and earlier versions, and the note written when the playbook is
  -- missing. When the playbook's first line changes, add the new one here and
  -- keep the old: folders connected by earlier versions hold it.
  local OUR_FIRST_LINES = {
    ["# BitBrain: instructions for the drawing assistant"] = true,
    ["# Pixel Director: instructions for the drawing assistant"] = true, -- 0.2.0, before the rename
    [firstLine(NO_PLAYBOOK)] = true,
  }

  -- The names status.json has carried: 0.2.0 was called Pixel Director.
  local OUR_APPS = { [X.APP] = true, ["Pixel Director"] = true }

  -- A short fingerprint of a text (64-bit FNV-1a and the length), so that the
  -- preferences can remember which playbooks BitBrain wrote without keeping
  -- the whole texts.
  local function fingerprint(text)
    local h = 0xcbf29ce484222325
    for i = 1, #text, 4096 do
      for _, byte in ipairs({ text:byte(i, math.min(#text, i + 4095)) }) do
        h = (h ~ byte) * 0x100000001b3
      end
    end
    return string.format("%d:%016x", #text, h)
  end

  -- The installed playbook, or the note written when it is missing.
  local function playbook()
    local source = builtIn("assistant", "PLAYBOOK.md")
    return F.exists(source) and F.read(source) or NO_PLAYBOOK
  end

  -- Which playbooks BitBrain wrote into which folder, as fingerprints, kept in
  -- the preferences: { [folder] = { fingerprint, ... } }, newest first.
  local WROTE_MOST, FOLDERS_MOST = 8, 16

  local function folderKey()
    return lower(slashed(F.root() or ""))
  end

  local function wroteHere()
    local map = type(prefs.playbooks) == "string" and decode(prefs.playbooks) or nil
    map = type(map) == "table" and map or {}
    local list = type(map[folderKey()]) == "table" and map[folderKey()] or {}
    return map, list
  end

  local function rememberWritten(text)
    local map, list = wroteHere()
    local mark, fresh = fingerprint(text), {}
    fresh[1] = mark
    for _, old in ipairs(list) do
      if old ~= mark and #fresh < WROTE_MOST then fresh[#fresh + 1] = old end
    end
    map[folderKey()] = fresh
    local folders = 0
    for name in pairs(map) do
      folders = folders + 1
      if folders > FOLDERS_MOST and name ~= folderKey() then map[name] = nil end
    end
    prefs.playbooks = encode(map)
  end

  -- Exactly a playbook text BitBrain itself wrote: the installed playbook, the
  -- note written when it is missing, or one whose fingerprint the preferences
  -- remember BitBrain writing into this folder. Only such an AGENTS.md is ever
  -- overwritten; any other, even one that starts like BitBrain's, may hold the
  -- person's own notes.
  local function knownText(text)
    if text == NO_PLAYBOOK or text == playbook() then return true end
    local mark = fingerprint(text)
    for _, old in ipairs(select(2, wroteHere())) do
      if old == mark then return true end
    end
    -- Before playbooks there was one fingerprint, of the folder then connected.
    return prefs.playbook == mark and type(prefs.root) == "string" and lower(slashed(prefs.root)) == folderKey()
  end

  -- Is jobs/ BitBrain's? Only when it holds nothing but job folders of the form
  -- the extension gives, and at least one of them holds a request.json of the
  -- form the extension writes. An empty or missing jobs/ shows nothing: a
  -- copy of the playbook alone is not BitBrain's work (docs/PORTING.md tells
  -- people to copy it into their own projects).
  local function ourJobs()
    local names, found = F.list(at("jobs")), false
    for _, name in ipairs(names) do
      if not (jobNumber(name) and F.isDir(at("jobs", name))) then return false end
    end
    for _, name in ipairs(names) do
      local path = jobFile(name, "request.json")
      local req = F.exists(path) and decode(F.read(path) or "")
      if type(req) == "table" and req.protocol == X.PROTOCOL and plausible(req, name) then
        found = true
        break
      end
    end
    return found
  end

  local function listed(things)
    if #things == 1 then return things[1] end
    return table.concat(things, ", ", 1, #things - 1) .. " and " .. things[#things]
  end

  -- What a folder that is not empty holds, for a refusal: "files", or only
  -- folders, said as they are ("an empty folder", "folders").
  local function holding(path)
    local files, folders, filled = 0, 0, false
    for _, name in ipairs(F.list(path)) do
      local inner = fs.joinPath(path, name)
      if F.isDir(inner) then
        folders, filled = folders + 1, filled or #F.list(inner) > 0
      else
        files = files + 1
      end
    end
    if files > 0 then return "files" end
    if filled then return folders == 1 and "a folder" or "folders" end
    return folders == 1 and "an empty folder" or "empty folders"
  end

  -- A folder BitBrain has not used yet must not hold anything the extension
  -- would take for its own: templates in prompts/, jobs, an ask.json it would
  -- act on and delete, or an ask-result.md it would overwrite and delete.
  -- Empty folders hold nothing of anyone's. Only something BitBrain wrote
  -- shows that a folder is its own: a status.json of BitBrain's (ownFiles()
  -- has checked that), or, when that was deleted, a request BitBrain posted in
  -- jobs/ (see ourJobs). Its playbook as AGENTS.md is not enough.
  local function nothingToTake()
    if F.exists(at("status.json")) then return true end
    local ours = ourJobs()
    local found = {}
    for _, name in ipairs({ "ask.json", "ask-result.md" }) do
      if F.exists(at(name)) and not ours then found[#found + 1] = "a file named " .. name end
    end
    for _, name in ipairs({ "prompts", "jobs" }) do
      local path = at(name)
      if F.exists(path) and not F.isDir(path) then
        found[#found + 1] = "a file named " .. name
      elseif #F.list(path) > 0 and not ours then
        found[#found + 1] = "a folder named " .. name .. " with " .. holding(path) .. " in it"
      end
    end
    if #found == 0 then return true end
    return nil, "This folder already holds " .. listed(found) .. ", and nothing shows that BitBrain made "
      .. (#found == 1 and "it" or "them") .. ". Choose an empty folder or a new one, so that nothing of yours "
      .. "is used or changed."
  end

  local function ourStatus(text)
    local status = decode(text)
    return type(status) == "table" and OUR_APPS[status.app] == true
  end

  -- Nothing is written into a folder that holds an AGENTS.md, CLAUDE.md or
  -- status.json which BitBrain did not write: connecting must never overwrite
  -- or take over a person's own files. An AGENTS.md is BitBrain's when it is
  -- exactly a text BitBrain wrote (knownText), or when its first line is one
  -- BitBrain writes and the folder shows it is BitBrain's: its status.json is
  -- BitBrain's, or jobs/ holds a request BitBrain posted (folders from before
  -- fingerprints were kept). Only the first kind is ever overwritten (see
  -- writeInstructions). A playbook a person copied into their own project is
  -- theirs (docs/PORTING.md suggests copying it). Returns true when the
  -- folder is safe to use; nil and the reason otherwise (a file that could not
  -- be read is not taken for someone else's).
  local function ownFiles()
    local texts = {}
    for _, name in ipairs({ "AGENTS.md", "CLAUDE.md", "status.json" }) do
      if F.exists(at(name)) then
        local text, err = F.read(at(name))
        if not text then return nil, err end
        texts[name] = text
      end
    end
    local agents, status, theirs = texts["AGENTS.md"], texts["status.json"], nil
    local vouched = status ~= nil and ourStatus(status)
    if agents and not knownText(agents) and not (OUR_FIRST_LINES[firstLine(agents)] and (vouched or ourJobs())) then
      theirs = "AGENTS.md"
    elseif texts["CLAUDE.md"] and trim(texts["CLAUDE.md"]) ~= "@AGENTS.md" then
      theirs = "CLAUDE.md"
    elseif status and not vouched then
      theirs = "status.json"
    end
    if not theirs then return true end
    return nil, "This folder already holds a file named " .. theirs .. " that BitBrain did not write. "
      .. "Choose an empty or a new folder, so that nothing of yours is overwritten."
  end

  -- Writes this version's playbook. AGENTS.md is overwritten only when it is
  -- missing or exactly a text BitBrain wrote; any other is the person's (an
  -- adapted copy keeps BitBrain's first line and adds their notes) and is
  -- left alone, and the playbook goes beside it as BITBRAIN-PLAYBOOK.md, whose
  -- first lines the playbook itself tells the assistant to prefer. CLAUDE.md
  -- is written only when there is none. Returns ok, err and whether the
  -- person's AGENTS.md was kept.
  local function writeInstructions()
    local text, path = playbook(), at("AGENTS.md")
    local mine = not F.exists(path)
    if not mine then
      local now, err = F.read(path)
      if not now then return nil, err end
      mine = knownText(now)
    end
    local ok, err
    if mine then
      ok, err = F.write(path, text)
      -- A spare copy left from before is BitBrain's and out of date.
      if ok and F.exists(at(SPARE)) and knownText(F.read(at(SPARE)) or "") then F.remove(at(SPARE)) end
    else
      ok, err = F.write(at(SPARE), text)
    end
    if ok and not F.exists(at("CLAUDE.md")) then ok, err = F.write(at("CLAUDE.md"), "@AGENTS.md\n") end
    if not ok then return nil, err end
    rememberWritten(text)
    prefs.version = X.VERSION
    return true, nil, not mine
  end

  -- Every check comes before the first write, so a folder that is refused is
  -- left exactly as it was. Returns ok, err and whether the person's AGENTS.md was kept.
  local function prepareFolder()
    local ok, err = ownFiles()
    if ok then ok, err = nothingToTake() end
    if ok then ok, err = F.selfTest() end
    if ok then ok, err = F.mkdir(at("jobs")) end
    if ok then ok, err = F.mkdir(at("prompts")) end
    if not ok then return nil, err end
    return writeInstructions()
  end

  -- The shared folder's AGENTS.md (or BITBRAIN-PLAYBOOK.md) and CLAUDE.md are
  -- written by the version that connected it. After an update they are
  -- written again, once, by the same rules as on connecting. So they are
  -- when a spare copy is there beside an AGENTS.md that is exactly a text
  -- BitBrain wrote (the person put the playbook back as AGENTS.md but left
  -- the copy): the spare is then removed, and AGENTS.md is the one file again.
  -- A spare the person has added to is left alone.
  local function spareLeftOver()
    if not F.exists(at(SPARE)) or not F.exists(at("AGENTS.md")) then return false end
    local agents, spare = F.read(at("AGENTS.md")), F.read(at(SPARE))
    return agents ~= nil and spare ~= nil and knownText(agents) and knownText(spare)
  end

  local function refreshInstructions()
    refreshed = true
    if prefs.version == X.VERSION and not spareLeftOver() then return end
    local ok, _, kept = writeInstructions()
    if ok then agentsKept = kept end
  end

  -- Run at the start of every action on the folder in a session, whatever
  -- comes first (a look by the window's timer, Ask, Cancel, a pasted reply):
  -- AGENTS.md first, then the first look (syncWaiting), so that a request
  -- lost in a crash is closed before anything else is written. Until that
  -- look has succeeded it is tried again by every action. Returns true, or nil
  -- and the reason.
  local function started()
    if not refreshed then refreshInstructions() end
    if synced then return true end
    return syncWaiting()
  end

  function X.connect(path)
    if F.busy then return nil, BUSY end
    F.denied = false -- the person is trying again
    local folder, why = chosenFolder(path)
    if not folder then return nil, why end
    local before = X.connected() and F.root() or nil
    local moving = before ~= nil and slashed(before) ~= slashed(folder)
    -- The folder connected so far is looked at first, as before any action.
    if before then started() end
    F.setRoots(folder, extRoot)
    local ok, err, kept = prepareFolder()
    F.setRoots(before, extRoot)
    if not ok then return nil, err end
    if moving then
      -- Only now that the new folder works: tell the old one that nothing waits
      -- there. If the first look into it has not succeeded, its status.json is
      -- left as it is (writeStatus), so that a request it names which was lost
      -- in a crash is still closed when the folder is connected again.
      closeWaiting("the person connected another folder")
      writeStatus()
    end
    F.setRoots(folder, extRoot)
    prefs.root, prefs.connected = folder, true
    agentsKept, refreshed = kept == true, true
    if moving or not before then
      jobs, dropped, late, lost, synced = {}, {}, {}, false, false
      setWaiting(nil)
      -- The folder may have a request waiting from before (Aseprite stopped
      -- without saving its preferences, say): the same rules as after a start.
      -- If status.json cannot be read this instant, the next action looks again.
      if not syncWaiting() then return true end
    end
    -- Not before the first look has succeeded (writeStatus): the next action looks again.
    return writeStatus()
  end

  function X.disconnect()
    if X.connected() and not F.busy then
      started()
      closeWaiting("the person disconnected the folder")
      -- Left as it is when the first look has not succeeded (see writeStatus).
      writeStatus()
    end
    -- Closed all the same when the folder cannot be written now.
    if waiting then ended(waiting, 0) end
    jobs, dropped, askSeen, late, lost = {}, {}, nil, {}, false
    prefs.connected = false
    F.setRoots(nil, extRoot)
  end

  -- Raising a request -----------------------------------------------------------------
  -- An override in <root>/prompts wins over the built-in text of the same name.
  -- An empty override counts as none, so emptying a file brings the built-in back.
  local function template(name)
    local own = at("prompts", name .. ".md")
    if F.exists(own) then
      local text = F.read(own)
      if text and trim(text) ~= "" then return text end
    end
    return F.read(builtIn("prompts", name .. ".md"))
  end

  -- The text with every <!-- comment --> taken out; an unclosed one hides the
  -- rest, as it does in a Markdown preview. Found with plain searches, one
  -- pass: a pattern like "<!%-%-.-%-%->" takes minutes on many unclosed marks.
  local function withoutComments(text)
    local parts, from = {}, 1
    while true do
      local open = text:find("<!--", from, true)
      if not open then break end
      parts[#parts + 1] = text:sub(from, open - 1)
      local _, close = text:find("-->", open + 4, true)
      from = close and close + 1 or #text + 1
    end
    parts[#parts + 1] = text:sub(from)
    return table.concat(parts)
  end

  -- Standing notes are a few lines: only the first HOUSE_MOST bytes are read,
  -- and the request says so when the file is longer.
  local function houseStyle()
    local path = at("prompts", "house-style.md")
    if not F.exists(path) then return nil end
    local text = F.read(path, HOUSE_MOST + 1) or ""
    local long = #text > HOUSE_MOST
    if long then
      -- Cut before the last character, which may be cut in two.
      text = text:sub(1, HOUSE_MOST):gsub("[\192-\247][\128-\191]*$", "")
    end
    text = trim(withoutComments(text))
    if long then
      text = text .. "\n\n(The file of standing notes is longer than " .. HOUSE_MOST // 1024
        .. " KB, so only its beginning is given here.)"
    end
    return text ~= "" and text or nil
  end

  local NUMBERS_USED_UP = "BitBrain has used up the numbers it gives requests in this shared folder. "
    .. "Clear out the old jobs: move everything out of the folder named jobs inside it, then try again."

  -- The running number goes on from the preferences or from the folder,
  -- whichever is further (the preferences can be older than the folder), and
  -- never goes back: a number given again could be taken for the old job it
  -- named, whose reply was already used or put aside. There is no number after
  -- 999999. Only when jobs/ holds no job at all may it start again from 0001,
  -- and then nothing remembered of the old jobs may stand in the way.
  local function nextId(stage)
    local seq, highest = highestRemembered(), highestJobNumber()
    if seq >= MAX_SEQ and highest == 0 then
      seq, jobs, dropped, prefs.only, prefs.done = 0, {}, {}, nil, nil
    end
    seq = math.max(seq, highest) + 1
    local id = string.format("%04d-%s", seq, stage)
    if seq > MAX_SEQ or F.exists(at("jobs", id)) then return nil, NUMBERS_USED_UP end
    return id, seq
  end

  local function jobFolder(id)
    return slashed(at("jobs", id))
  end

  -- `kind` names the stage when the request does not carry one itself.
  function X.post(req, kind)
    if not X.connected() then return nil, NOT_CONNECTED end
    if F.busy then return nil, BUSY end
    if type(req) ~= "table" or not whole(req.width) or not whole(req.height) then
      return nil, "There is no drawing request to send."
    end
    req.stage = req.stage or kind
    if not STAGES[req.stage] then return nil, "There is no drawing request to send." end
    -- A request lost in a crash is closed first; status.json still names it.
    local looked, why = started()
    if not looked then return nil, why end

    local texts = {}
    for _, name in ipairs({ "intro", "stage-" .. req.stage, "reply" }) do
      local text, err = template(name)
      if not text then return nil, err end
      texts[name] = text
    end

    local id, seq = nextId(req.stage)
    if not id then return nil, seq end
    req.id = id
    complete(req)
    local markdown = Pr.build(req, {
      read = function(name) return texts[name] end,
      house = houseStyle(),
      folder = jobFolder(id),
    })
    local ok, err = F.mkdir(at("jobs", id))
    if ok then ok, err = F.write(jobFile(id, "request.json"), encode(req, REQUEST_KEYS) .. "\n") end
    if ok then ok, err = F.write(jobFile(id, "request.md"), markdown) end
    if not ok then return nil, err end

    closeWaiting("a newer request replaced this one")
    -- The person has just asked again for the step whose request was lost:
    -- there is nothing more to tell them about it.
    local gone = lost and known(lost)
    if gone and gone.req.session == req.session and gone.req.step == req.step then lost = false end
    prefs.seq = seq
    keepOnly(id, req.only)
    jobs[id] = { req = req, attempts = 0 }
    setWaiting(id)
    -- The request is in place. If status.json could not be written this
    -- instant it is written on the next poll, as every late file is.
    writeStatus()
    return id
  end

  function X.waiting()
    return waiting
  end

  function X.request(id)
    if F.busy and not jobs[id] then return nil end
    local job = known(id)
    return job and job.req or nil
  end

  function X.cancel(reason)
    reason = trim(reason):gsub("[%. \t\r\n]+$", "")
    if reason == "" then reason = "the person canceled this request" end
    local id = waiting
    if id and X.connected() and not F.busy then
      started()
      -- Closed as lost by that first look: the person is canceling it anyway.
      if lost == id then lost = false end
      closeWaiting(reason)
      -- Not over a status.json that still names a lost request nobody has
      -- closed yet (writeStatus waits for the first look).
      writeStatus()
    end
    -- Closed all the same when the folder cannot be written now.
    if waiting then ended(waiting, 0) end
    return true
  end

  -- For "Copy request": the same text, with the job folder named from the shared
  -- folder down, so the person's own folder names do not travel into a chat.
  function X.requestText(id)
    if type(id) ~= "string" or not X.connected() or F.busy then return nil end
    local was = waiting
    started()
    if id == was and waiting ~= was then return nil end -- closed by the first look
    local path = jobFile(id, "request.md")
    if not F.exists(path) then return nil end
    local text = F.read(path)
    if not text then return nil end
    local folder = jobFolder(id)
    local from, to = text:find(folder, 1, true)
    if from then text = text:sub(1, from - 1) .. "jobs/" .. id .. text:sub(to + 1) end
    return text
  end

  -- A file of a job, and the job's folder (for sending a request with an API key).
  function X.jobPath(id, name)
    return jobFile(id, name)
  end

  function X.jobDir(id)
    return jobFolder(id)
  end

  -- Judging a reply ---------------------------------------------------------------------
  local function accepted(n, count)
    return "Attempt " .. n .. ": ACCEPTED\n" .. count .. (count == 1 and " option" or " options")
      .. " received. The person will review them in Aseprite.\n"
  end

  local function rejected(n, lines)
    return "Attempt " .. n .. ": NOT ACCEPTED\n- " .. table.concat(lines, "\n- ")
      .. "\nFix these and write reply.json again. Nothing was shown to the person.\n"
  end

  -- The order matters to the assistant: the reply is put away under its attempt
  -- number first and the verdict written second, so "reply.json is gone" means
  -- "result.md is about to say why". `pasted` is true when the text did not come
  -- from a reply.json. Returns the event, or nil when the reply could not be
  -- put away (it is then looked at again on the next poll).
  local function judge(id, job, text, pasted)
    local n = job.attempts + 1
    local kept = jobFile(id, "reply." .. n .. ".json")
    local ok
    if pasted then ok = F.write(kept, text) else ok = F.move(jobFile(id, "reply.json"), kept) end
    if not ok then return nil end
    job.attempts, job.seen = n, nil
    -- Remembered at once, so that a proper close saves it (see syncWaiting).
    if id == waiting then prefs.attempts = n end

    local result
    local reply, errors = G.parseReply(text)
    if reply then result, errors = G.validate(job.req, reply) end
    if not result then
      local lines = G.errorLines(errors)
      put(jobFile(id, "result.md"), rejected(n, lines))
      return { kind = "reply", id = id, ok = false, lines = lines }
    end
    job.result = result
    ended(id, n)
    put(jobFile(id, "result.md"), accepted(n, #result.options))
    writeStatus()
    return { kind = "reply", id = id, ok = true, count = #result.options }
  end

  -- A reply that does not parse may simply not be finished: it is judged only
  -- when it reads the same on two polls in a row.
  local function pollReply(events)
    local id = waiting
    if not id or not F.exists(jobFile(id, "reply.json")) then return end
    local job = known(id)
    if not job then return end
    local text = F.read(jobFile(id, "reply.json"))
    if not text then return end
    if not G.parseReply(text) and job.seen ~= text then
      job.seen = text
      return
    end
    events[#events + 1] = judge(id, job, text, false)
  end

  local function pollAsk(events)
    local path = at("ask.json")
    if not F.exists(path) then
      askSeen = nil
      return
    end
    local text = F.read(path)
    if not text then return end
    local ask = decode(text)
    if not ask and askSeen ~= text then
      askSeen = text
      return
    end
    -- An answer to an earlier ask must not be mistaken for the answer to this one.
    askSeen = nil
    if not (F.remove(at("ask-result.md")) and F.remove(path)) then return end
    if not ask then
      X.answerAsk(false, 'ask.json was not valid JSON. Write it again, like {"note": "what to draw", "options": 2}')
      return
    end
    -- The note ends up in the window and in request.md: a sentence or two is
    -- what it is for, and a huge one would hold Aseprite up.
    events[#events + 1] = {
      kind = "ask",
      note = type(ask.note) == "string" and trim(cut(ask.note, NOTE_MOST)) or "",
      options = clamp(ask.options, 1, 4, 2),
    }
  end

  -- Once Aseprite has refused a file call, polling stops (F.denied) until the
  -- person acts: asking again on every tick would bury them in questions.
  function X.poll()
    local events = {}
    if not X.connected() or F.busy or F.denied then return events end
    -- Until the first look has succeeded nothing else is done: the job the
    -- preferences name may not be waited for any more.
    local looked = started()
    if lost then
      -- `lost` names the job, so that the window can say which step to ask again for.
      events[#events + 1] = { kind = "problem", message = LOST_SAID, lost = lost }
      lost = false
    end
    putLate()
    if looked and not F.denied then pollReply(events) end
    if looked and not F.denied then pollAsk(events) end
    if F.denied then events[#events + 1] = { kind = "problem", message = F.denied } end
    return events
  end

  -- `text` may be the job that now waits (or nothing, for the waiting job), or
  -- the whole sentence; for a refusal it is the reason.
  function X.answerAsk(ok, text)
    if not X.connected() then return nil, NOT_CONNECTED end
    if F.busy then return nil, BUSY end
    started()
    text = trim(trim(text):gsub("^OK:", ""):gsub("^NOT POSSIBLE:", ""))
    if ok and text == "" then text = waiting or "" end
    if ok and text:match("^[0-9]+%-[a-z]+$") then text = "jobs/" .. text .. "/request.md is waiting." end
    if text == "" then text = ok and "the request was raised." or "that cannot be done right now." end
    -- The assistant waits for this file, so it is written again later if need be.
    return put(at("ask-result.md"), (ok and "OK: " or "NOT POSSIBLE: ") .. text .. "\n")
  end

  -- The options of an accepted job, read back from the reply that was
  -- accepted. The preferences say which attempt that was, or that the job was
  -- closed, for the recent jobs; whatever result.md says now does not change
  -- that. For an older job result.md says. Without either (the extension
  -- stopped between putting a reply away and judging it) the newest reply is
  -- judged afresh.
  local function fromDisk(id, req)
    local n = finished(id)
    if not n then
      n = attemptsOnDisk(id)
      local verdict = F.exists(jobFile(id, "result.md")) and F.read(jobFile(id, "result.md"))
      if verdict then n = tonumber(verdict:match("^Attempt (%d+): ACCEPTED")) or 0 end
    end
    if n == 0 then return nil end
    local path = jobFile(id, "reply." .. n .. ".json")
    local reply = F.exists(path) and G.parseReply(F.read(path))
    return reply and G.validate(req, reply) or nil
  end

  function X.ready(id)
    if type(id) ~= "string" or id == waiting or dropped[id] then return nil end
    local job = jobs[id]
    if not job or job.result == nil then
      if F.busy then return nil end
      job = known(id)
      if not job then return nil end
      job.result = fromDisk(id, job.req) or false
    end
    return job.result or nil
  end

  function X.close(id)
    if type(id) ~= "string" then return end
    jobs[id] = nil
    dropped[id] = true
  end

  -- The pasted-reply path. Returns three values: true or nil; the options on
  -- success, else the list of problems; and `judged`, true when the reply
  -- itself was looked at (accepted, or rejected with a verdict in result.md),
  -- false when it never got that far (not connected, Aseprite busy, nothing
  -- waiting, or the reply could not be saved). Only a judged reply has
  -- problems worth sending back to the assistant.
  function X.submitText(id, text)
    if not X.connected() then return nil, { NOT_CONNECTED }, false end
    if F.busy then return nil, { BUSY }, false end
    local looked, why = started()
    if not looked then return nil, { why }, false end
    id = id or waiting
    local job = id and id == waiting and known(id)
    if not job then return nil, { CLOSED }, false end
    local event = judge(id, job, tostring(text or ""), true)
    if not event then return nil, { "The reply could not be saved in the shared folder." }, false end
    if event.ok then return true, job.result, true end
    return nil, event.lines, true
  end

  -- Practice and prompts ------------------------------------------------------------------
  local function practiceRequest()
    return {
      session = "practice", step = "practice", stage = "practice",
      width = 16, height = 16, frames = 1, options = 2,
      palette = { { "A", "#2d2a32" }, { "B", "#3d7ea6" }, { "C", "#8fc1e3" }, { "D", "#f5f0e1" }, { "E", "#c9704f" } },
      subject = "a simple mug in side view", style = "", title = "", note = "",
      shape = false, reference = false, current = { false }, locked = { false }, pinned = { false }, only = false,
    }
  end

  function X.practice()
    return X.post(practiceRequest(), "practice")
  end

  -- Puts a copy of every built-in template the person does not have yet into
  -- <root>/prompts, where their edits take effect from the next request.
  function X.editPrompts()
    if not X.connected() then return nil, NOT_CONNECTED end
    if F.busy then return nil, BUSY end
    started()
    local ok, err = F.mkdir(at("prompts"))
    if not ok then return nil, err end
    for _, name in ipairs(Pr.TEMPLATES) do
      local own = at("prompts", name .. ".md")
      if not F.exists(own) then
        local text
        text, err = F.read(builtIn("prompts", name .. ".md"))
        if text then ok, err = F.write(own, text) end
        if not (text and ok) then return nil, err end
      end
    end
    local house = at("prompts", "house-style.md")
    if not F.exists(house) then
      ok, err = F.write(house, HOUSE_STARTER)
      if not ok then return nil, err end
    end
    return at("prompts")
  end

  return X
end
