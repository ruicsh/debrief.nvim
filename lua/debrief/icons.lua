---File icons from nvim-web-devicons for the HUD: glyph + `DevIcon*`
---group per path, or nothing when the plugin is absent or errors. The
---module resolves once per paint (`resolver`) and the closure reuses
---it per row, so a lazy-loaded devicons still lights up on the next
---repaint without a failed require per row.
local M = {}

---Resolve nvim-web-devicons and return the per-path lookup, or nil
---when the plugin is absent or malformed.
---@return fun(path: string): (string, string|nil)|nil
function M.resolver()
  local ok, devicons = pcall(require, "nvim-web-devicons")
  if not ok or type(devicons) ~= "table" or type(devicons.get_icon) ~= "function" then
    return nil
  end
  ---@param path string
  ---@return string icon
  ---@return string|nil group
  local function for_path(path)
    local filename = path:match("[^/\\]*$") or path
    -- Devicons lowercases the name but not the extension we pass
    -- separately, so lower here: `FOO.MD` must hit the md table.
    local ext = filename:lower():match("%.([^%.]+)$")
    local icon_ok, icon, group = pcall(devicons.get_icon, filename, ext, { default = true })
    if not icon_ok or type(icon) ~= "string" then
      return "", nil
    end
    return icon, type(group) == "string" and group or nil
  end
  return for_path
end

---One-off icon for `path`, resolving the module fresh (tests).
---@param path string
---@return string icon
---@return string|nil group
function M.for_path(path)
  local resolve = M.resolver()
  if not resolve then
    return "", nil
  end
  return resolve(path)
end

return M
