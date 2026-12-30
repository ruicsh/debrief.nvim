-- HUD walk suite: load a tour, walk steps and wraps, out-of-range and
-- anchor clamps, tab jumps, watcher reload. Builds the shared tour
-- dir and returns it (with ar) as ctx for the request/status suites.
local hud = require("debrief.hud")
local tour_mod = require("debrief.tour")

return function(H, ar)
  local eq = H.eq
  local line_marks = H.line_marks
  -- integration: load a tour from disk, walk it, wrap at both ends.
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "one", "two", "three", "four", "five" }, dir .. "/a.ts")
  vim.fn.writefile({ "x", "y", "z" }, dir .. "/b.ts")
  local function write_tour(title)
    local body = vim.fn.json_encode({
      title = title,
      steps = {
        { file = "a.ts", line = 3, why = "Start in a." },
        { file = "b.ts", line = 2, end_line = 3, why = "Then b." },
      },
    })
    vim.fn.writefile(vim.split(body, "\n"), dir .. "/.debrief.json")
  end
  -- The shared tour dir is a git repository and the working directory
  -- for the HUD suites: configured/store tours resolve steps against
  -- the cwd git root, so the fixtures' repo-relative steps land here.
  -- Restored by the status suite (last HUD suite) via ctx.prev_cwd.
  vim.fn.system({ "git", "init", "-q", "-b", "main", dir })
  eq(vim.v.shell_error, 0, "hud fixture git init succeeds")
  dir = assert(tour_mod.git_root(dir))
  local prev_cwd = vim.fn.getcwd()
  vim.fn.chdir(dir)
  write_tour("Round one")

  -- the HUD recolours its cursor from the saved `guicursor` (global-only)
  -- only while focused, and turns off cursorline/column in its window.
  local original_guicursor = vim.o.guicursor
  vim.o.cursorline = true
  eq(ar.load(dir .. "/.debrief.json"), true, "load succeeds")
  eq(assert(ar.tour()).title, "Round one", "load sets the tour")
  eq(vim.fn.expand("%:t"), "a.ts", "load jumps to the first step file")
  eq(vim.api.nvim_win_get_cursor(0)[1], 3, "load lands on the first step line")
  eq(vim.o.guicursor, original_guicursor, "unfocused HUD leaves guicursor alone")
  ---@type number|nil
  local hud_win
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      hud_win = win
    end
  end
  eq(vim.wo[assert(hud_win)].cursorline, false, "HUD window disables cursorline")
  eq(vim.wo[assert(hud_win)].cursorcolumn, false, "HUD window disables cursorcolumn")

  local marks = line_marks()
  eq(#marks, 1, "load places one step highlight")
  eq(marks[1][2], 2, "single-line step highlight starts on its row")
  eq(marks[1][4].end_row, 2, "single-line step highlight ends on its row")
  eq(marks[1][4].line_hl_group, "DebriefLine", "step highlight uses DebriefLine")

  local floats = 0
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      floats = floats + 1
    end
  end
  eq(floats, 1, "load opens one HUD float")
  ---@type string[]|nil
  local hud_lines
  ---@type table[]|nil
  local hud_title
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      hud_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
      ---@cast hud_title table[]
      hud_title = vim.api.nvim_win_get_config(win).title
    end
  end
  hud_title = assert(hud_title)
  hud_lines = assert(hud_lines)
  local title_chunk = assert(hud_title[1])
  eq(title_chunk[1], " Round one (1/2) ", "hud title shows the tour title and step count")
  eq(title_chunk[2], "DebriefTitleDim", "unfocused hud title uses the dimmed group")
  eq(hud_lines[1], "", "hud buffer starts with the padding row")
  eq(hud_lines[#hud_lines], "", "hud buffer ends with the padding row")
  eq(assert(hud_lines[2]):sub(1, 3), " 1.", "hud buffer first step is padded left")

  ar.next()
  eq(vim.fn.expand("%:t"), "b.ts", "next jumps to the second step file")
  eq(vim.api.nvim_win_get_cursor(0)[1], 2, "next lands on the second step line")
  marks = line_marks()
  eq(#marks, 1, "next places one step highlight")
  eq(marks[1][2], 1, "multi-line step highlight starts on its row")
  eq(marks[1][4].end_row, 2, "multi-line step highlight ends on its last row, not one past it")
  eq(ar.current(), 2, "next advances the index")
  local a_buf = assert(vim.fn.bufnr(dir .. "/a.ts"))
  local a_marks = vim.api.nvim_buf_get_extmarks(a_buf, vim.api.nvim_get_namespaces()["debrief.line"], 0, -1, {})
  eq(#a_marks, 0, "jump clears the previous file highlight")

  ar.next()
  eq(ar.current(), 1, "next wraps to the first step")

  ar.prev()
  eq(ar.current(), 2, "prev wraps to the last step")

  ar.next(2)
  eq(ar.current(), 2, "next(2) wraps a full two-step tour back to itself")
  hud.goto_index(1)
  ar._command({ "next", "2" })
  eq(ar.current(), 1, ":Debrief next 2 walks two steps")
  ar._command({ "prev", "2" })
  eq(ar.current(), 1, ":Debrief prev 2 walks back two steps")
  ar._command({ "next", "-2" })
  eq(ar.current(), 2, ":Debrief next rejects a negative count")
  ar._command({ "next", "1.5" })
  eq(ar.current(), 1, ":Debrief next rejects a fractional count")

  -- out-of-range agent line numbers clamp instead of throwing on the extmark.
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Out of range",
      steps = { { file = "a.ts", line = 99, end_line = 120, why = "Past the end." } },
    }),
  }, dir .. "/oor.json")
  eq(ar.load(dir .. "/oor.json"), true, "load tolerates out-of-range step lines")
  eq(vim.api.nvim_win_get_cursor(0)[1], 5, "out-of-range step clamps cursor to the last line")
  marks = line_marks()
  eq(#marks, 1, "out-of-range step still highlights")
  eq(marks[1][2], 4, "out-of-range highlight starts on the last row")
  eq(marks[1][4].end_row, 4, "out-of-range highlight ends on the last row")
  -- anchor resolution on load: a drifted hint line lands on the quoted code.
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Anchored",
      steps = { { file = "a.ts", line = 1, anchor = "four", why = "Drifted hint." } },
    }),
  }, dir .. "/anchor.json")
  eq(ar.load(dir .. "/anchor.json"), true, "load tolerates a drifted hint with an anchor")
  eq(vim.api.nvim_win_get_cursor(0)[1], 4, "anchor tour lands on the quoted line despite the hint")
  eq(ar.load(dir .. "/.debrief.json"), true, "reload the two-step tour after out-of-range check")
  ar.next()
  eq(ar.current(), 2, "restored to step 2 after out-of-range check")

  -- a jump lands in the current tab, not the tab the HUD was opened from.
  vim.cmd("tabnew")
  local new_tab = vim.api.nvim_get_current_tabpage()
  ar.next()
  eq(vim.api.nvim_get_current_tabpage(), new_tab, "jump stays in the current tab")
  eq(vim.fn.expand("%:t"), "a.ts", "jump in new tab opens the step file")
  vim.cmd("tabclose")
  ar.next()
  eq(ar.current(), 2, "restored to step 2 after tab check")

  -- watcher: an agent rewrite reloads in place and keeps the current step.
  write_tour("Round two")
  local reloaded = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Round two"
  end, 50)
  eq(reloaded, true, "watcher reloads a rewritten tour")
  eq(ar.current(), 2, "reload keeps the current step")
  return {
    ar = ar,
    dir = dir,
    hud_win = hud_win,
    original_guicursor = original_guicursor,
    prev_cwd = prev_cwd,
    write_tour = write_tour,
  }
end
