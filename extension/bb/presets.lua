-- Choices offered when starting a piece: canvas sizes and palettes.
-- The palette ids are the ones bundled with Aseprite.
return function(import)
  local function size(side, default)
    return { label = side .. " x " .. side, w = side, h = side, default = default or nil }
  end

  local palettes = { { label = "Keep the current palette", id = false } }
  for _, id in ipairs({ "DB16", "DB32", "PICO-8", "EDG16", "EDG32", "Zughy-32", "Rosy-42",
                        "BubbleGum16", "mail24", "nyx8", "Game Boy", "ARNE16", "ARNE32" }) do
    palettes[#palettes + 1] = { label = id, id = id }
  end

  return {
    sizes = { size(16), size(24), size(32, true), size(48), size(64), { label = "Custom", custom = true } },
    palettes = palettes,
  }
end
