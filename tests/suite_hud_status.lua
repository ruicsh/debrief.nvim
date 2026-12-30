-- HUD status suite: user commands, stale/missing/deleted/renamed step
-- states, annex cycling, painted devicons. Ends the walk scenario.
local hud = require("debrief.hud")
local tour_mod = require("debrief.tour")

return function(H, ctx)
  local eq, contains = H.eq, H.contains
  local ar, dir = ctx.ar, ctx.dir
  -- the user command itself: `load` takes its path argument, bare opens.
  vim.cmd("Debrief load " .. dir .. "/.debrief.json")
  eq(assert(ar.tour()).title, "Round two", "user command load takes a path argument")
  vim.cmd("Debrief")
  eq(ar.current(), 1, "bare command opens at the current step")
  vim.cmd("Debrief close")
  eq(ar.tour(), nil, "user command close forgets the tour")

  -- load: a tour naming another branch in its file is not stale — the
  -- viewer stamps branch from git at load and ignores the file's copy.
  -- Staleness badges only once the branch moves after that load. One step
  -- file is gone, which warns by name at load and in the HUD step list.
  local stale_dir = vim.fn.tempname()
  vim.fn.mkdir(stale_dir, "p")
  vim.fn.writefile({ "one", "two" }, stale_dir .. "/a.ts")
  vim.fn.system({ "git", "init", "-q", "-b", "main", stale_dir })
  eq(vim.v.shell_error, 0, "stale fixture git init succeeds")
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Stale tour",
      branch = "other-branch",
      repo = stale_dir,
      steps = {
        { file = "a.ts", line = 1, why = "Still here." },
        { file = "gone.ts", line = 1, why = "Deleted since." },
      },
    }),
  }, stale_dir .. "/stale.json")
  local stale_warnings = {}
  local stale_orig_notify = vim.notify
  vim.notify = function(msg)
    table.insert(stale_warnings, msg)
  end
  local stale_loaded = ar.load(stale_dir .. "/stale.json")
  vim.notify = stale_orig_notify
  eq(stale_loaded, true, "stale tour still loads")
  local stale_text = table.concat(stale_warnings, "\n")
  eq(stale_text:find("branch changed", 1, true), nil, "load trusts the branch stamped at load, not the file's copy")
  contains(stale_text, "missing", "load warns about the missing step file")
  local stale_hud_lines = {}
  local function stale_title_now()
    local title = ""
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        stale_hud_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
        local chunk = assert(vim.api.nvim_win_get_config(win).title[1])
        title = tostring(chunk[1])
      end
    end
    return title
  end
  local stale_title = stale_title_now()
  eq(stale_title:find("stale", 1, true), nil, "HUD title has no stale badge for the branch stamped at load")
  contains(stale_title, "missing", "HUD title badges missing step files")
  local stale_marked = false
  for _, line in ipairs(stale_hud_lines) do
    if line:find("2. ! gone.ts:1", 1, true) then
      stale_marked = line:find("! gone.ts", 1, true) ~= nil
    end
  end
  eq(stale_marked, true, "HUD marks the missing step file")
  local stale_status = hud.set_tour(assert(ar.tour()))
  eq(stale_status.stale, nil, "set_tour reports no stale reason against the stamped branch")
  eq(stale_status.missing_count, 1, "set_tour reports the missing count")
  eq(stale_status.missing[2], true, "set_tour reports the missing step index")
  eq(hud.goto_index(2), false, "goto a missing step fails")
  hud.goto_index(1)
  local gone_dimmed = false
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      local stale_hud_buf = vim.api.nvim_win_get_buf(win)
      for _, mark in
        ipairs(
          vim.api.nvim_buf_get_extmarks(
            stale_hud_buf,
            vim.api.nvim_get_namespaces()["debrief.hud"],
            0,
            -1,
            { details = true }
          )
        )
      do
        if mark[4].hl_group == "DebriefVisited" then
          gone_dimmed = true
        end
      end
    end
  end
  eq(gone_dimmed, false, "a step that never opened is not marked visited")

  -- stale refresh: switching the repo away from the branch stamped at
  -- load badges stale without reloading the tour file (the
  -- BufEnter/FocusGained path); switching back clears it.
  vim.fn.system({ "git", "-C", stale_dir, "symbolic-ref", "HEAD", "refs/heads/other-branch" })
  eq(vim.v.shell_error, 0, "stale fixture branch switch succeeds")
  local stale_before = hud.refresh_status()
  contains(stale_before.stale or "", "branch changed", "refresh_status reports the live stale reason")
  contains(stale_title_now(), "stale", "HUD title badges a tour stale since load")
  vim.fn.system({ "git", "-C", stale_dir, "symbolic-ref", "HEAD", "refs/heads/main" })
  eq(vim.v.shell_error, 0, "stale fixture branch switch back succeeds")
  local stale_after = hud.refresh_status()
  eq(stale_after.stale, nil, "refresh_status clears stale after the branch matches the stamp")
  eq(stale_after.missing_count, 1, "refresh_status still reports the missing file")

  -- deleted steps: set/goto succeed without opening the gone file.
  local del_tour = assert(tour_mod.parse({
    title = "Del",
    steps = {
      { file = "gone.ts", line = 1, why = "Removed file.", kind = "deleted" },
      { file = "a.ts", line = 1, why = "Still here." },
    },
  }, stale_dir, stale_dir .. "/del.json"))
  local del_status = hud.set_tour(del_tour)
  eq(del_status.missing_count, 0, "set_tour never reports a deleted step missing")
  eq(hud.goto_index(1), true, "goto a deleted step succeeds")
  eq(hud.goto_index(2), true, "goto past a deleted step lands on the live file")

  -- renamed steps: the new path exists, so never missing; goto lands there.
  do
    local ren_tour = assert(tour_mod.parse({
      title = "Ren",
      steps = {
        { file = "a.ts", old_file = "gone.ts", line = 1, why = "Moved here.", kind = "renamed" },
      },
    }, stale_dir, stale_dir .. "/ren.json"))
    local ren_status = hud.set_tour(ren_tour)
    eq(ren_status.missing_count, 0, "set_tour never reports a renamed step with a live new path missing")
    eq(hud.goto_index(1), true, "goto a renamed step succeeds")
    eq(vim.fn.expand("%:t"), "a.ts", "goto a renamed step lands on the new path")
    local status_marked = false
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local ren_hud_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              ren_hud_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group == "DebriefStatus" then
            local loc_line = assert(vim.api.nvim_buf_get_lines(ren_hud_buf, mark[2], mark[2] + 1, false)[1])
            status_marked = loc_line:sub(mark[3] + 1, mark[4].end_col) == "M"
          end
        end
      end
    end
    eq(status_marked, true, "HUD paints the M status with DebriefStatus")
    local status_tour = assert(tour_mod.parse({
      title = "St",
      steps = {
        { file = "gone.ts", line = 1, why = "Del.", kind = "deleted" },
        { file = "miss.ts", line = 1, why = "Miss." },
      },
    }, stale_dir, stale_dir .. "/status.json"))
    hud.set_tour(status_tour)
    hud.goto_index(1)
    local painted_icons = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local status_hud_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              status_hud_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group then
            local loc_line = assert(vim.api.nvim_buf_get_lines(status_hud_buf, mark[2], mark[2] + 1, false)[1])
            painted_icons[loc_line:sub(mark[3] + 1, mark[4].end_col)] = mark[4].hl_group
          end
        end
      end
    end
    eq(painted_icons.D, "DebriefStatus", "HUD paints the D status with DebriefStatus")
    eq(painted_icons["!"], "DebriefStatus", "HUD paints the ! status with DebriefStatus")
  end

  -- also annex: step walks stay on main files; the also cycle wraps
  -- inside the step, skipping missing entries, and never advances it.
  do
    vim.fn.writefile({ "x", "y" }, stale_dir .. "/b.ts")
    vim.fn.writefile({ "x", "y", "z" }, stale_dir .. "/c.ts")
    local annex = assert(tour_mod.parse({
      title = "Annex",
      steps = {
        {
          file = "a.ts",
          line = 1,
          why = "Main step.",
          also = {
            { file = "b.ts", line = 2 },
            { file = "gone.ts", line = 1 },
            { file = "c.ts", line = 3 },
          },
        },
        { file = "a.ts", line = 2, why = "Second step." },
      },
    }, stale_dir, stale_dir .. "/annex.json"))
    hud.set_tour(annex)
    hud.open({ focus = false })
    eq(hud.goto_index(1), true, "goto an annex step lands on its main file")
    eq(vim.fn.expand("%:t"), "a.ts", "annex step main file")
    local annex_title = ""
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local title = vim.api.nvim_win_get_config(win).title
        if title and title[1] then
          annex_title = assert(title[1])[1]
        end
      end
    end
    contains(annex_title, "(1/2 · 1/4)", "hud title shows step and location counts")
    local annex_dimmed = false
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local annex_hud_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              annex_hud_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group == "DebriefAlsoFile" then
            local marked_line = assert(vim.api.nvim_buf_get_lines(annex_hud_buf, mark[2], mark[2] + 1, false)[1])
            local span = marked_line:sub(mark[3] + 1, mark[4].end_col)
            if span == "b.ts" or span == "c.ts" then
              annex_dimmed = true
            end
          end
        end
      end
    end
    eq(annex_dimmed, true, "HUD paints annex filenames with DebriefAlsoFile")
    eq(hud.also_next(), true, "also-next leaves the main file")
    eq(vim.fn.expand("%:t"), "b.ts", "also-next lands on the first annex file")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "also-next lands on the annex line")
    eq(hud.also_next(), true, "also-next skips the missing annex entry")
    eq(vim.fn.expand("%:t"), "c.ts", "also-next lands past the missing entry")
    eq(vim.api.nvim_win_get_cursor(0)[1], 3, "also-next lands on the last annex line")
    eq(hud.also_next(), true, "also-next wraps inside the step")
    eq(vim.fn.expand("%:t"), "a.ts", "also-next wraps back to the main file")
    eq(hud.also_prev(), true, "also-prev wraps inside the step")
    eq(vim.fn.expand("%:t"), "c.ts", "also-prev wraps to the last live annex entry")
    eq(hud.also_next(2), true, "also-next count cycles locations")
    eq(vim.fn.expand("%:t"), "b.ts", "also-next 2 from the last entry lands on the first annex")
    eq(ar.current(), 1, "also cycle never advances the step")
    ar._command({ "also-next" })
    eq(vim.fn.expand("%:t"), "c.ts", ":Debrief also-next cycles the annex")
    ar._command({ "also-prev" })
    eq(vim.fn.expand("%:t"), "b.ts", ":Debrief also-prev cycles back")
    hud.hide()
    eq(ar.toggle(), true, "toggle reopens the hidden HUD")
    vim.cmd("wincmd p")
    eq(vim.fn.expand("%:t"), "b.ts", "reopen resumes the annex location, not the main file")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "reopen resumes the annex line")
    eq(hud.also_next(1000000), true, "also-next huge count jumps directly")
    eq(vim.fn.expand("%:t"), "c.ts", "also-next huge count lands by modulo")
    eq(hud.next(), true, "next leaves the annex step")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "next lands on the second step main line")
    eq(hud.also_next(), false, "also-next on a step without also is a no-op")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "no-op also-next stays on the step")
  end
  -- devicons: off by default; hud.devicons=true paints a stubbed
  -- nvim-web-devicons' glyphs in its own DevIcon* groups on main and
  -- annex rows, and hud.devicons=false drops them again.
  do
    package.loaded["nvim-web-devicons"] = {
      get_icon = function(name)
        if name:match("%.ts$") then
          return "T", "DevIconTs"
        end
        return "F", "DevIconFile"
      end,
    }
    require("debrief").setup({})
    local iconed = assert(tour_mod.parse({
      title = "Icons",
      steps = {
        { file = "a.ts", line = 1, why = "Iconed.", also = { { file = "b.ts", line = 1 } } },
      },
    }, stale_dir, stale_dir .. "/icons.json"))
    hud.set_tour(iconed)
    hud.open({ focus = false })
    local painted_icon_groups = {}
    local function hud_lines_now()
      local collected = {}
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
          collected = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
        end
      end
      return collected
    end
    eq(
      vim.tbl_contains(hud_lines_now(), " 1. a.ts:1"),
      true,
      "hud.devicons defaults to false: no file icon on main row"
    )
    require("debrief").setup({ hud = { devicons = true } })
    hud.goto_index(1)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local icon_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              icon_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group and mark[4].hl_group:sub(1, 7) == "DevIcon" then
            local icon_line = assert(vim.api.nvim_buf_get_lines(icon_buf, mark[2], mark[2] + 1, false)[1])
            painted_icon_groups[icon_line:sub(mark[3] + 1, mark[4].end_col)] = mark[4].hl_group
          end
        end
      end
    end
    eq(painted_icon_groups.T, "DevIconTs", "HUD paints file icons with the devicon group")
    eq(vim.tbl_contains(hud_lines_now(), " 1. T a.ts:1"), true, "HUD main location line carries the file icon")
    eq(vim.tbl_contains(hud_lines_now(), "    - T b.ts:1"), true, "HUD annex location line carries the file icon")
    require("debrief").setup({ hud = { devicons = false } })
    hud.goto_index(1)
    eq(vim.tbl_contains(hud_lines_now(), " 1. a.ts:1"), true, "hud.devicons=false drops the file icons on repaint")
    require("debrief").setup({})
    package.loaded["nvim-web-devicons"] = nil
    hud.hide()
  end

  -- validation badges: changed files no step references badge as
  -- uncovered beside stale/missing, alongside anchor-miss, blank-why,
  -- and duplicate badges; the tour still loads and walks (warn only).
  do
    local valid_dir = vim.fn.tempname()
    vim.fn.mkdir(valid_dir, "p")
    H.run_git({ "git", "init", "-q", "-b", "main", valid_dir })
    vim.fn.writefile({ "one", "two" }, valid_dir .. "/a.ts")
    vim.fn.writefile({ "x", "y" }, valid_dir .. "/b.ts")
    vim.fn.writefile({ "gone" }, valid_dir .. "/c.ts")
    vim.fn.writefile({ "old" }, valid_dir .. "/old.ts")
    H.run_git({ "git", "-C", valid_dir, "add", "." })
    H.run_git({
      "git",
      "-C",
      valid_dir,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    vim.fn.writefile({ "one", "two", "three" }, valid_dir .. "/a.ts")
    vim.fn.writefile({ "x", "y", "z" }, valid_dir .. "/b.ts")
    vim.fn.delete(valid_dir .. "/c.ts")
    -- Unstaged rename: status shows the old path deleted plus the new
    -- path untracked; the step's `old_file` must cover the old path.
    eq(vim.fn.rename(valid_dir .. "/old.ts", valid_dir .. "/renamed.ts"), 0, "validation fixture unstaged rename moves")
    vim.fn.writefile({ "uncovered" }, valid_dir .. "/d.ts")
    vim.fn.writefile({ "lock" }, valid_dir .. "/yarn.lock")

    local valid_tour = assert(tour_mod.parse({
      title = "Valid",
      steps = {
        { file = "a.ts", line = 1, anchor = "one", why = "Main.", also = { { file = "b.ts", line = 1 } } },
        { file = "a.ts", line = 1 },
        { file = "b.ts", line = 2, anchor = "not in b", why = "Miss step." },
        { file = "c.ts", line = 1, kind = "deleted", why = "Gone." },
        { file = "renamed.ts", old_file = "old.ts", line = 1, kind = "renamed", why = "Moved." },
      },
    }, valid_dir, valid_dir .. "/valid.json"))
    local valid_status = hud.set_tour(valid_tour)
    local found_validation = assert(valid_status.validation)
    eq(found_validation.anchor_hits, 1, "hud status counts anchor hits")
    eq(found_validation.anchor_misses, 1, "hud status counts anchor misses")
    eq(found_validation.blank_why, 1, "hud status counts blank-why steps")
    eq(found_validation.duplicates, 1, "hud status counts duplicate resolved locations")
    eq(found_validation.uncovered_count, 1, "hud status counts uncovered changed files only")
    eq(found_validation.uncovered[1], "d.ts", "hud status names the uncovered changed file")
    hud.open({ focus = false })
    local function hud_title_now()
      local title = ""
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
          local chunk = assert(vim.api.nvim_win_get_config(win).title[1])
          title = tostring(chunk[1])
        end
      end
      return title
    end
    local valid_title = hud_title_now()
    contains(valid_title, "1 uncovered", "HUD title badges uncovered changed files")
    contains(valid_title, "1 anchor miss", "HUD title badges anchor misses")
    contains(valid_title, "1 blank why", "HUD title badges blank-why steps")
    contains(valid_title, "1 duplicate", "HUD title badges duplicate locations")
    eq(hud.goto_index(1), true, "validation tour still walks")

    vim.fn.writefile({ "also uncovered" }, valid_dir .. "/e.ts")
    local refreshed = hud.refresh_status()
    eq(assert(refreshed.validation).uncovered_count, 2, "refresh_status recomputes uncovered against the live repo")
    contains(hud_title_now(), "2 uncovered", "HUD title updates uncovered after refresh")
    vim.fn.delete(valid_dir, "rf")
  end

  ar._command({ "close" })
  vim.fn.chdir(ctx.prev_cwd)
  vim.fn.delete(stale_dir, "rf")
end
