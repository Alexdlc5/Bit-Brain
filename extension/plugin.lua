-- BitBrain: human-directed, AI-assisted pixel art and animation.
-- Sprite > BitBrain opens the window; the workflow itself lives in bb/.
local ui

function init(plugin)
  local import = dofile(app.fs.joinPath(plugin.path, "bb", "loader.lua"))(plugin.path)
  ui = import("ui")
  ui.setup(plugin, import)

  plugin:newMenuSeparator { group = "sprite_crop" }
  plugin:newMenuGroup { id = "bitbrain", title = "BitBrain", group = "sprite_crop" }
  local function command(id, title, fn)
    plugin:newCommand { id = id, title = title, group = "bitbrain", onclick = fn }
  end
  command("BitBrain", "Open / Close Window", function() ui.toggle() end)
  -- The rest are here so that they can be given keys in Edit > Keyboard Shortcuts.
  command("BitBrainAsk", "Ask for Options", function() ui.press("ask") end)
  command("BitBrainNext", "Preview Next Option", function() ui.press("next") end)
  command("BitBrainPrev", "Preview Previous Option", function() ui.press("prev") end)
  command("BitBrainUse", "Use Previewed Option", function() ui.press("use") end)
  command("BitBrainApprove", "Approve Step", function() ui.press("approve") end)
end

function exit(plugin)
  if ui then ui.close() end
end
