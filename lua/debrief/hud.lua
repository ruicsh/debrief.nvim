local M = {}

local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled
local tour_mod = require("debrief.tour")
local render = require("debrief.render")
local cursor = require("debrief.cursor")

-- Test-facing aliases: layout lives in debrief.render; the suite has
-- always reached these through the hud module.
M._lines = render.lines
M._pending_lines = render.pending_lines
M._why_box = render.why_box
M._step_at_row = render.step_at_row
M._step_ref = render.step_ref

---@class DebriefHudOpts
---@field position? "top_right"|"top_left"|"bottom_right"|"bottom_left"
---@field width? number fraction of the editor width, 0 < width < 1
---@field border? string|table border passed to nvim_open_win

---@class DebriefHudConfig
---@field position "top_right"|"top_left"|"bottom_right"|"bottom_left"
---@field width number
---@field border string|table

---@type DebriefHudConfig
local config = { position = "top_right", width = 0.42, border = "rounded" }

---@type DebriefTour|nil
local tour
local index = 1
---Steps of the loaded tour whose files are gone, and why the tour may no
---longer describe the code; both recomputed in `set_tour`.
---@type table<number, boolean>
local missing = {}
local missing_count = 0
---@type string|nil
local stale_reason
---Memo of the last tour meta `stale_reason` was computed for (root, branch,
---head), so watcher rewrites of the same tour skip the `git` subprocesses.
---@type string
local stale_key = ""
---Steps already landed on in the loaded tour: dimmed in the HUD so
---walked and unwalked steps read apart at a glance.
---@type table<number, boolean>
local visited = {}
---Row ranges of the last painted tour lines, for mouse-click lookup.
---@type { first: number, last: number }[]
local last_ranges = {}
---True while a tour request is in flight: the HUD shows the waiting state
---instead of the tour (which `set_tour` replaces it with on arrival).
local pending = false
local spinner_frame = 1
---@type userdata|nil
local spinner_timer
---@type number|nil
local win
---@type number|nil
local buf
---@type number|nil
local code_win
---Buffer carrying the current step's line highlight (and why box); the only
---buffer jump/hide/open ever need to clear, instead of every loaded buffer.
---@type number|nil
local highlighted_buf
---Delivery label named in the pending HUD (agent + scope, or "custom
---sink"); nil while not pending or when delivery is the clipboard.
---@type string|nil
local pending_label

local hud_ns = vim.api.nvim_create_namespace("debrief.hud")
local line_ns = vim.api.nvim_create_namespace("debrief.line")
---The boxed `why` note lives in its own namespace so showing the HUD can
---clear just the note (the HUD already says it) without touching the
---step highlight in `line_ns`.
local why_ns = vim.api.nvim_create_namespace("debrief.why")

---Clear the boxed why note from the highlighted buffer, if any. The HUD
---says the why itself, so showing it removes the in-code duplicate.
local function clear_why_box()
  if highlighted_buf and vim.api.nvim_buf_is_valid(highlighted_buf) then
    vim.api.nvim_buf_clear_namespace(highlighted_buf, why_ns, 0, -1)
  end
end

---Clear the step highlight and why box from the highlighted buffer, if any.
local function clear_step_marks()
  if highlighted_buf and vim.api.nvim_buf_is_valid(highlighted_buf) then
    vim.api.nvim_buf_clear_namespace(highlighted_buf, line_ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(highlighted_buf, why_ns, 0, -1)
  end
  highlighted_buf = nil
end

---Window title text for the current state: the waiting label while a
---request is pending, else the tour title with the step count, plus
---`· stale` / `· N missing` badges when the loaded tour has gone stale
---or lost step files.
---@return string
local function title_text()
  if pending then
    return " Waiting… "
  end
  if tour then
    local text = string.format(" %s (%d/%d)", tour.title, index, #tour.steps)
    if stale_reason then
      text = text .. " · stale"
    end
    if missing_count > 0 then
      text = text .. string.format(" · %d missing", missing_count)
    end
    return text .. " "
  end
  return ""
end

---Point the HUD title at the bright or dimmed group, so focus reads from
---the title alone: `DebriefTitle` while the HUD holds focus,
---`DebriefTitleDim` while the code does. No-op without a valid HUD window.
---@param focused boolean
local function apply_title(focused)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local group = focused and "DebriefTitle" or "DebriefTitleDim"
  local text = title_text()
  vim.api.nvim_win_set_config(win, { title = { { text, group } }, title_pos = "left" })
end

---@param o? DebriefHudOpts
function M.setup(o)
  config = vim.tbl_extend("force", { position = "top_right", width = 0.42, border = "rounded" }, o or {})
  local group = vim.api.nvim_create_augroup("debrief.hud", { clear = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      if ev.buf == buf then
        cursor.restore()
        buf, win = nil, nil
      end
      if ev.buf == highlighted_buf then
        highlighted_buf = nil
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function(ev)
      -- `ev.win` is absent before Neovim 0.13; at WinEnter the current
      -- window is the one entered.
      local entered = ev.win or vim.api.nvim_get_current_win()
      if entered == win then
        cursor.apply()
        apply_title(true)
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinLeave", {
    group = group,
    callback = function(ev)
      -- At WinLeave the current window is still the one being left.
      local left = ev.win or vim.api.nvim_get_current_win()
      if left == win then
        cursor.restore()
        apply_title(false)
      end
    end,
  })
  -- `define_highlights` (init) may run after this on a scheme change, so
  -- refresh scheduled, once every ColorScheme callback has finished.
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      vim.schedule(cursor.define)
    end,
  })
  -- A checkout or commit in another terminal moves branch/HEAD under a
  -- loaded tour: re-derive the stale/missing badges when the user comes
  -- back, instead of only when the tour file is rewritten.
  local function refresh()
    vim.schedule(function()
      M.refresh_status()
    end)
  end
  vim.api.nvim_create_autocmd("BufEnter", { group = group, callback = refresh })
  vim.api.nvim_create_autocmd("FocusGained", { group = group, callback = refresh })
end

---@return DebriefTour|nil
function M.tour()
  return tour
end

---@return number
function M.index()
  return index
end

---@param win_id number
---@return boolean floating
local function is_float(win_id)
  return vim.api.nvim_win_get_config(win_id).relative ~= ""
end

---@return number HUD window width in columns
local function hud_width()
  local cols = vim.o.columns
  return math.max(20, math.min(math.floor(cols * config.width), cols - 4))
end

---Floating window geometry for `nlines` display lines: the configured width
---fraction, height capped at 60% of the editor, in the configured corner.
---@param nlines number
---@return table
local function geometry(nlines)
  local cols, rows = vim.o.columns, vim.o.lines
  local width = hud_width()
  local height = math.max(1, math.min(nlines, math.floor(rows * 0.6)))
  local col, row = 1, 1
  if config.position == "bottom_right" or config.position == "top_right" then
    col = math.floor(math.max(0, cols - width - 3))
  end
  if config.position == "bottom_right" or config.position == "bottom_left" then
    row = math.floor(math.max(0, rows - height - 3))
  end
  -- A window being created is not `win` yet and never the current one, so
  -- it starts dimmed; focusing it (WinEnter) brightens the title.
  local focused = vim.api.nvim_get_current_win() == win
  local title_group = focused and "DebriefTitle" or "DebriefTitleDim"
  local text = title_text()
  return {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = config.border,
    title = { { text, title_group } },
    title_pos = "left",
  }
end

---Paint the current lines into the HUD buffer and highlight the current
---step's rows, wrapped at the window's actual width. Assumes `buf` and `win`
---exist and (`tour` is set or a request is pending).
local function paint()
  if not tour and not pending then
    return
  end
  local width = vim.api.nvim_win_get_width(win)
  local lines
  local cur
  ---@type { row: integer, col_start: integer, col_end: integer }[]
  local files = {}
  ---@type { row: integer, col_start: integer, col_end: integer }[]
  local line_ranges = {}
  ---@type { row: integer, col_start: integer, col_end: integer, group: string|nil }[]
  local statuses = {}
  if tour and not pending then
    local ranges
    lines, ranges, files, line_ranges, statuses = render.lines(tour, width, missing)
    last_ranges = ranges
    cur = ranges[index]
  else
    -- No step rows on screen while waiting: stale ranges from a previous
    -- tour must not resolve clicks (or anything else) against this paint.
    last_ranges = {}
    lines = render.pending_lines(width, nil, pending_label)
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, hud_ns, 0, -1)
  if cur then
    vim.api.nvim_buf_set_extmark(buf, hud_ns, cur.first - 1, 0, {
      end_row = cur.last,
      end_col = 0,
      hl_group = "DebriefCurrent",
      priority = 100,
    })
    for i, range in ipairs(last_ranges) do
      if visited[i] and i ~= index then
        vim.api.nvim_buf_set_extmark(buf, hud_ns, range.first - 1, 0, {
          end_row = range.last,
          end_col = 0,
          hl_group = "DebriefVisited",
          priority = 90,
        })
      end
    end
    -- Filenames keep their own colour on every step, current and visited
    -- alike: the highest priority lets the fg-only group win the filename
    -- span while the row highlights above keep painting the background.
    for _, file in ipairs(files) do
      vim.api.nvim_buf_set_extmark(buf, hud_ns, file.row - 1, file.col_start, {
        end_row = file.row - 1,
        end_col = file.col_end,
        hl_group = "DebriefFile",
        priority = 110,
      })
    end
    -- Status icons (D/M/!) sit just before the filename, dimmed like
    -- the line ranges, at the same priority as the filename; a step
    -- with no icon has no group.
    for _, status in ipairs(statuses) do
      if status.group then
        vim.api.nvim_buf_set_extmark(buf, hud_ns, status.row - 1, status.col_start, {
          end_row = status.row - 1,
          end_col = status.col_end,
          hl_group = status.group,
          priority = 110,
        })
      end
    end
    -- Line ranges sit dimmed beside the filename on every step, whatever
    -- the row highlight does; skip a span the tail truncation erased.
    for _, line_range in ipairs(line_ranges) do
      if line_range.col_end > line_range.col_start then
        vim.api.nvim_buf_set_extmark(buf, hud_ns, line_range.row - 1, line_range.col_start, {
          end_row = line_range.row - 1,
          end_col = line_range.col_end,
          hl_group = "DebriefLineRange",
          priority = 110,
        })
      end
    end
    vim.api.nvim_win_set_cursor(win, { cur.first, 0 })
  end
end

---(Re)draw the HUD if it is open. The window is resized to the new tour, so
---an agent rewrite that arrives while it is up reshapes it in place.
local function redraw()
  if not tour and not pending then
    return
  end
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local width = vim.api.nvim_win_get_width(win)
  local lines
  if tour and not pending then
    lines = render.lines(tour, width, missing)
  else
    lines = render.pending_lines(width, nil, pending_label)
  end
  vim.api.nvim_win_set_config(win, geometry(#lines))
  paint()
end

---Stop the pending spinner timer.
local function stop_spinner()
  if spinner_timer then
    spinner_timer:stop()
    spinner_timer:close()
    spinner_timer = nil
  end
end

---Advance the spinner every 80 ms while a request is pending. A tick
---substitutes only the spinner glyph in the existing spinner line (the
---second display line, after the blank pad row): a full redraw (resize
---plus replacing every line) repaints the whole popup each frame,
---flashing its cursor around the window. Hiding the HUD stops the
---timer (see `hide`); `open` restarts it while still pending.
local function start_spinner()
  if spinner_timer then
    return
  end
  spinner_timer = vim.uv.new_timer()
  if not spinner_timer then
    return
  end
  spinner_timer:start(80, 80, function()
    vim.schedule(function()
      if not pending then
        stop_spinner()
        return
      end
      spinner_frame = spinner_frame + 1
      if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      local lines = vim.api.nvim_buf_get_lines(buf, 1, 2, false)
      local line = lines[1]
      if not line then
        return
      end
      -- the spinner line is "  <glyph> <text>", and braille glyphs are
      -- 3 bytes, so bytes 3-5 are the glyph to substitute
      local substituted = "  " .. render.spinner_glyph(spinner_frame) .. line:sub(6)
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(buf, 1, 2, false, { substituted })
      vim.bo[buf].modifiable = false
    end)
  end)
end

---Landing window for a jump: the window the HUD was opened from when it is
---still a normal window, else the first normal window in the tab, else a new
---split. Never the HUD itself.
---@return number
local function landing_window()
  if
    code_win
    and vim.api.nvim_win_is_valid(code_win)
    and vim.api.nvim_win_get_tabpage(code_win) == vim.api.nvim_get_current_tabpage()
    and not is_float(code_win)
  then
    return code_win
  end
  for _, candidate in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_tabpage(candidate) == vim.api.nvim_get_current_tabpage() and not is_float(candidate) then
      return candidate
    end
  end
  vim.cmd("vsplit")
  return vim.api.nvim_get_current_win()
end

---Jump the landing window to the current step and highlight its lines there.
---@param opts? { show_why?: boolean } nil shows the why note only while the HUD is hidden
---@return boolean jumped
local function jump(opts)
  if not tour then
    return false
  end
  local step = tour.steps[index]
  if not step then
    return false
  end
  if step.kind == "deleted" then
    -- The round removed this file: there is no code to land on. The step
    -- still counts as visited; the HUD block and its why carry the stop.
    if debug_enabled() then
      debug_log(string.format("step %d/%d: deleted file %s, no jump", index, #tour.steps, step.file))
    end
    clear_step_marks()
    return true
  end
  if vim.fn.filereadable(step.abs_path) == 0 then
    notify(string.format("Step %d: file not found: %s", index, step.file), vim.log.levels.WARN)
    return false
  end
  local target = landing_window()
  local bufnr = vim.fn.bufadd(step.abs_path)
  vim.api.nvim_win_set_buf(target, bufnr)
  vim.api.nvim_set_current_win(target)
  local last = math.max(1, vim.api.nvim_buf_line_count(bufnr))
  -- Agent line numbers can drift past the file end; clamp before marking.
  local first_row = math.min(step.line, last)
  local last_row = math.min(step.end_line or step.line, last)
  if last_row < first_row then
    last_row = first_row
  end
  vim.api.nvim_win_set_cursor(target, { first_row, 0 })
  vim.cmd("normal! zz")
  clear_step_marks()
  highlighted_buf = bufnr
  -- `line_hl_group` covers `end_row` itself, so the last highlighted row is
  -- `end_line - 1` (0-based), not `end_line`.
  vim.api.nvim_buf_set_extmark(bufnr, line_ns, first_row - 1, 0, {
    end_row = last_row - 1,
    end_col = 0,
    line_hl_group = "DebriefLine",
    priority = 100,
  })
  -- The reason rides along in the code as a boxed note (revoir-style)
  -- below the block — but only while the HUD is hidden (it already says
  -- it there); `<CR>` forces it, as it hides the HUD right after. Box
  -- width follows the landing window, like revoir's text width.
  local show_why = opts and opts.show_why
  if show_why == nil then
    show_why = not (win and vim.api.nvim_win_is_valid(win))
  end
  local why = step.why:gsub("%s+", " ")
  if show_why and why:match("%S") then
    local info = vim.fn.getwininfo(target)[1]
    local available = info and (info.width - info.textoff - 4) or (vim.o.columns - 16)
    local box = render.why_box(why, math.max(20, available))
    vim.api.nvim_buf_set_extmark(bufnr, why_ns, last_row - 1, 0, {
      virt_lines = box,
      virt_lines_above = false,
      priority = 100,
    })
  end
  if debug_enabled() then
    debug_log(
      string.format(
        "jump: step %d/%d %s:%d why_box=%s",
        index,
        #tour.steps,
        step.file,
        first_row,
        tostring(show_why and why:match("%S") ~= nil)
      )
    )
  end
  return true
end

---Jump to step `i` (clamped), redraw the HUD around it, and leave focus in
---the code with the cursor on the step.
---@param i number
---@return boolean moved
function M.goto_index(i)
  if not tour then
    notify("No debrief loaded; run :Debrief load or :Debrief request first", vim.log.levels.WARN)
    return false
  end
  index = math.floor(math.max(1, math.min(i, #tour.steps)))
  local jumped = jump()
  if jumped then
    visited[index] = true
  end
  redraw()
  return jumped
end

---Next step, wrapping from the last back to the first: `]t` held down walks
---the whole tour and starts over. `count` walks that many steps (a count
---prefix from the code reaches here through the Lua API or `:Debrief next N`).
---@param count? number
---@return boolean
function M.next(count)
  if not tour then
    return M.goto_index(1)
  end
  local n = math.max(1, math.floor(tonumber(count) or 1))
  return M.goto_index((index - 1 + n) % #tour.steps + 1)
end

---Previous step, wrapping from the first to the last.
---@param count? number
---@return boolean
function M.prev(count)
  if not tour then
    return M.goto_index(1)
  end
  local n = math.max(1, math.floor(tonumber(count) or 1))
  return M.goto_index((index - 1 - n) % #tour.steps + 1)
end

---Re-derive missing/stale for the loaded tour. `force` bypasses the
---(root, branch, head) memo `set_tour` keeps for watcher rewrites of the
---same tour: the stored branch/head in the key never change, but the live
---ones do when HEAD moves under a loaded tour.
---@param force? boolean
local function refresh_status_values(force)
  if not tour then
    return
  end
  missing, missing_count = tour_mod.missing_steps(tour)
  local key = tour.root .. "\31" .. (tour.branch or "") .. "\31" .. (tour.head or "")
  if force or key ~= stale_key then
    stale_key = key
    stale_reason = tour_mod.stale_reason(tour)
  end
end

---Whether two missing-index sets name the same steps.
---@param a table<number, boolean>
---@param b table<number, boolean>
---@return boolean
local function same_missing(a, b)
  for i in pairs(a) do
    if not b[i] then
      return false
    end
  end
  for i in pairs(b) do
    if not a[i] then
      return false
    end
  end
  return true
end

---Recompute the loaded tour's stale/missing badges against the live repo
---and repaint when they changed. Called on BufEnter/FocusGained so a
---checkout elsewhere is picked up without reloading the tour file.
---@return { stale: string|nil, missing: table<number, boolean>, missing_count: integer }
function M.refresh_status()
  if not tour then
    return { stale = nil, missing = {}, missing_count = 0 }
  end
  local prev_stale, prev_missing, prev_count = stale_reason, missing, missing_count
  refresh_status_values(true)
  if stale_reason ~= prev_stale or missing_count ~= prev_count or not same_missing(missing, prev_missing) then
    if debug_enabled() then
      debug_log(string.format("status changed: stale=%s missing=%d", tostring(stale_reason), missing_count))
    end
    redraw()
    apply_title(vim.api.nvim_get_current_win() == win)
  end
  return { stale = stale_reason, missing = missing, missing_count = missing_count }
end

---@param t DebriefTour
---@param opts? { keep_index?: boolean }
---@return { stale: string|nil, missing: table<number, boolean>, missing_count: integer }
function M.set_tour(t, opts)
  pending = false
  pending_label = nil
  stop_spinner()
  tour = t
  refresh_status_values(false)
  if opts and opts.keep_index then
    index = math.floor(math.max(1, math.min(index, #t.steps)))
    for i in pairs(visited) do
      if i > #t.steps then
        visited[i] = nil
      end
    end
  else
    index = 1
    visited = {}
  end
  if debug_enabled() then
    debug_log(
      string.format(
        "tour loaded: %q, %d step(s), path=%s root=%s stale=%s missing=%d",
        t.title,
        #t.steps,
        t.path,
        t.root,
        tostring(stale_reason),
        missing_count
      )
    )
  end
  redraw()
  return { stale = stale_reason, missing = missing, missing_count = missing_count }
end

---Buffer-local keys for the HUD. `]t`/`[t` walk from inside the HUD just as
---the global commands do from the code (a count walks that many steps);
---`<CR>` jumps into the code and hides the HUD. `y` yanks the current
---step's `file:line`; a click on a step jumps straight to it.
local function map_hud_keys()
  local map = vim.keymap.set
  local opts = { buffer = buf, silent = true }
  -- Walking from inside the HUD jumps the code but returns focus here, so
  -- holding ]t walks the tour without leaving the keyboard; <CR> drops
  -- into the code, hides the HUD, and stays there. Lua's `%` is floored,
  -- so negative deltas wrap without a special case.
  local walk = function(direction)
    return function()
      if direction > 0 then
        M.next(vim.v.count1)
      else
        M.prev(vim.v.count1)
      end
      M.focus()
    end
  end
  map("n", "]t", walk(1), vim.tbl_extend("force", opts, { desc = "Next debrief step" }))
  map("n", "[t", walk(-1), vim.tbl_extend("force", opts, { desc = "Previous debrief step" }))
  map("n", "j", walk(1), vim.tbl_extend("force", opts, { desc = "Next debrief step" }))
  map("n", "k", walk(-1), vim.tbl_extend("force", opts, { desc = "Previous debrief step" }))
  map("n", "y", function()
    if not tour then
      return
    end
    local step = tour.steps[index]
    if not step then
      return
    end
    local ref = M._step_ref(step)
    vim.fn.setreg("+", ref)
    notify("Copied " .. ref, vim.log.levels.INFO)
  end, vim.tbl_extend("force", opts, { desc = "Yank current step file:line" }))
  map("n", "<LeftMouse>", function()
    if pending or not win or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local pos = vim.fn.getmousepos()
    if pos.winid ~= win then
      return
    end
    local step = render.step_at_row(pos.line, last_ranges)
    if step then
      M.goto_index(step)
      M.focus()
    end
  end, vim.tbl_extend("force", opts, { desc = "Jump to clicked debrief step" }))
  map("n", "<CR>", function()
    if tour and not pending and jump({ show_why = true }) then
      M.hide({ keep_highlight = true })
    end
  end, vim.tbl_extend("force", opts, { desc = "Jump to debrief step and hide HUD" }))
  map("n", "gg", function()
    M.goto_index(1)
    M.focus()
  end, vim.tbl_extend("force", opts, { desc = "First debrief step" }))
  map("n", "G", function()
    M.goto_index(#(tour and tour.steps or {}))
    M.focus()
  end, vim.tbl_extend("force", opts, { desc = "Last debrief step" }))
  map("n", "q", function()
    M.hide()
  end, vim.tbl_extend("force", opts, { desc = "Hide debrief HUD" }))
  map("n", "<Esc>", function()
    M.hide()
  end, vim.tbl_extend("force", opts, { desc = "Hide debrief HUD" }))
end

---Show the HUD. Focus stays in the code unless `opts.focus` is set, so a
---global `]t` updates the HUD in passing; opening with `:Debrief`
---focuses it for keyboard walking.
---@param opts? { focus?: boolean }
---@return boolean shown
function M.open(opts)
  if not tour and not pending then
    notify("No debrief loaded; run :Debrief load or :Debrief request first", vim.log.levels.WARN)
    return false
  end
  local current = vim.api.nvim_get_current_win()
  if current ~= win and not is_float(current) then
    code_win = current
  end
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, "debrief://hud")
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].modifiable = false
    vim.bo[buf].filetype = "debrief"
    map_hud_keys()
  end
  local lines
  if tour and not pending then
    lines = render.lines(tour, hud_width(), missing)
  else
    lines = render.pending_lines(hud_width(), nil, pending_label)
  end
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_set_config(win, geometry(#lines))
  else
    win = vim.api.nvim_open_win(buf, false, geometry(#lines))
  end
  vim.wo[win].wrap = false
  -- The current-step block already marks position; a cursor line/column
  -- would paint a second row under the cell the HUD colours away.
  vim.wo[win].cursorline = false
  vim.wo[win].cursorcolumn = false
  -- The HUD says the why itself; the boxed note in the code would duplicate it.
  clear_why_box()
  paint()
  if pending then
    start_spinner()
  end
  if not opts or opts.focus ~= false then
    vim.api.nvim_set_current_win(win)
  end
  return true
end

---Whether the HUD window is currently open.
---@return boolean
function M.is_open()
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---Focus the HUD window when it is open.
function M.focus()
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
  end
end

---Close the HUD window and clear the step highlight, keeping the tour loaded
---so `]t` resumes where it left off. `keep_highlight` keeps the jump's mark
---when `<CR>` hides the HUD on entering the block it marks.
---@param opts? { keep_highlight?: boolean }
function M.hide(opts)
  cursor.restore()
  if pending then
    stop_spinner()
  end
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
  win = nil
  if opts and opts.keep_highlight then
    return
  end
  clear_step_marks()
end

---Whether a tour request is in flight (the HUD shows the waiting state).
---@return boolean
function M.is_pending()
  return pending
end

---Show the waiting state in the HUD window — same buffer, geometry, and
---keys as the tour — until `set_tour` replaces it on arrival. Never takes
---focus, so the code stays put while the agent works. `label` names the
---delivery (agent + permission scope, or "custom sink") in the wait text.
---@param label? string
function M.show_pending(label)
  pending = true
  pending_label = type(label) == "string" and label ~= "" and label or nil
  if debug_enabled() then
    debug_log("pending: waiting for the agent" .. (pending_label and (" (" .. pending_label .. ")") or ""))
  end
  start_spinner()
  M.open({ focus = false })
end

---Clear the waiting state: repaint the tour when one is loaded, else hide
---the HUD window (nothing to show until the tour arrives).
function M.clear_pending()
  debug_log("pending cleared")
  pending = false
  pending_label = nil
  stop_spinner()
  if tour then
    redraw()
  else
    M.hide()
  end
end

---Forget the tour and hide the HUD. `:Debrief close` in init stops the
---file watcher alongside this.
function M.close()
  pending = false
  pending_label = nil
  stop_spinner()
  M.hide()
  tour = nil
  index = 1
  missing, missing_count, stale_reason, stale_key = {}, 0, nil, ""
  visited, last_ranges = {}, {}
end

return M
