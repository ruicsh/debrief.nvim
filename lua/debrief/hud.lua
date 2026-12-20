local M = {}

local notify = require("debrief.notify").notify
local tour_mod = require("debrief.tour")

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
---True while a tour request is in flight: the HUD shows the waiting state
---instead of the tour (which `set_tour` replaces it with on arrival).
local pending = false
---Braille frames cycled while `pending`, one column each.
---@type string[]
local spinner_frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local spinner_frame = 1
---@type userdata|nil
local spinner_timer
---@type number|nil
local win
---@type number|nil
local buf
---@type number|nil
local code_win

local hud_ns = vim.api.nvim_create_namespace("debrief.hud")
local line_ns = vim.api.nvim_create_namespace("debrief.line")

-- `guicursor` saved while the HUD is focused, and the value applied in its
-- place; both nil while the HUD is unfocused. `guicursor` is global-only, so
-- the HUD cursor can only be recoloured by swapping it on WinEnter/WinLeave.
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
local function define_hud_cursor()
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
local function apply_hud_cursor()
  if saved_guicursor ~= nil then
    return
  end
  if not define_hud_cursor() then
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

---Undo `apply_hud_cursor`, unless `guicursor` changed under us while the
---HUD held focus (a colorscheme or the user set it): restoring then would
---clobber their newer value.
local function restore_hud_cursor()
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
        restore_hud_cursor()
        buf, win = nil, nil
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
        apply_hud_cursor()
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
        restore_hud_cursor()
        apply_title(false)
      end
    end,
  })
  -- `define_highlights` (init) may run after this on a scheme change, so
  -- refresh scheduled, once every ColorScheme callback has finished.
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      vim.schedule(define_hud_cursor)
    end,
  })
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

---Word-wrap `text` to `width` columns. A word longer than the width stays
---whole on its own line instead of being cut mid-word.
---@param text string
---@param width number
---@return string[]
local function wrap(text, width)
  local out, line = {}, ""
  for word in text:gsub("%s+", " "):gmatch("[^ ]+") do
    if line == "" then
      line = word
    elseif #line + 1 + #word <= width then
      line = line .. " " .. word
    else
      table.insert(out, line)
      line = word
    end
  end
  if line ~= "" then
    table.insert(out, line)
  end
  if #out == 0 then
    table.insert(out, "")
  end
  return out
end

---Truncate `text` to at most `width` display columns, ending in "..."
---when cut. Display-width aware: byte slicing (`sub`) can split a
---multibyte character and overstates the width of wide ones.
---@param text string
---@param width number
---@return string
local function truncate(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local budget = math.max(1, math.floor(width - 3))
  local used = 0
  local out = {}
  for i = 0, vim.fn.strlen(text) - 1 do
    local ch = vim.fn.strcharpart(text, i, 1)
    local w = vim.fn.strdisplaywidth(ch)
    if used + w > budget then
      break
    end
    table.insert(out, ch)
    used = used + w
  end
  return table.concat(out) .. "..."
end

---Display lines for `t` at `width` columns, plus the 1-based row range each
---step occupies. Padded by one blank row top and bottom and one column
---left and right inside the border (the right column is left blank by
---wrapping `why` narrower, not by trailing spaces). Pure, so tests assert
---the layout without a window.
---@param t DebriefTour
---@param width number
---@param missing_steps? table<number, boolean> step indices whose files are gone
---@return string[] lines
---@return { first: number, last: number }[] ranges
function M._lines(t, width, missing_steps)
  local lines, ranges = { "" }, {}
  -- The summary heads the tour, capped at three lines so a verbose agent
  -- cannot push the steps below the HUD's height cap.
  if t.summary and t.summary:match("%S") then
    local wrapped = wrap(t.summary, math.max(10, width - 3))
    local shown = 0
    for _, text in ipairs(wrapped) do
      shown = shown + 1
      if shown > 3 then
        break
      end
      -- The capped last line ends in "..."; every line is also cut to the
      -- display width (a no-op for lines `wrap` already fitted, and the
      -- only guard for a multibyte word `wrap` kept whole).
      local budget = math.max(1, math.floor(width - 3))
      if shown == 3 and #wrapped > 3 then
        text = truncate(text .. "...", budget)
      else
        text = truncate(text, budget)
      end
      table.insert(lines, "  " .. text)
    end
    table.insert(lines, "")
  end
  -- 1 left pad + 1 right pad on top of the 3-space indent `why` had before.
  local why_width = math.max(10, width - 5)
  for i, step in ipairs(t.steps) do
    local range = step.end_line and step.end_line ~= step.line and ("-" .. step.end_line) or ""
    local pad = missing_steps and missing_steps[i] and "!" or " "
    local loc = pad .. string.format("%d. %s:%d%s", i, step.file, step.line, range)
    if vim.fn.strdisplaywidth(loc) > width then
      loc = truncate(loc, math.floor(width))
    end
    table.insert(lines, loc)
    local first = #lines
    for _, text in ipairs(wrap(step.why, why_width)) do
      table.insert(lines, "    " .. text)
    end
    ranges[i] = { first = first, last = #lines }
  end
  table.insert(lines, "")
  return lines, ranges
end

---Spinner glyph for a 1-based `frame` (wrapping); the live frame when nil.
---@param frame? number
---@return string
local function spinner_glyph(frame)
  local n = (frame or spinner_frame) - 1
  return assert(spinner_frames[n % #spinner_frames + 1])
end

---Display lines for the pending (waiting-for-the-agent) state at `width`
---columns, padded like the tour lines, with the spinner heading the first
---line. Pure, so tests assert the layout without a window.
---@param width number
---@param frame? number spinner frame; the live frame when nil
---@return string[] lines
function M._pending_lines(width, frame)
  local lines = { "" }
  local wrapped = wrap("Debrief request sent — waiting for the agent…", math.max(10, width - 5))
  for i, text in ipairs(wrapped) do
    if i == 1 then
      table.insert(lines, "  " .. spinner_glyph(frame) .. " " .. text)
    else
      table.insert(lines, "  " .. text)
    end
  end
  table.insert(lines, "")
  return lines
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
  if tour and not pending then
    local ranges
    lines, ranges = M._lines(tour, width, missing)
    cur = ranges[index]
  else
    lines = M._pending_lines(width)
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
    lines = M._lines(tour, width, missing)
  else
    lines = M._pending_lines(width)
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
      local substituted = "  " .. spinner_glyph() .. line:sub(6)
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
---@return boolean jumped
local function jump()
  if not tour then
    return false
  end
  local step = tour.steps[index]
  if not step then
    return false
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
  for _, id in ipairs(vim.api.nvim_list_bufs()) do
    vim.api.nvim_buf_clear_namespace(id, line_ns, 0, -1)
  end
  -- `line_hl_group` covers `end_row` itself, so the last highlighted row is
  -- `end_line - 1` (0-based), not `end_line`.
  vim.api.nvim_buf_set_extmark(bufnr, line_ns, first_row - 1, 0, {
    end_row = last_row - 1,
    end_col = 0,
    line_hl_group = "DebriefLine",
    priority = 100,
  })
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
  redraw()
  return jump()
end

---Next step, wrapping from the last back to the first: `]t` held down walks
---the whole tour and starts over.
---@return boolean
function M.next()
  if not tour then
    return M.goto_index(1)
  end
  return M.goto_index(index % #tour.steps + 1)
end

---Previous step, wrapping from the first to the last.
---@return boolean
function M.prev()
  if not tour then
    return M.goto_index(1)
  end
  return M.goto_index((index - 2) % #tour.steps + 1)
end

---@param t DebriefTour
---@param opts? { keep_index?: boolean }
---@return { stale: string|nil, missing: table<number, boolean>, missing_count: integer }
function M.set_tour(t, opts)
  pending = false
  stop_spinner()
  tour = t
  missing, missing_count = tour_mod.missing_steps(t)
  local key = t.root .. "\31" .. (t.branch or "") .. "\31" .. (t.head or "")
  if key ~= stale_key then
    stale_key = key
    stale_reason = tour_mod.stale_reason(t)
  end
  if opts and opts.keep_index then
    index = math.floor(math.max(1, math.min(index, #t.steps)))
  else
    index = 1
  end
  redraw()
  return { stale = stale_reason, missing = missing, missing_count = missing_count }
end

---Buffer-local keys for the HUD. `]t`/`[t` walk from inside the HUD just as
---the global commands do from the code; `<CR>` jumps into the code and
---hides the HUD.
local function map_hud_keys()
  local map = vim.keymap.set
  local opts = { buffer = buf, silent = true }
  -- Walking from inside the HUD jumps the code but returns focus here, so
  -- holding ]t walks the tour without leaving the keyboard; <CR> drops
  -- into the code, hides the HUD, and stays there.
  local walk = function(step)
    return function()
      step()
      M.focus()
    end
  end
  map("n", "]t", walk(M.next), vim.tbl_extend("force", opts, { desc = "Next debrief step" }))
  map("n", "[t", walk(M.prev), vim.tbl_extend("force", opts, { desc = "Previous debrief step" }))
  map("n", "j", walk(M.next), vim.tbl_extend("force", opts, { desc = "Next debrief step" }))
  map("n", "k", walk(M.prev), vim.tbl_extend("force", opts, { desc = "Previous debrief step" }))
  map("n", "<CR>", function()
    if tour and jump() then
      M.hide({ keep_highlight = true })
    end
  end, vim.tbl_extend("force", opts, { desc = "Jump to debrief step and hide HUD" }))
  map(
    "n",
    "gg",
    walk(function()
      M.goto_index(1)
    end),
    vim.tbl_extend("force", opts, { desc = "First debrief step" })
  )
  map(
    "n",
    "G",
    walk(function()
      M.goto_index(#(tour and tour.steps or {}))
    end),
    vim.tbl_extend("force", opts, { desc = "Last debrief step" })
  )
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
    lines = M._lines(tour, hud_width(), missing)
  else
    lines = M._pending_lines(hud_width())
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
  restore_hud_cursor()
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
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    vim.api.nvim_buf_clear_namespace(bufnr, line_ns, 0, -1)
  end
end

---Whether a tour request is in flight (the HUD shows the waiting state).
---@return boolean
function M.is_pending()
  return pending
end

---Show the waiting state in the HUD window — same buffer, geometry, and
---keys as the tour — until `set_tour` replaces it on arrival. Never takes
---focus, so the code stays put while the agent works.
function M.show_pending()
  pending = true
  start_spinner()
  M.open({ focus = false })
end

---Clear the waiting state: repaint the tour when one is loaded, else hide
---the HUD window (nothing to show until the tour arrives).
function M.clear_pending()
  pending = false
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
  stop_spinner()
  M.hide()
  tour = nil
  index = 1
  missing, missing_count, stale_reason, stale_key = {}, 0, nil, ""
end

return M
