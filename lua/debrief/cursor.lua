---HUD cursor colouring: `guicursor` is global-only, so the HUD cursor can
---only be recoloured by swapping it on WinEnter/WinLeave. Extracted from
---hud.lua, which owns the window; this module owns the swap alone.
local M = {}

-- `guicursor` saved while the HUD is focused, and the value applied in its
-- place; both nil while the HUD is unfocused.
---@type string|nil
local saved_guicursor
---@type string|nil
local applied_guicursor

---Point `DebriefHudCursor` at the current-step row colours, so a cursor
---coloured with it merges into that row. A side `DebriefCurrent` leaves
---unset (it is background-only by default) falls back to `Normal`, which is
---what the row paints there. Returns false when the colours cannot be
---resolved, leaving the cursor alone.
---@return boolean defined
function M.define()
  local current = vim.api.nvim_get_hl(0, { link = false, name = "DebriefCurrent" })
  local normal = vim.api.nvim_get_hl(0, { link = false, name = "Normal" })
  local fg = current.fg or normal.fg
  local bg = current.bg or normal.bg
  if fg == nil or bg == nil then
    return false
  end
  vim.api.nvim_set_hl(0, "DebriefHudCursor", { bg = bg, fg = fg })
  return true
end

---Swap the global `guicursor` for one colouring the normal-mode cursor with
---`DebriefHudCursor`, so the cursor sits invisibly on the highlighted step
---instead of duplicating its highlight. No-op when already swapped. The
---swap covers normal mode only: the HUD keys are normal-mode, and a
---command-line cursor stays the user's.
function M.apply()
  if saved_guicursor ~= nil then
    return
  end
  if not M.define() then
    return
  end
  local original = vim.o.guicursor
  -- Strip `n` from the original entries first, so the HUD entry below is
  -- the only normal-mode entry in the applied value.
  local entries = {}
  for entry in original:gmatch("[^,]+") do
    local modes, style = entry:match("^([^:]*):(.*)$")
    if modes and style then
      local kept = {}
      for mode in modes:gmatch("[^-]+") do
        if mode ~= "n" then
          table.insert(kept, mode)
        end
      end
      if #kept > 0 then
        table.insert(entries, table.concat(kept, "-") .. ":" .. style)
      end
    end
  end
  table.insert(entries, "n:block-DebriefHudCursor")
  local applied = table.concat(entries, ",")
  saved_guicursor = original
  applied_guicursor = applied
  vim.o.guicursor = applied
end

---Undo `M.apply`, unless `guicursor` changed under us while the HUD held
---focus (a colorscheme or the user set it): restoring then would clobber
---their newer value.
function M.restore()
  if saved_guicursor == nil then
    return
  end
  local saved = saved_guicursor
  local applied = applied_guicursor
  saved_guicursor = nil
  applied_guicursor = nil
  if vim.o.guicursor == applied then
    vim.o.guicursor = saved
  end
end

return M
