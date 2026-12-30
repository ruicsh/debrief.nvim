local M = {}

local hud = require("debrief.hud")
local tour_mod = require("debrief.tour")
local prompt_mod = require("debrief.prompt")
local agent_mod = require("debrief.agent")
local watch_mod = require("debrief.watch")
local config_mod = require("debrief.config")
local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled

local initialized = false

---Monotonic id of the in-flight `:Debrief request`; bumped on close and on
---toggle-cancel so a late agent completion from a superseded request is ignored.
local request_gen = 0
---Watch state to restore when a pending request is cancelled or fails.
---@type { path: string|nil, root: string|nil }|nil
local pending_prev_watch

---Restore the watch that predates a pending request, or stop watching when
---there was none. Consumes the snapshot taken in `M.request`.
local function restore_prev_watch()
  local prev = pending_prev_watch
  pending_prev_watch = nil
  local prev_path = prev and prev.path or nil
  if prev_path then
    debug_log("request settled without a tour: restoring previous watch " .. prev_path)
    watch_mod.start(prev_path, prev and prev.root or nil)
  else
    debug_log("request settled without a tour: no previous watch to restore")
    watch_mod.stop()
  end
end

---Repository root step paths resolve against for a tour at `path`: only
---the configured/store tour (which may live outside the repo) gets this
---override, rescuing steps even when the agent wrote no stored `repo`.
---An explicit path keeps resolving against its stored repo or its own
---directory (a store-dir file falls back to the cwd git root in `read`).
---@param path string
---@return string|nil
local function store_root(path)
  local repo_root = tour_mod.git_root(vim.fn.getcwd()) or vim.fn.getcwd()
  if path == tour_mod.default_path() or path == tour_mod.store_path(repo_root) then
    return repo_root
  end
  return nil
end

---Load the tour at `path` (default: the configured path in this repository),
---jump to its first step, show the HUD, and watch the file for rewrites.
---@param path? string
---@return boolean loaded
function M.load(path)
  ---@type string
  local target
  if path then
    target = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
  else
    target = tour_mod.default_path()
  end
  local root = store_root(target)
  if debug_enabled() then
    debug_log(string.format("load: %s (root=%s)", target, tostring(root)))
  end
  local tour, err = tour_mod.read(target, root)
  if not tour then
    debug_log("load failed: " .. tostring(err))
    notify(tostring(err), vim.log.levels.ERROR)
    return false
  end
  local status = hud.set_tour(tour)
  if status.stale then
    notify("Debrief may be stale: " .. status.stale .. " at " .. target, vim.log.levels.WARN)
  end
  if status.missing_count > 0 then
    notify(string.format("Debrief has %d missing file(s) at %s", status.missing_count, target), vim.log.levels.WARN)
  end
  -- Local validation is warn-only, like the stale/missing badges: a tour
  -- with anchor misses, blank whys, duplicate locations, or uncovered
  -- changed files still loads and walks.
  local found_validation = status.validation
  if found_validation then
    -- Shared fragments with the HUD title; name the uncovered files here
    -- where there is room (the uncovered fragment is first when present).
    local parts = tour_mod.validation_fragments(found_validation)
    if found_validation.uncovered_count > 0 then
      local names = {}
      for i, uncovered_path in ipairs(found_validation.uncovered) do
        if i > 5 then
          names[#names + 1] = string.format("... and %d more", found_validation.uncovered_count - 5)
          break
        end
        names[#names + 1] = uncovered_path
      end
      parts[1] = parts[1] .. " file(s): " .. table.concat(names, ", ")
    end
    if #parts > 0 then
      notify("Debrief validation: " .. table.concat(parts, "; ") .. " at " .. target, vim.log.levels.WARN)
    end
  end
  watch_mod.start(target, root)
  hud.goto_index(1)
  hud.open({ focus = false })
  return true
end

---Open the tour HUD and land on the current step, loading the configured
---tour first when none is in hand. Focus goes to the HUD so `]t`/`[t` walk
---from the keyboard; each walk step jumps the code and returns focus here.
---@return boolean opened
function M.open()
  local loaded = hud.tour()
  if not loaded then
    debug_log("open: no tour loaded, loading the default path")
    return M.load()
  end
  if debug_enabled() then
    debug_log(string.format("open: step %d/%d path=%s", hud.index(), #loaded.steps, loaded.path))
  end
  hud.resume()
  return hud.open({ focus = true })
end

---Settle a delivered request at `path`: start watching it, and when the
---delivery already ran to completion (`completed`, or a content change
---since the request began — a plain-`done(true)` sink that wrote first)
---load the written tour and focus the HUD. The watcher baseline would
---otherwise swallow a file written before the watch read it.
---@param path string
---@param completed boolean
---@param baseline string|nil tour file content when the request began
local function settle_delivery(path, completed, baseline)
  local pre_content = watch_mod.content()
  watch_mod.start(path, store_root(path))
  local content = watch_mod.read_raw(path)
  if not completed and content ~= nil and content ~= baseline then
    completed = true
  end
  if not completed then
    debug_log("request delivered (not completed): watching " .. path .. " for the tour file")
    pending_prev_watch = nil
    return
  end
  if content == nil then
    debug_log("request completed but no tour file at " .. path)
    agent_mod.restore_tour_backup(path)
    notify("Agent finished but wrote no debrief at " .. path, vim.log.levels.ERROR)
    hud.clear_pending()
    restore_prev_watch()
    return
  end
  local current = hud.tour()
  local already = pre_content ~= nil and pre_content == content and current ~= nil and current.path == path
  if already then
    debug_log("request completed: tour at " .. path .. " unchanged, already loaded")
    agent_mod.clear_tour_backup(path)
    pending_prev_watch = nil
    hud.clear_pending()
    hud.resume()
    hud.open({ focus = true })
    return
  end
  watch_mod.invalidate_content()
  local reloaded, reload_err = watch_mod.reload_if_changed(path, { quiet = true })
  if reloaded then
    debug_log("request completed: loaded tour at " .. path)
    agent_mod.clear_tour_backup(path)
    pending_prev_watch = nil
    notify("Debrief updated", vim.log.levels.INFO)
    hud.resume()
    hud.open({ focus = true })
  else
    -- Keep the written file and the watch just started on `path`:
    -- stopping here would strand a fixable tour file unwatched until the
    -- next manual load, and restoring over it would discard the fixable
    -- text (the previous tour stays in its backup until a reload lands).
    debug_log("request completed: reload of " .. path .. " failed (" .. tostring(reload_err) .. "), keeping watch")
    watch_mod.invalidate_content()
    watch_mod.start(path, store_root(path))
    pending_prev_watch = nil
    hud.clear_pending()
    notify(
      "Agent finished but the tour at " .. path .. " could not be loaded: " .. tostring(reload_err),
      vim.log.levels.ERROR
    )
  end
end

---Delivery label for the pending HUD: the resolved agent name,
---"custom sink", or nil for the clipboard fallback.
---@return string|nil
local function pending_label()
  if agent_mod.has_sink() then
    return "custom sink"
  end
  local name, err = agent_mod.resolve_agent()
  if err or not name then
    return nil
  end
  return name
end

---Ask the agent to write a tour for the current round, then watch for it.
---A direct agent (or a sink passing `completed` to `done`) reports
---completion only once it has run to completion — the tour file exists
---already and the watcher's content baseline would swallow it — so
---`settle_delivery` loads it right away and focuses the HUD on its step
---(a watcher arrival for a pending request does the same).
---@param base? string explicit diff base for this round
function M.request(base)
  request_gen = request_gen + 1
  local gen = request_gen
  pending_prev_watch = { path = watch_mod.path(), root = watch_mod.root() }
  -- Path and baseline are read once, before delivery: the watcher content
  -- cannot serve as the baseline, as it is nil when no tour is loaded yet
  -- a previous round's file may sit at the path.
  local path, root = prompt_mod.context()
  local baseline = watch_mod.read_raw(path)
  watch_mod.start(path, store_root(path))
  if debug_enabled() then
    debug_log(
      string.format(
        "request: gen=%d path=%s root=%s base=%s baseline=%s",
        gen,
        path,
        root,
        tostring(base),
        baseline ~= nil and "present" or "absent"
      )
    )
  end
  hud.show_pending(pending_label())
  prompt_mod.request(path, root, function(delivered_path, _, completed)
    if gen ~= request_gen then
      if debug_enabled() then
        debug_log(string.format("request gen=%d: ignoring late delivery (current gen=%d)", gen, request_gen))
      end
      return
    end
    settle_delivery(delivered_path, completed, baseline)
  end, function(_, reason)
    if gen ~= request_gen then
      if debug_enabled() then
        debug_log(string.format("request gen=%d: ignoring late failure (current gen=%d)", gen, request_gen))
      end
      return
    end
    debug_log("request failed: delivery reported failure, clearing pending")
    if reason == "tour_unloadable" then
      -- The agent wrote a tour that does not load (kept in place by the
      -- delivery gate): keep watching `path` so fixing the file loads
      -- it, instead of restoring a previous watch that may not cover it.
      pending_prev_watch = nil
      watch_mod.start(path, store_root(path))
    else
      restore_prev_watch()
    end
    hud.clear_pending()
  end, base)
end

---Close the HUD, forget the tour, and stop watching its file.
function M.close()
  debug_log("close: cancelling any request, stopping the watch, forgetting the tour")
  request_gen = request_gen + 1
  agent_mod.cancel()
  pending_prev_watch = nil
  watch_mod.stop()
  hud.close()
end

---Toggle the HUD: hide it when visible (keeping the tour, step, and file
---watch, so showing again resumes mid-tour), show it at the current step
---when hidden, and load the configured tour when none is in hand. With a
---pending request in flight, toggle cancels the wait instead of hiding.
---`:Debrief close` remains the full stop.
---@return boolean visible true when the HUD is shown after the toggle
function M.toggle()
  if hud.is_pending() then
    debug_log("toggle: cancelling the pending request")
    request_gen = request_gen + 1
    agent_mod.cancel()
    restore_prev_watch()
    hud.clear_pending()
    return hud.is_open()
  end
  if hud.is_open() then
    debug_log("toggle: hiding the HUD (tour, step, and watch kept)")
    hud.hide()
    return false
  end
  if hud.tour() then
    return M.open()
  end
  if watch_mod.path() then
    debug_log("toggle: no tour in hand but a watch is running; stopping it")
    request_gen = request_gen + 1
    pending_prev_watch = nil
    watch_mod.stop()
    hud.clear_pending()
    return false
  end
  local opened = M.open()
  if opened then
    hud.focus()
  end
  return opened
end

---Step count for `next`/`prev`: an explicit numeric arg (`:Debrief next 3`)
---wins, else the count prefix on the invoking mapping, else 1.
---@param arg? string
---@return number
local function step_count(arg)
  local n = tonumber(arg)
  if n and n > 0 and n == math.floor(n) then
    return n
  end
  return vim.v.count1
end

---Subcommand table: adding one does not grow another conditional in the
---dispatcher.
---@type table<string, fun(arg?: string)|nil>
local subcommands = {
  open = function()
    M.open()
  end,
  toggle = function()
    M.toggle()
  end,
  load = function(arg)
    M.load(arg)
  end,
  next = function(arg)
    hud.next(step_count(arg))
  end,
  prev = function(arg)
    hud.prev(step_count(arg))
  end,
  ["also-next"] = function(arg)
    hud.also_next(step_count(arg))
  end,
  ["also-prev"] = function(arg)
    hud.also_prev(step_count(arg))
  end,
  first = function()
    hud.goto_index(1)
  end,
  last = function()
    local tour = hud.tour()
    if tour then
      hud.goto_index(#tour.steps)
    else
      hud.goto_index(1)
    end
  end,
  request = function(arg)
    M.request(arg)
  end,
  prompt = function(arg)
    local path, root = prompt_mod.context()
    local text = prompt_mod.build(path, root, arg)
    vim.fn.setreg("+", text)
    notify("Debrief prompt copied to the clipboard", vim.log.levels.INFO)
  end,
  path = function()
    local tour = hud.tour()
    notify(tour and tour.path or tour_mod.default_path(), vim.log.levels.INFO)
  end,
  close = function()
    M.close()
  end,
}

local subcommand_names = {}
for name in pairs(subcommands) do
  table.insert(subcommand_names, name)
end
table.sort(subcommand_names)

---Run a `:Debrief` subcommand. The user command forwards its args here,
---so the dispatch is callable without registering the command.
---@param fargs string[]
function M._command(fargs)
  local name = fargs[1] or "open"
  if debug_enabled() then
    debug_log("command: " .. name .. (fargs[2] and (" " .. fargs[2]) or ""))
  end
  local run = subcommands[name]
  if run then
    run(fargs[2])
    return
  end
  notify(
    string.format("Unknown :Debrief subcommand %q; use %s", fargs[1], table.concat(subcommand_names, ", ")),
    vim.log.levels.WARN
  )
end

---Define the plugin highlights unless the user already has. `DebriefLine`
---and `DebriefCurrent` share a background-only spec on purpose: as a
---`line_hl_group` it would otherwise paint `Visual`'s foreground (or cterm
---foreground) over every syntax foreground on the step's lines, flattening
---the code to one color. With no foreground of its own, syntax colors keep
---theirs on the Visual background. `DebriefTitle` links to `Function`,
---so the HUD window title takes the theme's accent colour while focused;
---`DebriefTitleDim` links to `Comment` for the unfocused title.
---`DebriefVisited` and `DebriefWhy` also link to `Comment`.
---`DebriefFile` links to `Directory`, so step filenames read apart from the
---location line's number, suffix, and why text around them.
---`DebriefAlsoFile` links to `Comment`, dimming annex (`also`) filenames
---so they recede behind the step's main file.
---`DebriefLineRange` also links to `Comment`, dimming the `:line` suffix
---beside the filename. `DebriefStatus` also links to `Comment`, dimming
---the status icons beside the filename like the line ranges.
local function define_highlights()
  local visual = vim.api.nvim_get_hl(0, { name = "Visual", link = false })
  -- Some schemes give Visual only a foreground; fall back to it, else link.
  local bg = visual.bg
  if bg == nil then
    bg = visual.fg
  end
  ---@type table
  local spec
  if bg ~= nil then
    spec = { bg = bg, default = true }
  else
    spec = { link = "Visual", default = true }
  end
  vim.api.nvim_set_hl(0, "DebriefCurrent", spec)
  vim.api.nvim_set_hl(0, "DebriefLine", spec)
  vim.api.nvim_set_hl(0, "DebriefTitle", { link = "Function", default = true })
  vim.api.nvim_set_hl(0, "DebriefTitleDim", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "DebriefVisited", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "DebriefWhy", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "DebriefFile", { link = "Directory", default = true })
  vim.api.nvim_set_hl(0, "DebriefAlsoFile", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "DebriefLineRange", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "DebriefStatus", { link = "Comment", default = true })
end

---Attach debrief to a walkthrough loop: the agent writes a JSON tour of
---its round, the HUD walks it in logical order.
---@param opts? { path?: string, silent?: boolean, debug?: boolean, hud?: DebriefHudOpts, agent?: { tool?: string, model?: string, timeout?: number }, request?: { sink?: DebriefRequestOpts["sink"], base?: string, diff_lines?: number } }
---`path` is the tour file (absolute, or relative to the git root); unset, the
---tour lives in the per-(repository, branch) store under the data dir. `hud`
---places the floating HUD. `agent.tool` names the direct headless agent
---adapter that receives the tour prompt (nil auto-detects the first
---installed one). `agent.timeout` bounds a direct run (default 180 seconds) before
---the agent is timed out and killed. `request.sink` replaces the direct
---agent with a function that receives the prompt. `request.base` names the
---ref a round is diffed against (an explicit `:Debrief request <base>` arg
---wins; the upstream is the default). `request.diff_lines` bounds the
---numbered-diff lines baked into each prompt section, fair-shared across
---files (default 1000). `silent` mutes info and warnings;
---errors still show. `debug` echoes `HH:MM:SS.mmm`-timestamped diagnostic
---lines (loads, watches, requests, steps, agent spawn/exit/output) to
---`:messages`.
---The caller's table is never mutated.
function M.setup(opts)
  -- plugin/debrief.lua calls setup() with no opts after the user's
  -- config has already called setup(opts); skip it so config is not reset.
  if opts == nil and initialized then
    return
  end

  if opts ~= nil and type(opts) ~= "table" then
    notify(string.format("debrief options must be a table, got %s", type(opts)), vim.log.levels.WARN)
    opts = nil
  end

  require("debrief.notify").setup(opts)

  opts = config_mod.validate(opts)

  debug_log("setup: debug logging on")
  tour_mod.setup(opts and opts.path)
  hud.setup(opts and opts.hud)
  agent_mod.setup({
    agent = opts and opts.agent and opts.agent.tool,
    model = opts and opts.agent and opts.agent.model,
    timeout = opts and opts.agent and opts.agent.timeout,
    sink = opts and opts.request and opts.request.sink,
  })
  prompt_mod.setup({
    base = opts and opts.request and opts.request.base,
    diff_lines = opts and opts.request and opts.request.diff_lines,
  })

  if initialized then
    return
  end

  local augroup = vim.api.nvim_create_augroup("debrief", { clear = true })
  -- A colorscheme clears plugin highlights; redefine them from the new
  -- scheme's colors. `default = true` keeps any user definition that
  -- survives (or is set by a later-loaded colorscheme hook).
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = augroup,
    callback = define_highlights,
  })
  define_highlights()
  vim.api.nvim_create_autocmd("VimResized", {
    group = augroup,
    callback = function()
      vim.schedule(function()
        if hud.is_open() then
          hud.open({ focus = false })
        end
      end)
    end,
  })

  vim.api.nvim_create_user_command("Debrief", function(args)
    M._command(args.fargs)
  end, {
    nargs = "*",
    desc = "Open, load, walk, request, or close the debrief",
    complete = function(arglead, cmdline)
      -- Past the `load` subcommand, it takes a file path.
      if cmdline:find("^%S+%s+load%s") then
        return vim.fn.getcompletion(arglead, "file")
      end
      if cmdline:find("^%S+%s+request%s") or cmdline:find("^%S+%s+prompt%s") then
        local out = vim.fn.systemlist({
          "git",
          "-C",
          vim.fn.getcwd(),
          "for-each-ref",
          "--format=%(refname:short)",
          "refs/heads",
          "refs/remotes",
          "refs/tags",
        })
        if vim.v.shell_error ~= 0 then
          return {}
        end
        table.insert(out, "HEAD")
        table.sort(out)
        return vim.tbl_filter(function(ref)
          return ref:find("^" .. vim.pesc(arglead), 1) ~= nil
        end, out)
      end
      return vim.tbl_filter(function(name)
        return name:find("^" .. vim.pesc(arglead)) ~= nil
      end, subcommand_names)
    end,
  })

  initialized = true
end

---@return DebriefTour|nil
function M.tour()
  return hud.tour()
end

---@return number current step index, 1-based; 1 when no tour is loaded
function M.current()
  return hud.index()
end

---@param count? number steps to walk
---@return boolean
function M.next(count)
  return hud.next(count)
end

---@param count? number steps to walk
---@return boolean
function M.prev(count)
  return hud.prev(count)
end

---Next annex (`also`) location within the current step (wraps to main).
---@param count? number locations to cycle
---@return boolean
function M.also_next(count)
  return hud.also_next(count)
end

---Previous annex (`also`) location within the current step (wraps to last).
---@param count? number locations to cycle
---@return boolean
function M.also_prev(count)
  return hud.also_prev(count)
end

return M
