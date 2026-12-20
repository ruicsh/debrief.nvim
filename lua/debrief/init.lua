local M = {}

local hud = require("debrief.hud")
local tour_mod = require("debrief.tour")
local prompt_mod = require("debrief.prompt")
local notify = require("debrief.notify").notify

local initialized = false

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
---Monotonic id of the in-flight `:Debrief request`; bumped on close and on
---toggle-cancel so a late agent completion from a superseded request is ignored.
local request_gen = 0
---Watch state to restore when a pending request is cancelled or fails.
---@type { path: string|nil, root: string|nil }|nil
local pending_prev_watch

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

---Stop watching the tour file for agent rewrites.
local function stop_watch()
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

---Raw tour file content, or nil when unreadable.
---@param path string
---@return string|nil
local function read_raw(path)
  local handle = io.open(path, "r")
  if not handle then
    return nil
  end
  local content = handle:read("*a")
  handle:close()
  return content
end

---Reload the watched tour when its content changed, keeping the current step
---so a rewrite mid-walkthrough does not restart the tour. False when the
---file is unchanged, missing, or no longer parses.
---@param path string
---@return boolean reloaded
local function reload_if_changed(path)
  local content = read_raw(path)
  if not content or content == watched_content then
    return false
  end
  local tour, err = tour_mod.read(path, watched_root)
  if not tour then
    notify("Debrief update ignored: " .. tostring(err), vim.log.levels.WARN)
    return false
  end
  watched_content = content
  hud.set_tour(tour, { keep_index = true })
  return true
end

---Watch the tour file's directory for the agent's (re)write and reload on
---change. Watching the directory covers the file not existing yet when
---`:Debrief request` runs; unrelated events are filtered by comparing
---the file content before reloading.
---@param path string
---@param root? string directory step paths resolve against (nil: stored repo, else the file's directory)
local function start_watch(path, root)
  stop_watch()
  watched_path = path
  watched_root = root
  watched_content = read_raw(path)
  local dir = vim.fn.fnamemodify(path, ":h")
  vim.fn.mkdir(dir, "p")
  watch_handle = vim.uv.new_fs_event()
  if not watch_handle then
    watched_path, watched_root, watched_content = nil, nil, nil
    notify("failed to watch debrief directory: " .. dir, vim.log.levels.WARN)
    return
  end
  local ok = watch_handle:start(dir, {}, function()
    if watch_timer then
      watch_timer:stop()
    else
      watch_timer = vim.uv.new_timer()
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
        if watched_path and reload_if_changed(watched_path) then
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

---Restore the watch that predates a pending request, or stop watching when
---there was none. Consumes the snapshot taken in `M.request`.
local function restore_prev_watch()
  local prev = pending_prev_watch
  pending_prev_watch = nil
  local prev_path = prev and prev.path or nil
  if prev_path then
    start_watch(prev_path, prev and prev.root or nil)
  else
    stop_watch()
  end
end

---Repository root step paths resolve against for a tour at `path`: only a
---stored tour (which lives outside the repo) gets this override, rescuing
---steps even when the agent omitted the stored `repo`. An explicit or legacy
---path keeps resolving against its stored repo or its own directory.
---@param path string
---@return string|nil
local function store_root(path)
  local repo_root = tour_mod.git_root(vim.fn.getcwd()) or vim.fn.getcwd()
  if path == tour_mod.store_path(repo_root) then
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
    local repo_root = tour_mod.git_root(vim.fn.getcwd()) or vim.fn.getcwd()
    -- Only the default store falls back to the pre-store location; a missing
    -- explicitly configured path still errors by its own name.
    if vim.fn.filereadable(target) == 0 and target == tour_mod.store_path(repo_root) then
      local legacy = tour_mod.legacy_path()
      if vim.fn.filereadable(legacy) == 1 then
        target = legacy
      end
    end
  end
  local root = store_root(target)
  local tour, err = tour_mod.read(target, root)
  if not tour then
    notify(tostring(err), vim.log.levels.ERROR)
    return false
  end
  watched_content = read_raw(target)
  local status = hud.set_tour(tour)
  if status.stale then
    notify("Debrief may be stale: " .. status.stale .. " at " .. target, vim.log.levels.WARN)
  end
  if status.missing_count > 0 then
    notify(
      string.format("Debrief has %d missing step file(s) at %s", status.missing_count, target),
      vim.log.levels.WARN
    )
  end
  start_watch(target, root)
  hud.goto_index(1)
  hud.open({ focus = false })
  return true
end

---Open the tour HUD and land on the current step, loading the configured
---tour first when none is in hand. Focus goes to the HUD so `]t`/`[t` walk
---from the keyboard; each walk step jumps the code and returns focus here.
---@return boolean opened
function M.open()
  if not hud.tour() then
    return M.load()
  end
  hud.goto_index(hud.index())
  return hud.open({ focus = true })
end

---Settle a delivered request at `path`: start watching it, and when the
---delivery already ran to completion (`completed`, or a content change
---since the request began — a plain-`done(true)` sink that wrote first)
---load the written tour and focus the HUD. The watcher baseline would
---otherwise swallow a file written before `start_watch` read it.
---@param path string
---@param completed boolean
---@param baseline string|nil tour file content when the request began
local function settle_delivery(path, completed, baseline)
  local pre_content = watched_content
  start_watch(path, store_root(path))
  local content = read_raw(path)
  if not completed and content ~= nil and content ~= baseline then
    completed = true
  end
  if not completed then
    pending_prev_watch = nil
    return
  end
  if content == nil then
    notify("Agent finished but wrote no debrief at " .. path, vim.log.levels.ERROR)
    hud.clear_pending()
    restore_prev_watch()
    return
  end
  local current = hud.tour()
  local already = pre_content ~= nil and pre_content == content and current ~= nil and current.path == path
  if already then
    pending_prev_watch = nil
    hud.clear_pending()
    hud.goto_index(hud.index())
    hud.open({ focus = true })
    return
  end
  watched_content = nil
  if reload_if_changed(path) then
    pending_prev_watch = nil
    notify("Debrief updated", vim.log.levels.INFO)
    hud.goto_index(hud.index())
    hud.open({ focus = true })
  else
    hud.clear_pending()
    restore_prev_watch()
  end
end

---Ask the agent to write a tour for the current round, then watch for it.
---A direct agent (or a sink passing `completed` to `done`) reports
---completion only once it has run to completion — the tour file exists
---already and the watcher's content baseline would swallow it — so
---`settle_delivery` loads it right away and focuses the HUD on its step
---(a watcher arrival for a pending request does the same).
function M.request()
  request_gen = request_gen + 1
  local gen = request_gen
  pending_prev_watch = { path = watched_path, root = watched_root }
  -- Path and baseline are read once, before delivery: `watched_content`
  -- cannot serve as the baseline, as it is nil when no tour is loaded yet
  -- a previous round's file may sit at the path.
  local path, root = prompt_mod.context()
  local baseline = read_raw(path)
  hud.show_pending()
  prompt_mod.request(path, root, function(delivered_path, _, completed)
    if gen ~= request_gen then
      return
    end
    settle_delivery(delivered_path, completed, baseline)
  end, function()
    if gen ~= request_gen then
      return
    end
    pending_prev_watch = nil
    hud.clear_pending()
  end)
end

---Close the HUD, forget the tour, and stop watching its file.
function M.close()
  request_gen = request_gen + 1
  prompt_mod.cancel()
  pending_prev_watch = nil
  stop_watch()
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
    request_gen = request_gen + 1
    prompt_mod.cancel()
    restore_prev_watch()
    hud.clear_pending()
    return hud.is_open()
  end
  if hud.is_open() then
    hud.hide()
    return false
  end
  if hud.tour() then
    return M.open()
  end
  if watched_path then
    request_gen = request_gen + 1
    pending_prev_watch = nil
    stop_watch()
    hud.clear_pending()
    return false
  end
  local opened = M.open()
  if opened then
    hud.focus()
  end
  return opened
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
  next = function()
    hud.next()
  end,
  prev = function()
    hud.prev()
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
  request = function()
    M.request()
  end,
  prompt = function()
    local path, root = prompt_mod.context()
    local text = prompt_mod.build(path, root)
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
  local run = subcommands[fargs[1] or "open"]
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
end

---Whether `v` names a HUD corner. Parameter is `any`: the annotation on
---`DebriefHudOpts.position` already narrows callers to the four names.
---@param v any
---@return boolean
local function is_corner(v)
  return v == "top_right" or v == "top_left" or v == "bottom_right" or v == "bottom_left"
end

---Validate an agent-like options table (agent/sidekick): must be a table,
---`tool`/`model` strings. Bad fields warn by dotted name and drop to nil so
---downstream code only ever sees well-shaped values.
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

---Attach debrief to a walkthrough loop: the agent writes a JSON tour of
---its round, the HUD walks it in logical order.
---@param opts? { path?: string, silent?: boolean, hud?: DebriefHudOpts, agent?: { tool?: string, model?: string, timeout?: number }, sidekick?: { tool?: string, model?: string, timeout?: number }, request?: { sink?: DebriefRequestOpts["sink"] } }
---`path` is the tour file (absolute, or relative to the git root); unset, the
---tour lives in the per-(repository, branch) store under the data dir. `hud`
---places the floating HUD. `agent.tool` names the direct headless agent
---adapter that receives the tour prompt (nil auto-detects the first
---installed one); the old `sidekick.tool` still works as a deprecated
---alias. `agent.timeout` bounds a direct run (default 180 seconds) before
---the agent is timed out and killed. `request.sink` replaces the direct
---agent with a function that receives the prompt. `silent` mutes info and
---warnings; errors still show.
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

  if opts then
    local unknown = {}
    collect_unknown(
      opts,
      { path = true, silent = true, hud = true, agent = true, sidekick = true, request = true },
      "",
      unknown
    )
    collect_unknown(opts.hud, { position = true, width = true, border = true }, "hud.", unknown)
    collect_unknown(opts.agent, { tool = true, model = true, timeout = true }, "agent.", unknown)
    collect_unknown(opts.sidekick, { tool = true, model = true, timeout = true }, "sidekick.", unknown)
    collect_unknown(opts.request, { sink = true }, "request.", unknown)
    table.sort(unknown)
    if #unknown > 0 then
      notify("Unknown debrief option(s): " .. table.concat(unknown, ", "), vim.log.levels.WARN)
    end
    if opts.path ~= nil and type(opts.path) ~= "string" then
      notify(string.format("debrief option path must be a string, got %s", type(opts.path)), vim.log.levels.WARN)
    end
    if opts.silent ~= nil and type(opts.silent) ~= "boolean" then
      notify(string.format("debrief option silent must be a boolean, got %s", type(opts.silent)), vim.log.levels.WARN)
      opts.silent = nil
    end
    if opts.hud ~= nil then
      if type(opts.hud) ~= "table" then
        notify(string.format("debrief option hud must be a table, got %s", type(opts.hud)), vim.log.levels.WARN)
        opts.hud = nil
      else
        if opts.hud.position ~= nil and not is_corner(opts.hud.position) then
          notify(
            string.format("debrief option hud.position must be a corner name, got %s", tostring(opts.hud.position)),
            vim.log.levels.WARN
          )
          opts.hud.position = nil
        end
        if
          opts.hud.width ~= nil and (type(opts.hud.width) ~= "number" or opts.hud.width <= 0 or opts.hud.width >= 1)
        then
          notify(
            string.format("debrief option hud.width must be a number in (0, 1), got %s", tostring(opts.hud.width)),
            vim.log.levels.WARN
          )
          opts.hud.width = nil
        end
        if opts.hud.border ~= nil and type(opts.hud.border) ~= "string" and type(opts.hud.border) ~= "table" then
          notify(
            string.format("debrief option hud.border must be a string or table, got %s", type(opts.hud.border)),
            vim.log.levels.WARN
          )
          opts.hud.border = nil
        end
      end
    end
    opts.agent = check_agent_opts(opts.agent, "agent")
    if opts.sidekick ~= nil then
      notify("debrief option sidekick is deprecated; use agent.tool", vim.log.levels.WARN)
    end
    opts.sidekick = check_agent_opts(opts.sidekick, "sidekick")
    if opts.request ~= nil then
      if type(opts.request) ~= "table" then
        notify(string.format("debrief option request must be a table, got %s", type(opts.request)), vim.log.levels.WARN)
        opts.request = nil
      elseif opts.request.sink ~= nil and type(opts.request.sink) ~= "function" then
        notify(
          string.format("debrief option request.sink must be a function, got %s", type(opts.request.sink)),
          vim.log.levels.WARN
        )
        opts.request.sink = nil
      end
    end
  end

  tour_mod.setup(opts and opts.path)
  hud.setup(opts and opts.hud)
  prompt_mod.setup({
    agent = opts and ((opts.agent and opts.agent.tool) or (opts.sidekick and opts.sidekick.tool)),
    model = opts and ((opts.agent and opts.agent.model) or (opts.sidekick and opts.sidekick.model)),
    timeout = opts and ((opts.agent and opts.agent.timeout) or (opts.sidekick and opts.sidekick.timeout)),
    sink = opts and opts.request and opts.request.sink,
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

function M.next()
  return hud.next()
end

function M.prev()
  return hud.prev()
end

return M
