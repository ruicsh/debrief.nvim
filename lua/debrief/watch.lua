---Tour-file watcher: watches the tour file's directory for the agent's
---(re)write and reloads the HUD on change. Extracted from init.lua, which
---owns the request lifecycle that starts, stops and settles watches.
local M = {}

local hud = require("debrief.hud")
local agent_mod = require("debrief.agent")
local tour_mod = require("debrief.tour")
local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled
local uv = vim.uv or vim.loop

-- EmmyLua has no uv handle types; luv handles are userdata.
---@type userdata|nil
local watch_handle
---@type userdata|nil
local watch_timer
---@type string|nil
local watched_path
---@type string|nil
local watched_root
---@type string|nil
local watched_content

---Raw tour file content, or nil when unreadable.
---@param path string
---@return string|nil
function M.read_raw(path)
  local handle = io.open(path, "r")
  if not handle then
    return nil
  end
  local content = handle:read("*a")
  handle:close()
  return content
end

---@return string|nil
function M.path()
  return watched_path
end

---@return string|nil
function M.root()
  return watched_root
end

---@return string|nil
function M.content()
  return watched_content
end

---Forget the content baseline so the next reload re-reads the file even
---when its bytes match what the watcher last saw. `settle_delivery` (init)
---uses this after `start` has already baselined a just-written tour.
function M.invalidate_content()
  watched_content = nil
end

---Stop watching the tour file for agent rewrites.
function M.stop()
  if watched_path and debug_enabled() then
    debug_log("watch stop: " .. watched_path)
  end
  if watch_timer then
    watch_timer:stop()
    watch_timer:close()
    watch_timer = nil
  end
  if watch_handle then
    watch_handle:stop()
    watch_handle:close()
    watch_handle = nil
  end
  watched_path, watched_root, watched_content = nil, nil, nil
end

---Reload the watched tour when its content changed, keeping the current step
---so a rewrite mid-walkthrough does not restart the tour. False when the
---file is unchanged, missing, or no longer parses.
---@param path string
---@param opts? { quiet?: boolean } quiet suppresses the parse-failure warning (the caller reports it)
---@return boolean reloaded
---@return string|nil err why the reload was refused, when it was
function M.reload_if_changed(path, opts)
  local content = M.read_raw(path)
  if not content then
    if debug_enabled() then
      debug_log("watch reload " .. path .. ": file missing or unreadable")
    end
    return false, "file missing or unreadable"
  end
  if content == watched_content then
    if debug_enabled() then
      debug_log("watch reload " .. path .. ": unchanged")
    end
    return false
  end
  if debug_enabled() then
    debug_log("watch reload " .. path .. ": changed, reloading")
  end
  local tour, err = tour_mod.read(path, watched_root)
  if not tour then
    if debug_enabled() then
      debug_log("watch reload " .. path .. ": " .. tostring(err))
    end
    if not (opts and opts.quiet) then
      notify("Debrief update ignored: " .. tostring(err), vim.log.levels.WARN)
    end
    return false, err
  end
  watched_content = content
  hud.set_tour(tour, { keep_index = true })
  agent_mod.clear_tour_backup(path)
  return true
end

---Watch the tour file's directory for the agent's (re)write and reload on
---change. Watching the directory covers the file not existing yet when
---`:Debrief request` runs; unrelated events are filtered by comparing
---the file content before reloading.
---@param path string
---@param root? string directory step paths resolve against (nil: stored repo, else the file's directory)
function M.start(path, root)
  M.stop()
  watched_path = path
  watched_root = root
  watched_content = M.read_raw(path)
  local dir = vim.fn.fnamemodify(path, ":h")
  if debug_enabled() then
    debug_log(string.format("watch start: %s (dir=%s, file exists=%s)", path, dir, tostring(watched_content ~= nil)))
  end
  vim.fn.mkdir(dir, "p")
  watch_handle = uv.new_fs_event()
  if not watch_handle then
    watched_path, watched_root, watched_content = nil, nil, nil
    notify("failed to watch debrief directory: " .. dir, vim.log.levels.WARN)
    return
  end
  local ok = watch_handle:start(dir, {}, function()
    if watch_timer then
      watch_timer:stop()
    else
      watch_timer = uv.new_timer()
    end
    if not watch_timer then
      return
    end
    watch_timer:start(100, 0, function()
      vim.schedule(function()
        -- Show a first tour arriving or an already-open HUD; a rewrite
        -- while hidden must not pop the HUD back up. A requested or first
        -- tour takes focus and jumps the code to its step; other rewrites
        -- only repaint.
        local first_tour = hud.tour() == nil
        local show = hud.is_open() or first_tour
        local requested = hud.is_pending()
        if watched_path and M.reload_if_changed(watched_path) then
          notify("Debrief updated", vim.log.levels.INFO)
          if show then
            if requested or first_tour then
              hud.goto_index(hud.index())
            end
            hud.open({ focus = requested })
          end
        end
      end)
    end)
  end)
  if not ok then
    pcall(function()
      watch_handle:close()
    end)
    watch_handle = nil
    watched_path, watched_root, watched_content = nil, nil, nil
    notify("failed to watch debrief directory: " .. dir, vim.log.levels.WARN)
  end
end

return M
