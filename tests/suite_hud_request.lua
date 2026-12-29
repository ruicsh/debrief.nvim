-- HUD request suite: toggle, pending modal, request arrival, why box,
-- hidden-HUD watcher reload, failed/completed sinks, direct agents.
-- Continues the scenario suite_hud_walk set up (same dir, same tour).
local hud = require("debrief.hud")

return function(H, ctx)
  local eq, contains = H.eq, H.contains
  local ensure_normal_colors = H.ensure_normal_colors
  local clip_capture_path = H.clip_capture_path
  local line_marks = H.line_marks
  local marks
  local ar, dir, hud_win, original_guicursor, write_tour =
    ctx.ar, ctx.dir, ctx.hud_win, ctx.original_guicursor, ctx.write_tour
  -- toggle: hides the HUD without forgetting the tour; showing again resumes
  -- the current step. With no tour in hand it loads the configured tour.
  local function hud_visible()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        return true
      end
    end
    return false
  end
  local function focused_float()
    return vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative ~= ""
  end
  local function pending_visible()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        -- Wrapped lines join back together: the label can push the phrase
        -- across a wrap boundary.
        local pending_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
        local joined = table.concat(pending_lines, " "):gsub("%s+", " ")
        if joined:find("waiting for the agent", 1, true) then
          return true
        end
      end
    end
    return false
  end
  local function code_state()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative == "" then
        local code_buf = vim.api.nvim_win_get_buf(win)
        local all_marks = vim.api.nvim_buf_get_extmarks(
          code_buf,
          vim.api.nvim_get_namespaces()["debrief.line"],
          0,
          -1,
          { details = true }
        )
        ---@type table[]
        local code_marks = {}
        for _, mark in ipairs(all_marks) do
          if mark[4].line_hl_group then
            table.insert(code_marks, mark)
          end
        end
        return code_buf, vim.api.nvim_win_get_cursor(win), code_marks
      end
    end
    return nil, nil, {}
  end
  ar.setup({ path = dir .. "/.debrief.json" })
  eq(hud_visible(), true, "toggle block starts with the HUD visible")
  eq(ar.toggle(), false, "toggle hides a visible HUD")
  eq(hud_visible(), false, "toggle hide closes the HUD window")
  eq(assert(ar.tour()).title, "Round two", "toggle hide keeps the tour loaded")
  eq(ar.current(), 2, "toggle hide keeps the current step")
  vim.cmd("Debrief toggle")
  eq(hud_visible(), true, "toggle command shows a hidden HUD")
  eq(ar.current(), 2, "toggle show resumes the current step")
  eq(focused_float(), true, "toggle show focuses the HUD")
  eq(ar.toggle(), false, "toggle hides again")
  ar._command({ "close" })
  eq(ar.tour(), nil, "close forgets the tour")
  eq(ar.toggle(), true, "toggle with no tour loads and shows")
  eq(ar.current(), 1, "toggle load starts at the first step")
  eq(hud_visible(), true, "toggle load opens the HUD")
  eq(focused_float(), true, "toggle load focuses the HUD")
  ar._command({ "close" })
  eq(ar.tour(), nil, "close after toggle load forgets the tour")

  -- toggle while a request is pending (watching, no tour yet) cancels the wait:
  -- a later agent rewrite must not pop the HUD back up.
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, _done) end,
    },
  })
  ar.request()
  eq(pending_visible(), true, "pending request shows the waiting modal")
  local function spinner_line()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local hud_text =
          table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), " "):gsub("%s+", " ")
        if hud_text:find("waiting for the agent", 1, true) then
          return hud_text
        end
      end
    end
    return ""
  end
  local spinner_before = spinner_line()
  eq(spinner_before ~= "", true, "pending spinner shows while waiting")
  local animated = vim.wait(3000, function()
    return spinner_line() ~= spinner_before
  end, 20)
  eq(animated, true, "pending spinner animates while waiting")

  -- a spinner tick rewrites only the spinner line: replacing every line
  -- (and resizing) each frame repaints the whole popup, cursor flashing.
  local function pending_hud_buf()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        return vim.api.nvim_win_get_buf(win)
      end
    end
    return nil
  end
  local hud_buf = assert(pending_hud_buf())
  local tick_ranges = {}
  -- returning true from on_lines detaches after the first tick
  vim.api.nvim_buf_attach(hud_buf, false, {
    on_lines = function(_, _, _, firstline, lastline)
      table.insert(tick_ranges, { firstline, lastline })
      return true
    end,
  })
  local ticked = vim.wait(3000, function()
    return #tick_ranges > 0
  end, 20)
  eq(ticked, true, "spinner tick updates the HUD buffer while waiting")
  for _, range in ipairs(tick_ranges) do
    eq(range[1], 1, "spinner tick starts at the spinner line")
    eq(range[2], 2, "spinner tick ends at the spinner line")
  end
  hud.focus()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
  eq(pending_visible(), true, "<CR> while pending does not hide the waiting HUD")
  eq(ar.toggle(), false, "toggle cancels a pending request")
  eq(pending_visible(), false, "toggle cancel hides the waiting modal")
  write_tour("Round three")
  local appeared = vim.wait(800, function()
    return ar.tour() ~= nil
  end, 50)
  eq(appeared, false, "cancelled request does not load the rewritten tour")
  write_tour("Round two")

  ensure_normal_colors()

  -- a tour arriving in response to a transparent request opens the HUD
  -- on arrival and takes focus.
  ar.request()
  eq(pending_visible(), true, "waiting modal shows before the tour arrives")
  eq(focused_float(), false, "waiting modal does not take focus")
  vim.cmd("edit " .. dir .. "/b.ts")
  write_tour("Round requested")
  local requested = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Round requested"
  end, 50)
  eq(requested, true, "requested tour loads on arrival")
  eq(pending_visible(), false, "waiting modal hides when the tour arrives")
  eq(hud_visible(), true, "requested tour opens the HUD on arrival")
  eq(focused_float(), true, "requested tour HUD takes focus on arrival")
  local requested_buf, requested_cursor, requested_marks = code_state()
  eq(
    vim.fn.fnamemodify(vim.api.nvim_buf_get_name(assert(requested_buf)), ":t"),
    "a.ts",
    "requested tour jumps the code to the first step file"
  )
  eq(requested_cursor[1], 3, "requested tour lands the code on the first step line")
  eq(#requested_marks, 1, "requested tour selects the first step in the code")
  local requested_mark = assert(requested_marks[1])
  eq(requested_mark[2], 2, "requested tour highlight starts on the first step row")
  eq(requested_mark[4].end_row, 2, "requested tour highlight ends on the first step row")

  -- focused, the HUD cursor takes the current-step row colours so it
  -- merges into the highlight instead of sitting on it as a block, and
  -- the title takes the bright group.
  local hud_cursor_hl = vim.api.nvim_get_hl(0, { link = false, name = "DebriefHudCursor" })
  local hud_current_hl = vim.api.nvim_get_hl(0, { link = false, name = "DebriefCurrent" })
  local normal_hl = vim.api.nvim_get_hl(0, { link = false, name = "Normal" })
  local expected_cursor_fg = hud_current_hl.fg or normal_hl.fg
  contains(vim.o.guicursor, "n:block-DebriefHudCursor", "focused HUD recolours the normal-mode cursor")
  eq(hud_cursor_hl.bg, hud_current_hl.bg, "HUD cursor background matches the current-step row")
  eq(hud_cursor_hl.fg, expected_cursor_fg, "HUD cursor foreground matches the current-step row")
  local focused_title = assert(vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).title)
  local focused_chunk = assert(focused_title[1])
  eq(focused_chunk[2], "DebriefTitle", "focused hud title uses the bright group")

  -- <CR> in the HUD jumps to the step buffer, hides the HUD, and stays
  -- in the code; tour and step highlight survive the hide.
  hud.goto_index(2)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      hud_win = win
    end
  end
  local dimmed_title = assert(vim.api.nvim_win_get_config(assert(hud_win)).title)
  local dimmed_chunk = assert(dimmed_title[1])
  eq(dimmed_chunk[2], "DebriefTitleDim", "leaving the HUD dims its title")
  hud.focus()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
  eq(hud_visible(), false, "<CR> hides the HUD")
  eq(focused_float(), false, "<CR> leaves focus in the code")
  eq(vim.fn.expand("%:t"), "b.ts", "<CR> jumps to the step file")
  eq(vim.api.nvim_win_get_cursor(0)[1], 2, "<CR> lands on the step line")
  eq(assert(ar.tour()).title, "Round requested", "<CR> hide keeps the tour loaded")
  eq(vim.o.guicursor, original_guicursor, "leaving the HUD restores guicursor")
  vim.o.cursorline = false
  marks = line_marks()
  eq(#marks, 1, "<CR> hide keeps the step highlight")
  local why_kept = false
  local why_ns_cr = vim.api.nvim_get_namespaces()["debrief.why"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_cr, 0, -1, { details = true })) do
    if mark[4].virt_lines then
      why_kept = true
    end
  end
  eq(why_kept, true, "<CR> hide keeps the why box in the code")

  -- walking extras: the jump shows why inline in the code, visited steps
  -- are dimmed, a count walks that many steps, and y yanks the current
  -- step's file:line.
  hud.goto_index(1)
  local why_inline = false
  local why_ns_id = vim.api.nvim_get_namespaces()["debrief.why"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_id, 0, -1, { details = true })) do
    local vt = mark[4].virt_lines
    if vt and mark[2] == 2 and not mark[4].virt_lines_above then
      for _, vline in ipairs(vt) do
        for _, chunk in ipairs(vline) do
          if chunk[2] == "DebriefWhy" and chunk[1]:find("Start in a.", 1, true) then
            why_inline = true
          end
        end
      end
    end
  end
  eq(why_inline, true, "jump shows the step why in a box below its block")

  -- a multi-line block anchors the box on its last row, not its first.
  hud.goto_index(2)
  local why_below_last = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_id, 0, -1, { details = true })) do
    local vt = mark[4].virt_lines
    if vt and mark[2] == 2 and not mark[4].virt_lines_above then
      for _, vline in ipairs(vt) do
        for _, chunk in ipairs(vline) do
          if chunk[2] == "DebriefWhy" and chunk[1]:find("Then b.", 1, true) then
            why_below_last = true
          end
        end
      end
    end
  end
  eq(why_below_last, true, "multi-line block shows why below its last line")
  hud.goto_index(1)
  hud.open()
  local a_buf_now = assert(vim.fn.bufnr(dir .. "/a.ts"))
  eq(
    #vim.api.nvim_buf_get_extmarks(a_buf_now, why_ns_id, 0, -1, {}),
    0,
    "showing the HUD clears the why box from the code"
  )
  ---@type number|nil
  local walked_buf
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      walked_buf = vim.api.nvim_win_get_buf(win)
    end
  end
  local visited_dimmed = false
  local hud_ns_id = vim.api.nvim_get_namespaces()["debrief.hud"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(assert(walked_buf), hud_ns_id, 0, -1, { details = true })) do
    if mark[4].hl_group == "DebriefVisited" then
      visited_dimmed = true
    end
  end
  eq(visited_dimmed, true, "HUD dims visited steps other than the current one")
  local file_marked = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(assert(walked_buf), hud_ns_id, 0, -1, { details = true })) do
    if mark[4].hl_group == "DebriefFile" then
      local marked_line = assert(vim.api.nvim_buf_get_lines(assert(walked_buf), mark[2], mark[2] + 1, false)[1])
      local marked_text = marked_line:sub(mark[3] + 1, mark[4].end_col)
      if marked_text == "a.ts" or marked_text == "b.ts" then
        file_marked = true
      end
    end
  end
  eq(file_marked, true, "HUD colours step filenames with DebriefFile")
  do
    local range_marked = false
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(assert(walked_buf), hud_ns_id, 0, -1, { details = true })) do
      if mark[4].hl_group == "DebriefLineRange" then
        local marked_line = assert(vim.api.nvim_buf_get_lines(assert(walked_buf), mark[2], mark[2] + 1, false)[1])
        local marked_text = marked_line:sub(mark[3] + 1, mark[4].end_col)
        if marked_text:match("^:%d") then
          range_marked = true
        end
      end
    end
    eq(range_marked, true, "HUD dims step line ranges with DebriefLineRange")
  end
  vim.api.nvim_feedkeys("2]t", "mx", false)
  eq(ar.current(), 1, "count prefix wraps the full two-step tour back to step 1")
  if vim.fn.has("win32") == 0 then
    vim.fn.writefile({}, clip_capture_path)
    vim.api.nvim_feedkeys("y", "mx", false)
    eq(vim.fn.readfile(clip_capture_path)[1], "a.ts:3", "y yanks the current step file:line")
  end

  -- a block starting at line 1 still gets its boxed why below it.
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Top",
      steps = { { file = "a.ts", line = 1, why = "Top step." } },
    }),
  }, dir .. "/top.json")
  eq(ar.load(dir .. "/top.json"), true, "load top-of-file tour")
  hud.focus()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
  local top_inline = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_id, 0, -1, { details = true })) do
    local vt = mark[4].virt_lines
    if vt and mark[2] == 0 and not mark[4].virt_lines_above then
      for _, vline in ipairs(vt) do
        for _, chunk in ipairs(vline) do
          if chunk[2] == "DebriefWhy" and chunk[1]:find("Top step.", 1, true) then
            top_inline = true
          end
        end
      end
    end
  end
  eq(top_inline, true, "top-of-file block shows why in a box below line 1")
  ar._command({ "close" })
  write_tour("Round two")

  -- a hidden HUD stays hidden on resize, and a watcher reload while hidden
  -- still updates the tour without popping the HUD back up.
  eq(ar.load(dir .. "/.debrief.json"), true, "load for hidden-HUD checks")
  eq(ar.toggle(), false, "hide HUD for resize check")
  vim.api.nvim_exec_autocmds("VimResized", {})
  local reopened = vim.wait(300, function()
    return hud_visible()
  end, 50)
  eq(reopened, false, "VimResized does not reopen a hidden HUD")
  eq(hud_visible(), false, "HUD still hidden after resize")
  write_tour("Round four")
  local reloaded_hidden = vim.wait(3000, function()
    return assert(ar.tour()).title == "Round four"
  end, 50)
  eq(reloaded_hidden, true, "hidden tour still reloads on rewrite")
  eq(hud_visible(), false, "watcher reload does not reopen a hidden HUD")
  write_tour("Round two")
  ar._command({ "close" })

  -- a failed delivery hides the waiting modal at once.
  ar._command({ "close" })
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, done)
        done(false, "boom")
      end,
    },
  })
  ar.request()
  eq(pending_visible(), false, "failed request hides the waiting modal")

  -- a failed request also restores the watch on the previously loaded tour.
  write_tour("Round one")
  eq(ar.load(dir .. "/.debrief.json"), true, "reload before failed-request watch check")
  ar.setup({
    path = dir .. "/other.json",
    request = {
      sink = function(_, done)
        done(false, "boom")
      end,
    },
  })
  ar.request()
  eq(pending_visible(), false, "failed request with previous tour hides the waiting modal")
  eq(require("debrief.watch").path(), dir .. "/.debrief.json", "failed request restores the previous watch")
  ar._command({ "close" })

  -- a sink that ran its agent to completion and says so (done's third
  -- argument) loads the tour it already wrote, instead of leaving the
  -- watcher baseline to swallow it and the spinner up forever.
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, done)
        write_tour("Sink tour")
        done(true, nil, true)
      end,
    },
  })
  ar.request()
  local sink_loaded = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Sink tour"
  end, 50)
  eq(sink_loaded, true, "completed sink loads the tour it wrote")
  eq(pending_visible(), false, "completed sink hides the waiting modal")
  eq(hud_visible(), true, "completed sink opens the HUD")
  ar._command({ "close" })

  -- safety net: a sink that wrote the tour before a plain done(true) (no
  -- completed flag) still loads it, by the same content-change check.
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, done)
        write_tour("Sink tour two")
        done(true)
      end,
    },
  })
  ar.request()
  local sink_loaded_plain = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Sink tour two"
  end, 50)
  eq(sink_loaded_plain, true, "sink that wrote before done(true) still loads its tour")
  eq(pending_visible(), false, "plain-done sink hides the waiting modal")
  ar._command({ "close" })

  -- a completed sink whose tour does not parse: the error surfaces, pending
  -- clears, and the watch stays on the file so fixing it loads the tour.
  do
    local settle_notices = {}
    local settle_prev_notify = vim.notify
    vim.notify = function(msg)
      table.insert(settle_notices, msg)
    end
    ar.setup({
      path = dir .. "/.debrief.json",
      request = {
        sink = function(_, done)
          vim.fn.writefile({ "not json" }, dir .. "/.debrief.json")
          done(true, nil, true)
        end,
      },
    })
    ar.request()
    vim.notify = settle_prev_notify
    eq(pending_visible(), false, "unparseable completed tour clears the waiting modal")
    eq(ar.tour(), nil, "unparseable completed tour loads nothing")
    contains(table.concat(settle_notices, "\n"), "could not be loaded", "unparseable completed tour says why")
    local ignored_count = 0
    for _ in table.concat(settle_notices, "\n"):gmatch("update ignored") do
      ignored_count = ignored_count + 1
    end
    eq(ignored_count, 0, "failed settle does not also warn the update was ignored")
    vim.fn.delete(dir .. "/.debrief.json")
    local _, missing_err = require("debrief.watch").reload_if_changed(dir .. "/.debrief.json")
    contains(missing_err or "", "missing", "watch reload names a missing file")
    write_tour("Recovered tour")
    local recovered = vim.wait(3000, function()
      local current_tour = ar.tour()
      return current_tour ~= nil and current_tour.title == "Recovered tour"
    end, 50)
    eq(recovered, true, "watch kept after a failed reload loads the fixed tour")
  end
  ar._command({ "close" })
  write_tour("Round two")

  -- Direct-agent tests spawn POSIX shell-script fakes; off Windows only,
  -- same as the delivery tests above.
  local function direct_agent_tests()
    -- a direct agent reports completion only after writing the tour: the
    -- modal hides and the tour loads on completion, watcher baseline aside.
    local direct_dir = vim.fn.tempname()
    vim.fn.mkdir(direct_dir, "p")
    vim.fn.writefile({ "x" }, direct_dir .. "/a.ts")
    local direct_bin = vim.fn.tempname()
    vim.fn.mkdir(direct_bin, "p")
    local direct_script = direct_bin .. "/opencode"
    vim.fn.writefile({
      "#!/bin/sh",
      "cat >/dev/null",
      "cat > " .. direct_dir .. "/.debrief.json <<'EOF'",
      '{"title":"Direct tour","steps":[{"file":"a.ts","line":1,"why":"Written by the direct agent."}]}',
      "EOF",
      "exit 0",
    }, direct_script)
    vim.fn.setfperm(direct_script, "rwxr-xr-x")
    local direct_orig_path = vim.env.PATH
    vim.env.PATH = direct_bin .. ":" .. direct_orig_path
    ar.setup({ path = direct_dir .. "/.debrief.json", agent = { tool = "opencode" } })
    vim.cmd("edit " .. dir .. "/b.ts")
    ar.request()
    eq(pending_visible(), true, "direct request shows the waiting modal while running")
    local direct_loaded = vim.wait(5000, function()
      local current_tour = ar.tour()
      return current_tour ~= nil and current_tour.title == "Direct tour"
    end, 50)
    vim.env.PATH = direct_orig_path
    eq(direct_loaded, true, "direct completion loads the written tour")
    eq(pending_visible(), false, "direct completion hides the waiting modal")
    eq(hud_visible(), true, "direct completion opens the HUD")
    eq(focused_float(), true, "direct completion focuses the HUD")
    local direct_buf, direct_cursor, direct_marks = code_state()
    eq(
      vim.fn.fnamemodify(vim.api.nvim_buf_get_name(assert(direct_buf)), ":t"),
      "a.ts",
      "direct completion jumps the code to the first step file"
    )
    eq(direct_cursor[1], 1, "direct completion lands the code on the first step line")
    eq(#direct_marks, 1, "direct completion selects the first step in the code")
    ar._command({ "close" })
    vim.fn.delete(direct_bin, "rf")
    vim.fn.delete(direct_dir, "rf")

    -- a slow direct agent cancelled mid-run (toggle, then close) must not load,
    -- watch, or open anything once it finally exits.
    local cancel_dir = vim.fn.tempname()
    vim.fn.mkdir(cancel_dir, "p")
    vim.fn.writefile({ "x" }, cancel_dir .. "/a.ts")
    local cancel_bin = vim.fn.tempname()
    vim.fn.mkdir(cancel_bin, "p")
    local cancel_script = cancel_bin .. "/opencode"
    vim.fn.writefile({
      "#!/bin/sh",
      "cat >/dev/null",
      "sleep 1",
      "touch " .. cancel_dir .. "/done_marker",
      "cat > " .. cancel_dir .. "/.debrief.json <<'EOF'",
      '{"title":"Late tour","steps":[{"file":"a.ts","line":1,"why":"Written after cancel."}]}',
      "EOF",
      "exit 0",
    }, cancel_script)
    vim.fn.setfperm(cancel_script, "rwxr-xr-x")
    local cancel_orig_path = vim.env.PATH
    vim.env.PATH = cancel_bin .. ":" .. cancel_orig_path
    ar.setup({ path = cancel_dir .. "/.debrief.json", agent = { tool = "opencode" } })
    ar._command({ "close" })
    ar.request()
    eq(pending_visible(), true, "running direct request shows the waiting modal")
    eq(ar.toggle(), false, "toggle cancels a running direct request")
    local late_loaded = vim.wait(2500, function()
      return ar.tour() ~= nil
    end, 50)
    eq(late_loaded, false, "toggle-cancelled direct completion loads nothing")
    eq(hud_visible(), false, "toggle-cancelled direct completion opens nothing")
    eq(vim.fn.filereadable(cancel_dir .. "/done_marker"), 0, "toggle-cancelled agent was killed before finishing")

    ar.request()
    eq(pending_visible(), true, "second running request shows the waiting modal")
    ar.close()
    local late_loaded2 = vim.wait(2500, function()
      return ar.tour() ~= nil
    end, 50)
    vim.env.PATH = cancel_orig_path
    eq(late_loaded2, false, "close-cancelled direct completion loads nothing")
    eq(hud_visible(), false, "close-cancelled direct completion opens nothing")
    vim.fn.delete(cancel_bin, "rf")
    vim.fn.delete(cancel_dir, "rf")
  end
  if vim.fn.has("win32") == 0 then
    direct_agent_tests()
  end
end
