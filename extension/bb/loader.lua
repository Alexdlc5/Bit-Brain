-- Module loader. Every file in bb/ has the shape
--   return function(import) local M = {} ... return M end
-- and is loaded once, by path, with dofile (which never asks the person for
-- permission). A module gets its neighbours by calling import("name").
return function(base)
  local cache = {}
  local function import(name)
    if cache[name] == nil then
      cache[name] = dofile(app.fs.joinPath(base, "bb", name .. ".lua"))(import) or true
    end
    return cache[name]
  end
  return import
end
