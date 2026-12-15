-- BitBrain: the one file that reaches outside Aseprite.
--
-- Aseprite asks your permission before a script may touch files, the clipboard
-- or its bundled palettes, and it names the script that is asking. Every such
-- call in BitBrain is made from this file and from nowhere else, so this
-- is the file Aseprite names, and the only one you need to read to know what
-- you are allowing.
--
-- What this file can do, in full:
--   * read a text file that is inside the shared folder you connected, or
--     inside the extension's own folder (its prompt texts and its playbook);
--   * write, rename, delete and make folders inside the shared folder only;
--   * read and set the clipboard text: when you ask for options with "A chat
--     window" chosen, when you press Paste reply, and from the More... menu;
--   * load one of Aseprite's bundled palettes by name;
--   * only if you give BitBrain an API key (More... > Assistant): keep two
--     small files in "bitbrain-private" in Aseprite's own settings folder,
--     and start one of them in the background. That file runs curl, the
--     download tool that comes with Windows 10 and later, macOS and Linux, to
--     send one request to the AI service your key belongs to; bb/api.lua
--     writes it. Without a key nothing is ever started.
--
-- What it cannot do: touch any path outside those folders (a path with ".."
-- in it is refused outright), start anything but those files, or reach the
-- network in any other way. There is no such code here or anywhere else in
-- the extension.
--
-- F.busy is true while one of these calls is in flight, which is when one of
-- Aseprite's permission windows may be open. The rest of the extension waits
-- instead of queueing more calls behind it.
--
-- F.denied holds a sentence once Aseprite has refused a call on the shared
-- folder on your say. From then on nothing looks into the folder by itself, so
-- the same question is not put to you again and again; the next thing you
-- press in the BitBrain window clears it. A refused clipboard or palette call
-- does not set it: looking into the folder never asks about those.
return function(import)
  local F = { busy = false, denied = false }
  local fs = app.fs
  local WINDOWS = fs.pathSeparator == "\\"
  local ALLOW = "When Aseprite asks, check \"Don't show this specific alert again for this script\" and press Allow."

  local shared, extension -- the two roots, in the form clean() gives
  local privateRoot -- <Aseprite's settings folder>/bitbrain-private, as given to the system

  -- Allowed paths -------------------------------------------------------------
  -- One spelling per path, for comparing: forward slashes, none doubled or
  -- trailing, and A to Z in lower case where the file system ignores case
  -- (only those: Lua's own lower() follows the system's language settings and
  -- would change bytes inside other characters). A path with a ".." part has
  -- no clean form: it is refused, not worked out.
  local function clean(path)
    if type(path) ~= "string" or path == "" then return nil end
    local slashed = path:gsub("\\", "/")
    local parts = {}
    for part in slashed:gmatch("[^/]+") do
      if part == ".." then return nil end
      if part ~= "." then parts[#parts + 1] = part end
    end
    local out = (slashed:match("^/+") or "") .. table.concat(parts, "/")
    return WINDOWS and out:gsub("[A-Z]", string.lower) or out
  end

  local function below(root, path)
    local p = clean(path)
    if not root or not p then return false end
    return p == root or p:sub(1, #root + 1) == root .. "/"
  end

  local sharedRoot -- as the person gave it

  function F.setRoots(sharedPath, extensionPath)
    sharedRoot = clean(sharedPath) and sharedPath or nil
    shared = clean(sharedPath)
    extension = clean(extensionPath)
    privateRoot = fs.userConfigPath and fs.userConfigPath ~= "" and fs.joinPath(fs.userConfigPath, "bitbrain-private")
      or nil
  end

  function F.root()
    return sharedRoot
  end

  function F.inside(path)
    return below(shared, path)
  end

  local function refused(path)
    return nil, 'BitBrain only works inside its shared folder, and "' .. tostring(path) .. '" is outside it.'
  end

  -- Looking without touching: Aseprite asks no permission for these -------------
  function F.exists(path)
    return type(path) == "string" and (fs.isFile(path) or fs.isDirectory(path))
  end

  function F.isDir(path)
    return type(path) == "string" and fs.isDirectory(path)
  end

  function F.list(dir)
    if not F.isDir(dir) then return {} end
    local names = {}
    for i, name in ipairs(fs.listFiles(dir)) do names[i] = name end
    return names
  end

  -- The calls Aseprite asks about ------------------------------------------------
  -- Each is a small function of this file that raises an error when it fails.
  -- They are only ever run through gated(), which turns the error into a plain
  -- nil + message and keeps F.busy right.
  local function gated(fn, ...)
    F.busy = true
    local ok, value = pcall(fn, ...)
    F.busy = false
    if ok then return value end
    return nil, tostring(value)
  end

  local function readAll(path, most)
    local file, err = io.open(path, "rb")
    if not file then error(err, 0) end
    local text = file:read(most or "a")
    file:close()
    return text or ""
  end

  local function writeAll(path, text)
    local file, err = io.open(path, "wb")
    if not file then error(err, 0) end
    local ok, problem = file:write(text)
    file:close()
    if not ok then error(problem, 0) end
    return true
  end

  local function erase(path)
    local ok, err = os.remove(path)
    if not ok then error(err, 0) end
    return true
  end

  local function pause(seconds)
    local finish = os.clock() + seconds
    while os.clock() < finish do end
  end

  -- The names of the extension's own passing files: no other program uses
  -- them, so a person's own "<name>.tmp" or "<name>.old" is never touched.
  local TMP, OLD = ".bitbrain-tmp", ".bitbrain-old"

  -- Renaming over a file replaces it in one step on macOS and Linux. Windows
  -- refuses, so there the old file is first moved aside to "<name>.bitbrain-old"
  -- and only removed once the new one is in place; if that fails it is put
  -- back, so the old file is never lost. Windows also refuses for the instant
  -- another program (a sync client, a virus scanner) holds a file, so it is
  -- tried a few times before giving up.
  local function replace(from, to)
    if not fs.isFile(from) then error("the file is no longer there", 0) end
    local old = to .. OLD
    local ok, err
    for _ = 1, 6 do
      ok, err = os.rename(from, to)
      if ok then return true end
      if fs.isFile(to) then
        if fs.isFile(old) then os.remove(old) end
        if os.rename(to, old) then
          ok, err = os.rename(from, to)
          if ok then
            os.remove(old)
            return true
          end
          os.rename(old, to)
        end
      end
      pause(0.03)
    end
    error(err, 0)
  end

  local function makeFolders(path)
    fs.makeAllDirectories(path)
    if not fs.isDirectory(path) then error("the folder could not be made", 0) end
    return true
  end

  local function clipboardText()
    local text = app.clipboard.text
    return text or ""
  end

  local function setClipboardText(text)
    app.clipboard.text = text
    return true
  end

  local function bundledPalette(id)
    local palette = Palette{ fromResource = id }
    if not palette then error("not found", 0) end
    return palette
  end

  -- Why a call failed, as a sentence for the person. Only a refused folder
  -- call sets F.denied (`notFolder` is true for the clipboard and palettes).
  local function problem(doing, path, err, notFolder)
    err = tostring(err or ""):gsub("^.-%.lua:%d+: ", "")
    if err:find("have access", 1, true) then
      local text = 'Aseprite did not allow BitBrain to ' .. doing .. ' "' .. path .. '". ' .. ALLOW
      if not notFolder then F.denied = text end
      return text
    end
    return 'BitBrain could not ' .. doing .. ' "' .. path .. '" (' .. err .. ').'
  end

  -- Files ---------------------------------------------------------------------
  -- `most`, when given, is the most bytes read.
  function F.read(path, most)
    if not (below(shared, path) or below(extension, path)) then return refused(path) end
    local text, err = gated(readAll, path, most)
    if not text then return nil, problem("read", path, err) end
    return text
  end

  -- The text goes to a neighboring "<name>.bitbrain-tmp" file first and is
  -- renamed into place, so nobody reading the folder ever sees half a file.
  function F.write(path, text)
    if not below(shared, path) then return refused(path) end
    local tmp = path .. TMP
    local ok, err = gated(writeAll, tmp, text)
    if ok then ok, err = gated(replace, tmp, path) end
    if ok then return true end
    if fs.isFile(tmp) then gated(erase, tmp) end
    return nil, problem("write", path, err)
  end

  function F.remove(path)
    if not below(shared, path) then return refused(path) end
    if not fs.isFile(path) then return true end
    local ok, err = gated(erase, path)
    if not ok then return nil, problem("remove", path, err) end
    return true
  end

  function F.move(from, to)
    if not below(shared, from) then return refused(from) end
    if not below(shared, to) then return refused(to) end
    local ok, err = gated(replace, from, to)
    if not ok then return nil, problem("rename", from, err) end
    return true
  end

  function F.mkdir(path)
    if not below(shared, path) then return refused(path) end
    if fs.isDirectory(path) then return true end
    local ok, err = gated(makeFolders, path)
    if not ok then return nil, problem("make the folder", path, err) end
    return true
  end

  -- Clipboard and palettes ------------------------------------------------------
  function F.clipGet()
    local text, err = gated(clipboardText)
    if not text then return nil, problem("read", "the clipboard", err, true) end
    return text
  end

  function F.clipSet(text)
    local ok, err = gated(setClipboardText, tostring(text))
    if not ok then return nil, problem("copy to", "the clipboard", err, true) end
    return true
  end

  -- The API key's files ---------------------------------------------------------
  -- Kept apart from the shared folder, which assistants read. `name` is a plain
  -- file name: letters, digits, "-", "_" and ".".
  local function privateFile(name)
    if not privateRoot or type(name) ~= "string" or not name:match("^[%w%-_%.]+$") or name:find("..", 1, true) then
      return nil
    end
    return fs.joinPath(privateRoot, name)
  end

  function F.privatePath(name)
    return privateFile(name)
  end

  function F.writePrivate(name, text)
    local path = privateFile(name)
    if not path then return refused(name) end
    local ok, err = gated(makeFolders, privateRoot)
    if ok then ok, err = gated(writeAll, path, text) end
    if not ok then return nil, problem("write", path, err, true) end
    return true
  end

  function F.removePrivate(name)
    local path = privateFile(name)
    if not path or not fs.isFile(path) then return true end
    local ok, err = gated(erase, path)
    if not ok then return nil, problem("remove", path, err, true) end
    return true
  end

  function F.privateFiles()
    return privateRoot and F.list(privateRoot) or {}
  end

  -- Starts the private file `name` in the background and returns at once:
  -- a PowerShell script on Windows (hidden, so no window stays open), a shell
  -- script elsewhere.
  local function start(path)
    local command
    if WINDOWS then
      if path:find('"', 1, true) then error("the path holds a quotation mark", 0) end
      command = 'start "" /b powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "'
        .. path .. '"'
    else
      command = "sh '" .. path:gsub("'", "'\\''") .. "' >/dev/null 2>&1 &"
    end
    local ok = os.execute(command)
    if not ok then error("the system refused to start it", 0) end
    return true
  end

  function F.launch(name)
    local path = privateFile(name)
    if not path or not fs.isFile(path) then return refused(name) end
    local ok, err = gated(start, path)
    if not ok then return nil, problem("start", path, err, true) end
    return true
  end

  function F.loadPalette(resourceId)
    local palette, err = gated(bundledPalette, resourceId)
    if not palette then return nil, problem("load the palette", tostring(resourceId), err, true) end
    return palette
  end

  -- A name for the test file that is nobody's yet, so the test never
  -- overwrites or removes a file of the person's.
  local function unusedTestName()
    for n = 1, 99 do
      local path = fs.joinPath(sharedRoot, n == 1 and "connection-test.txt" or ("connection-test-" .. n .. ".txt"))
      if not F.exists(path) and not F.exists(path .. TMP) then return path end
    end
    return nil
  end

  -- Writes, reads back and removes a small file in the shared folder. Connecting
  -- runs this early, so Aseprite's two questions (may this script write, may it
  -- read) come up at a moment the person expects them.
  function F.selfTest()
    if not sharedRoot then return nil, "No shared folder is connected yet." end
    local path = unusedTestName()
    if not path then return nil, 'BitBrain found no free name for a test file in "' .. sharedRoot .. '".' end
    local ok, err = F.mkdir(sharedRoot)
    if ok then ok, err = F.write(path, "BitBrain can write here.\n") end
    if not ok then return nil, err end
    local text
    text, err = F.read(path)
    F.remove(path)
    if not text then return nil, err end
    if text ~= "BitBrain can write here.\n" then
      return nil, 'BitBrain wrote a test file in "' .. sharedRoot .. '" but read back something else.'
    end
    return true
  end

  return F
end
