-- Sending requests to an AI service with the person's own API key.
--
-- This is optional: BitBrain needs no key, and none of this runs until the
-- person chooses "An AI service, with my API key" in More... > Assistant.
-- Then a request is sent the moment they ask for options, and the reply comes
-- back through exactly the same checks as a reply from a file or a chat.
--
-- How a request travels: the body goes into the job's folder (api-request.json,
-- the same text an assistant would read, no key in it), the key into a
-- connection file in "bitbrain-private" in Aseprite's settings folder, which
-- assistants never see. A small script, also there, hands the connection file to curl and
-- deletes it at once, then waits for the answer in the background and writes
-- api-response.json and api-done.txt into the job folder. Aseprite never waits:
-- the window's timer notices api-done.txt. All file and start calls go through
-- bb/files.lua.
--
-- One key for every model: an OpenRouter key (sk-or-...) reaches models from
-- Anthropic, OpenAI, Google and others, chosen by name in the Model field.
-- Keys from Anthropic, OpenAI and Google work directly too, and any address
-- that speaks the OpenAI chat format (a model on your own computer, say).
return function(import)
  local F, G = import("files"), import("grid")
  local A = {}

  local prefs = {}
  -- A reply that is not accepted is sent back with the problems, this many
  -- attempts in all, before the person is asked to step in.
  A.ATTEMPTS = 3
  local SYSTEM = "You are the drafting hand in BitBrain, a pixel-art workflow inside Aseprite. You cannot write "
    .. "files: whatever the request says about reply.json, answer with the reply's JSON only, in one ```json "
    .. "code block, and nothing else."

  local SERVICES = {
    openrouter = { name = "OpenRouter", format = "openai", url = "https://openrouter.ai/api/v1/chat/completions",
                   model = "anthropic/claude-opus-5.5" },
    anthropic = { name = "Anthropic", format = "anthropic", url = "https://api.anthropic.com/v1/messages",
                  model = "claude-opus-5-5" },
    openai = { name = "OpenAI", format = "openai", url = "https://api.openai.com/v1/chat/completions" },
    google = { name = "Google", format = "openai",
               url = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions" },
  }
  -- Claude models that may answer through another Claude model when they
  -- decline a request (Anthropic's server-side fallback).
  local FALLBACKS = { ["claude-opus-5-5"] = true, ["claude-fable-5-2"] = true, ["claude-fable-5-1"] = true,
                      ["claude-opus-5"] = true, ["claude-sonnet-5-5"] = true }

  local function trim(text)
    return (tostring(text or ""):gsub("^[ \t\r\n]+", ""):gsub("[ \t\r\n]+$", ""))
  end

  function A.setup(preferences)
    prefs = preferences or {}
  end

  -- The person's choice: "folder" (an assistant works in the shared folder, the
  -- default), "chat" (copy and paste) or "api".
  function A.mode()
    local m = prefs.assistant
    return (m == "chat" or m == "api") and m or "folder"
  end

  function A.settings()
    return { mode = A.mode(), key = prefs.apiKey or "", model = prefs.apiModel or "", address = prefs.apiAddress or "" }
  end

  -- Which service a key belongs to, from how it starts.
  local function serviceOf(key, address)
    address = trim(address)
    if address ~= "" then
      local url = address:gsub("/+$", "")
      if not url:find("/chat/completions$") then url = url .. "/chat/completions" end
      return { name = url:match("^%a+://([^/]+)") or "your address", format = "openai", url = url }
    end
    if key:find("^sk%-or%-") then return SERVICES.openrouter end
    if key:find("^sk%-ant%-") then return SERVICES.anthropic end
    if key:find("^AIza") then return SERVICES.google end
    if key:find("^sk%-") then return SERVICES.openai end
    return nil
  end

  -- What a key and model would be used as, or nil and why not.
  function A.describe(key, model, address)
    key, model = trim(key), trim(model)
    if key ~= "" and not key:match("^[%w%-_%.]+$") then
      return nil, "That does not look like an API key: copy it again, on its own."
    end
    if key == "" and trim(address) == "" then return nil, "Paste your API key first." end
    local service = serviceOf(key, address)
    if not service then
      return nil, "BitBrain cannot tell which service this key is for. Keys from OpenRouter (sk-or-...), "
        .. "Anthropic (sk-ant-...), OpenAI (sk-...) and Google (AIza...) work."
    end
    model = model ~= "" and model or service.model
    if not model then return nil, "Type the name of the model to use, as " .. service.name .. " lists it." end
    if not model:match("^[%w%-_%.:/@]+$") then return nil, "That model name has characters no service uses." end
    return { name = service.name, format = service.format, url = service.url, model = model, key = key }
  end

  -- Saves the choice from the Assistant window. Returns the sentence to show.
  function A.save(mode, key, model, address)
    if mode == "api" then
      local use, err = A.describe(key, model, address)
      if not use then return nil, err end
      prefs.apiKey, prefs.apiModel, prefs.apiAddress = use.key, trim(model), trim(address)
      prefs.assistant = "api"
      return true, "Requests now go to " .. use.model .. " through " .. use.name .. " when you ask for options."
    end
    prefs.assistant = mode == "chat" and "chat" or "folder"
    if mode == "chat" then
      return true, "Ask for options now copies the request: paste it into your chat, copy the whole answer, "
        .. "then press Paste reply."
    end
    return true, "Your assistant works in the shared folder. Ask it to answer the request that is waiting."
  end

  -- The service and model in use, or nil.
  function A.current()
    if A.mode() ~= "api" then return nil end
    return (A.describe(prefs.apiKey or "", prefs.apiModel or "", prefs.apiAddress or ""))
  end

  -- Sending ----------------------------------------------------------------------
  local function quoted(text) -- for curl's connection file
    return '"' .. tostring(text):gsub('[\\"]', "\\%0") .. '"'
  end

  local function connection(use, id)
    local lines = { "url = " .. quoted(use.url), "silent", "show-error", "max-time = 900",
                    "stderr = " .. quoted("api-error.txt"), "output = " .. quoted("api-response.part"),
                    "data-binary = " .. quoted("@api-request.json"),
                    "header = " .. quoted("Content-Type: application/json") }
    local function header(text) lines[#lines + 1] = "header = " .. quoted(text) end
    if use.format == "anthropic" then
      header("x-api-key: " .. use.key)
      header("anthropic-version: 2023-06-01")
      if FALLBACKS[use.model] then header("anthropic-beta: server-side-fallback-2026-07-01") end
    else
      if use.key ~= "" then header("Authorization: Bearer " .. use.key) end
      if use.name == "OpenRouter" then
        header("HTTP-Referer: https://github.com/Alexdlc5/bitbrain")
        header("X-Title: BitBrain")
      end
    end
    return table.concat(lines, "\n") .. "\n"
  end

  local function psQuote(path) return "'" .. path:gsub("'", "''") .. "'" end
  local function shQuote(path) return "'" .. path:gsub("'", "'\\''") .. "'" end

  -- The script reads the connection file and deletes it before curl starts, so
  -- the key is on disk only for that moment. It writes api-done.txt last.
  local function script(folder, cfg)
    if app.fs.pathSeparator == "\\" then
      return "\239\187\191" .. table.concat({
        "$ErrorActionPreference = 'SilentlyContinue'",
        "Set-Location -LiteralPath " .. psQuote(folder),
        "$cfg = Get-Content -Raw -LiteralPath " .. psQuote(cfg),
        "Remove-Item -LiteralPath " .. psQuote(cfg) .. " -Force",
        "$code = 127",
        "if (Get-Command curl.exe) { $cfg | & curl.exe -K - ; $code = $LASTEXITCODE }",
        "else { Set-Content -LiteralPath 'api-error.txt' -Value 'curl was not found' }",
        "Move-Item -LiteralPath 'api-response.part' -Destination 'api-response.json' -Force",
        "Set-Content -LiteralPath 'api-done.txt' -Value $code -Encoding ascii",
        "Remove-Item -LiteralPath $PSCommandPath -Force",
      }, "\r\n") .. "\r\n"
    end
    return table.concat({
      "cd " .. shQuote(folder) .. " || exit 1",
      "code=127",
      "exec 3< " .. shQuote(cfg),
      "rm -f " .. shQuote(cfg),
      "if command -v curl >/dev/null 2>&1; then curl -K - <&3; code=$?; else echo 'curl was not found' > api-error.txt; fi",
      "exec 3<&-",
      "mv -f api-response.part api-response.json 2>/dev/null",
      "echo $code > api-done.txt",
      'rm -f "$0"',
    }, "\n") .. "\n"
  end

  local function body(use, messages)
    if use.format == "anthropic" then
      local b = { model = use.model, max_tokens = 32000, system = SYSTEM, messages = messages }
      if FALLBACKS[use.model] then b.fallbacks = "default" end
      return b
    end
    local all = { { role = "system", content = SYSTEM } }
    for _, m in ipairs(messages) do all[#all + 1] = m end
    return { model = use.model, messages = all }
  end

  -- `paths(name)` is the path of a file in the job's folder; `folder` the folder.
  -- `messages` is the conversation so far: the request, and for a second
  -- attempt the earlier answer and what was wrong with it.
  local function send(id, folder, paths, messages)
    local use, err = A.current()
    if not use then return nil, err or "No API key is set: choose More... > Assistant." end
    for _, name in ipairs({ "api-response.json", "api-response.part", "api-done.txt", "api-error.txt" }) do
      F.remove(paths(name))
    end
    local ok
    ok, err = F.write(paths("api-request.json"), json.encode(body(use, messages)))
    if not ok then return nil, err end
    local safe = id:gsub("[^%w%-]", "")
    local cfg, run = "send-" .. safe .. ".cfg", "send-" .. safe .. (app.fs.pathSeparator == "\\" and ".ps1" or ".sh")
    ok, err = F.writePrivate(cfg, connection(use, id))
    if ok then ok, err = F.writePrivate(run, script(folder, F.privatePath(cfg))) end
    if ok then ok, err = F.launch(run) end
    if not ok then
      F.removePrivate(cfg)
      F.removePrivate(run)
      return nil, err
    end
    return true, use
  end

  function A.send(id, folder, paths, requestText)
    return send(id, folder, paths, { { role = "user", content = requestText } })
  end

  -- Sends the conversation again with the model's last answer and the problems
  -- found in it, so it can correct itself.
  function A.retry(id, folder, paths, answer, lines)
    local text = F.exists(paths("api-request.json")) and F.read(paths("api-request.json"))
    local sent = text and G.decode(text)
    if type(sent) ~= "table" or type(sent.messages) ~= "table" then return nil, "The request could not be read back." end
    local messages = {}
    for _, m in ipairs(sent.messages) do
      if m.role ~= "system" then messages[#messages + 1] = { role = m.role, content = m.content } end
    end
    messages[#messages + 1] = { role = "assistant", content = answer }
    messages[#messages + 1] = { role = "user", content = "Your reply was not accepted:\n- "
      .. table.concat(lines, "\n- ") .. "\nSend the whole corrected JSON." }
    return send(id, folder, paths, messages)
  end

  -- Receiving ----------------------------------------------------------------------
  local function firstLine(text)
    return trim(tostring(text or ""):match("^[^\r\n]*") or "")
  end

  local function textOf(reply)
    if type(reply) ~= "table" then return nil end
    if type(reply.content) == "table" and reply.type == "message" then -- Anthropic
      if reply.stop_reason == "refusal" then return nil, "The model declined to draw this. Try another wording." end
      local parts = {}
      for _, block in ipairs(reply.content) do
        if block.type == "text" and type(block.text) == "string" then parts[#parts + 1] = block.text end
      end
      return table.concat(parts, "\n")
    end
    local choice = type(reply.choices) == "table" and reply.choices[1]
    local message = type(choice) == "table" and choice.message
    if type(message) ~= "table" then return nil end
    if type(message.content) == "string" then return message.content end
    if type(message.content) == "table" then
      local parts = {}
      for _, part in ipairs(message.content) do
        if type(part) == "table" and type(part.text) == "string" then parts[#parts + 1] = part.text end
      end
      return table.concat(parts, "\n")
    end
    return nil
  end

  -- Looks for a finished answer in the job's folder. Returns nil while none is
  -- there, else { text = answer } or { problem = sentence }.
  function A.collect(paths)
    local done = paths("api-done.txt")
    if not F.exists(done) then return nil end
    local code = tonumber(trim(F.read(done) or ""))
    local raw = F.exists(paths("api-response.json")) and F.read(paths("api-response.json")) or ""
    local errText = F.exists(paths("api-error.txt")) and F.read(paths("api-error.txt")) or ""
    F.remove(done)
    local use = A.current()
    local where = use and use.name or "the service"
    local ok, reply = pcall(G.decode, raw)
    if not ok then reply = nil end
    if type(reply) == "table" and reply.error then
      local e = reply.error
      local said = type(e) == "table" and (e.message or e.type) or e
      return { problem = where .. " said: " .. firstLine(said) }
    end
    if code ~= 0 then
      local why = firstLine(errText)
      if why == "" then why = "curl stopped with code " .. tostring(code) end
      return { problem = "BitBrain could not reach " .. where .. " (" .. why .. ")." }
    end
    local text, why = textOf(reply)
    if not text then return { problem = why or (where .. " sent back something BitBrain cannot read.") } end
    if trim(text) == "" then return { problem = "The model sent back an empty answer. Ask again." } end
    return { text = text }
  end

  -- Leftovers from a send that never finished (Aseprite closed mid-send).
  function A.tidy()
    for _, name in ipairs(F.privateFiles()) do
      if name:match("^send%-") then F.removePrivate(name) end
    end
  end

  return A
end
