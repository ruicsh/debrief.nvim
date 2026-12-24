---Option validation for `setup`: unknown keys and mistyped fields warn by
---dotted name and drop to nil, so downstream code only ever sees
---well-shaped values. Validation runs on a deep copy: the caller's opts
---table (often owned by the plugin manager) is never mutated. Extracted
---from init.lua, which owns wiring the validated opts into the modules.
local M = {}

local notify = require("debrief.notify").notify
local prompt_mod = require("debrief.prompt")

---Collect names in `tbl` that `allowed` does not list, dotted with `prefix`,
---so a typo'd option warns by name instead of being silently ignored.
---@param tbl any
---@param allowed table<string, boolean>
---@param prefix string
---@param out string[]
local function collect_unknown(tbl, allowed, prefix, out)
  if type(tbl) ~= "table" then
    return
  end
  for key in pairs(tbl) do
    if not allowed[key] then
      table.insert(out, prefix .. tostring(key))
    end
  end
end

---Whether `v` names a HUD corner. Parameter is `any`: the annotation on
---`DebriefHudOpts.position` already narrows callers to the four names.
---@param v any
---@return boolean
local function is_corner(v)
  return v == "top_right" or v == "top_left" or v == "bottom_right" or v == "bottom_left"
end

---Validate an agent-like options table (agent/sidekick): must be a table,
---`tool`/`model` strings. Bad fields warn by dotted name and drop to nil.
---@param tbl any
---@param name string
---@return table|nil
local function check_agent_opts(tbl, name)
  if tbl == nil then
    return nil
  end
  if type(tbl) ~= "table" then
    notify(string.format("debrief option %s must be a table, got %s", name, type(tbl)), vim.log.levels.WARN)
    return nil
  end
  if tbl.tool ~= nil and type(tbl.tool) ~= "string" then
    notify(string.format("debrief option %s.tool must be a string, got %s", name, type(tbl.tool)), vim.log.levels.WARN)
    tbl.tool = nil
  end
  if tbl.model ~= nil and type(tbl.model) ~= "string" then
    notify(
      string.format("debrief option %s.model must be a string, got %s", name, type(tbl.model)),
      vim.log.levels.WARN
    )
    tbl.model = nil
  end
  if tbl.timeout ~= nil and (type(tbl.timeout) ~= "number" or tbl.timeout <= 0) then
    notify(
      string.format("debrief option %s.timeout must be a positive number, got %s", name, tostring(tbl.timeout)),
      vim.log.levels.WARN
    )
    tbl.timeout = nil
  end
  return tbl
end

---Validate user opts, returning a sanitized deep copy (nil in, nil out).
---Bad fields warn by dotted name and drop to nil on the copy only.
---@param opts? table
---@return table|nil
function M.validate(opts)
  if opts == nil then
    return nil
  end
  local out = vim.deepcopy(opts)
  local unknown = {}
  collect_unknown(
    out,
    { path = true, silent = true, debug = true, hud = true, agent = true, sidekick = true, request = true },
    "",
    unknown
  )
  collect_unknown(out.hud, { position = true, width = true, border = true, devicons = true }, "hud.", unknown)
  collect_unknown(out.agent, { tool = true, model = true, timeout = true }, "agent.", unknown)
  collect_unknown(out.sidekick, { tool = true, model = true, timeout = true }, "sidekick.", unknown)
  collect_unknown(out.request, { sink = true, base = true }, "request.", unknown)
  table.sort(unknown)
  if #unknown > 0 then
    notify("Unknown debrief option(s): " .. table.concat(unknown, ", "), vim.log.levels.WARN)
  end
  if out.path ~= nil and type(out.path) ~= "string" then
    notify(string.format("debrief option path must be a string, got %s", type(out.path)), vim.log.levels.WARN)
    out.path = nil
  end
  if out.silent ~= nil and type(out.silent) ~= "boolean" then
    notify(string.format("debrief option silent must be a boolean, got %s", type(out.silent)), vim.log.levels.WARN)
    out.silent = nil
  end
  if out.debug ~= nil and type(out.debug) ~= "boolean" then
    notify(string.format("debrief option debug must be a boolean, got %s", type(out.debug)), vim.log.levels.WARN)
    out.debug = nil
  end
  if out.hud ~= nil then
    if type(out.hud) ~= "table" then
      notify(string.format("debrief option hud must be a table, got %s", type(out.hud)), vim.log.levels.WARN)
      out.hud = nil
    else
      if out.hud.position ~= nil and not is_corner(out.hud.position) then
        notify(
          string.format("debrief option hud.position must be a corner name, got %s", tostring(out.hud.position)),
          vim.log.levels.WARN
        )
        out.hud.position = nil
      end
      if out.hud.width ~= nil and (type(out.hud.width) ~= "number" or out.hud.width <= 0 or out.hud.width >= 1) then
        notify(
          string.format("debrief option hud.width must be a number in (0, 1), got %s", tostring(out.hud.width)),
          vim.log.levels.WARN
        )
        out.hud.width = nil
      end
      if out.hud.border ~= nil and type(out.hud.border) ~= "string" and type(out.hud.border) ~= "table" then
        notify(
          string.format("debrief option hud.border must be a string or table, got %s", type(out.hud.border)),
          vim.log.levels.WARN
        )
        out.hud.border = nil
      end
      if out.hud.devicons ~= nil and type(out.hud.devicons) ~= "boolean" then
        notify(
          string.format("debrief option hud.devicons must be a boolean, got %s", type(out.hud.devicons)),
          vim.log.levels.WARN
        )
        out.hud.devicons = nil
      end
    end
  end
  out.agent = check_agent_opts(out.agent, "agent")
  if out.sidekick ~= nil then
    notify("debrief option sidekick is deprecated; use agent.tool", vim.log.levels.WARN)
  end
  out.sidekick = check_agent_opts(out.sidekick, "sidekick")
  if out.sidekick ~= nil then
    out.agent = out.agent or {}
    for _, field in ipairs({ "tool", "model", "timeout" }) do
      if out.agent[field] == nil then
        out.agent[field] = out.sidekick[field]
      end
    end
  end
  if out.request ~= nil then
    if type(out.request) ~= "table" then
      notify(string.format("debrief option request must be a table, got %s", type(out.request)), vim.log.levels.WARN)
      out.request = nil
    else
      if out.request.sink ~= nil and type(out.request.sink) ~= "function" then
        notify(
          string.format("debrief option request.sink must be a function, got %s", type(out.request.sink)),
          vim.log.levels.WARN
        )
        out.request.sink = nil
      end
      if out.request.base ~= nil and not prompt_mod.is_valid_base_shape(out.request.base) then
        notify(
          string.format(
            "debrief option request.base must be a git ref (ref characters, no leading -, no ..), got %s",
            tostring(out.request.base)
          ),
          vim.log.levels.WARN
        )
        out.request.base = nil
      end
    end
  end
  return out
end

return M
