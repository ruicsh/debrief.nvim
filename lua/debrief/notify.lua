local M = {}

local uv = vim.uv or vim.loop

---@type boolean
local silent = false
---@type boolean
local debug_on = false

---Silence informational and warning messages (errors always surface: a
---failed load or a missing file must not fail quietly), and switch the
---diagnostic debug lines on or off.
---@param o? { silent?: boolean, debug?: boolean }
function M.setup(o)
  silent = o ~= nil and o.silent == true
  debug_on = o ~= nil and o.debug == true
end

---Whether `opts.debug` logging is on. Callers gate format-string building
---(and the agent-output loop) on it, so debug off costs no string work.
---@return boolean
function M.debug_enabled()
  return debug_on
end

---Report through `vim.notify` unless the user silenced the noise.
---@param msg string
---@param level number
function M.notify(msg, level)
  if silent and level < vim.log.levels.ERROR then
    return
  end
  vim.notify(msg, level, { title = "debrief.nvim" })
end

---Echo one timestamped (`HH:MM:SS.mmm`, local wall clock) diagnostic line
---into the message history when `opts.debug` is on, so it stays readable
---in `:messages` after the fact. `nvim_echo` with
---history on purpose: a custom `vim.notify` (noice and friends) must not
---swallow the lines the user turned debug on to see, and `opts.silent`
---does not mute them either. No-op when debug is off, so call sites log
---unconditionally.
---@param msg string
function M.debug(msg)
  if not debug_on then
    return
  end
  local sec, usec = uv.gettimeofday()
  local ms = math.floor(usec / 1000)
  ---@type string
  local hms = os.date("%H:%M:%S", sec)
  local timestamp = string.format("%s.%03d", hms, ms)
  local line = "[" .. timestamp .. "] [debrief] " .. msg
  if vim.in_fast_event() then
    vim.schedule(function()
      vim.api.nvim_echo({ { line, "Comment" } }, true, {})
    end)
  else
    vim.api.nvim_echo({ { line, "Comment" } }, true, {})
  end
end

return M
