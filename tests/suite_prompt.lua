-- Prompt suite: schema text, base stamping, renames, numbered diff, lockfiles.
local prompt_mod = require("debrief.prompt")

return function(H)
  local eq, contains = H.eq, H.contains
  local run_git = H.run_git
  -- prompt: names the file, the schema, and the logical ordering rule.
  local text = prompt_mod.build("/repo/.debrief.json", "/repo")
  contains(text, "/repo/.debrief.json", "prompt names the tour path")
  contains(text, '"steps"', "prompt shows the schema")
  contains(text, "entry point first", "prompt demands logical order")
  contains(text, "One waypoint per logical change", "prompt asks for logical-change steps, not per-file steps")
  contains(text, "Do not read whole changed files", "prompt limits reads to hunk context")
  contains(text, "read one only past the truncation point", "prompt limits untracked reads to past the bake")
  contains(text, "15 steps or fewer", "prompt gives a soft step target")
  contains(text, "Fold mechanical companions", "prompt folds tests/docs/config into supporting steps")
  contains(text, '"also"', "prompt schema carries also annex entries")
  contains(text, '"anchor"', "prompt schema carries anchor")
  contains(text, "1-3 sentences on the overall change", "prompt schema asks for a 1-3 sentence summary")
  contains(
    text,
    '"anchor": "exact line(s) of code starting the block"',
    "prompt schema carries an anchor line (two when generic)"
  )
  contains(text, "verbatim, trimmed line of code", "prompt asks for a verbatim trimmed anchor")
  contains(text, "generic on its own", "prompt names the generic-first-line case")
  contains(text, "two consecutive lines instead", "prompt allows a two-line anchor for a generic first line")
  contains(text, "approximate line hint", "prompt takes an approximate line hint from the diff")
  contains(text, "Omit end_line when unsure instead of guessing", "prompt drops the end_line guessing duty")
  contains(text, "snaps a declaration's end from Treesitter", "prompt names the treesitter end repair")
  contains(
    text,
    "Do not run extra file reads just to count or verify line numbers",
    "prompt forbids verification reads"
  )
  contains(text, "viewer resolves anchor dynamically", "prompt says the viewer resolves anchors")
  contains(text, "omit anchor and line/end_line", "prompt says deleted steps omit anchor and lines")
  eq(text:find("nl -ba", 1, true), nil, "prompt no longer asks for nl verification")
  eq(text:find("grep -n", 1, true), nil, "prompt no longer asks for grep verification")
  eq(text:find("Verify every claimed line", 1, true), nil, "prompt no longer requires line verification")
  contains(text, "annex stops", "prompt names also as opt-in annex stops")
  contains(text, "as also entries", "prompt folds companions into also entries")
  eq(text:find("One waypoint per changed file", 1, true), nil, "prompt no longer mandates a step per file")
  eq(text:find("Cover every file you changed", 1, true), nil, "prompt no longer mandates covering every file")
  contains(text, "relative to the repository root (/repo)", "prompt states step paths resolve against the repo root")
  eq(text:find('"timestamp":', 1, true), nil, "prompt schema carries no timestamp for the agent to copy")
  eq(text:find('"repo":', 1, true), nil, "prompt schema carries no repo for the agent to copy")
  eq(text:find('"branch":', 1, true), nil, "prompt schema carries no branch for the agent to copy")
  eq(text:find('"head":', 1, true), nil, "prompt schema carries no head for the agent to copy")
  contains(text, "do not write timestamp/repo/branch/head", "prompt leaves meta stamping to the viewer")
  contains(text, '"base": null', "prompt schema still carries base")
  contains(text, "parallel blocks", "prompt batches independent tool calls")
  contains(text, "don't re-run", "prompt skips git listings already baked in")
  eq(
    text:find("Cover every behavior-meaningful change. Fold mechanical companions", 1, true),
    nil,
    "prompt mega-bullet is split into atomic rules"
  )
  contains(text, "Name the folded group in that step's why", "prompt names the folded group in why")
  contains(
    text,
    "Pure formatting and generated files get no entry unless they change behavior",
    "prompt excludes pure formatting entries"
  )
  contains(
    text,
    "Mention a dependency bump in the summary only when its manifest",
    "prompt gates dependency-bump mentions on the manifest"
  )
  contains(text, "No waypoints for unchanged code", "prompt forbids waypoints for unchanged code")
  contains(
    text,
    "Deleted and renamed non-lockfile files always get their own step",
    "prompt gives deleted and renamed files their own step"
  )
  contains(
    text,
    "Lockfiles get no entry and are excluded from the diff above, even when deleted or renamed",
    "prompt gives lockfiles no entry"
  )
  contains(
    text,
    "Example steps (shape only; do not copy their paths, anchors, or lines)",
    "prompt example is marked shape-only"
  )
  contains(text, '"file": "src/main.lua", "kind": "entry"', "prompt example shows an entry step")
  contains(text, '"file": "tests/test_report.lua"', "prompt example folds the test into also")
  contains(
    text,
    "Centralizes report assembly so all callers share one format",
    "prompt example core why gives the reason, not a restatement"
  )
  contains(text, "its tests are folded in as also entries", "prompt example why names the folded group")
  contains(text, "silently re-check the draft", "prompt asks for a silent pre-write self-check")
  contains(text, "make no new reads or tool calls for the check", "prompt self-check makes no tool calls")
  contains(text, "every step has a why", "prompt self-check confirms why on every step")

  -- prompt: an explicit base stamps the schema and names the diff range;
  -- an option-injection-shaped base drops to null and never reaches the text.
  local base_repo = vim.fn.tempname()
  vim.fn.mkdir(base_repo, "p")
  run_git({ "git", "init", "-q", "-b", "main", base_repo })
  run_git({
    "git",
    "-C",
    base_repo,
    "-c",
    "user.email=t@example.com",
    "-c",
    "user.name=t",
    "commit",
    "-q",
    "--allow-empty",
    "-m",
    "init",
  })
  local based_text = prompt_mod.build(base_repo .. "/.debrief.json", base_repo, "main")
  contains(based_text, '"base": "main"', "prompt stamps the explicit base")
  contains(based_text, "git diff --find-renames main...HEAD", "prompt inspects against the base")
  eq(based_text:find("Line-numbered diff", 1, true), nil, "clean tree prompt carries no numbered diff section")
  local invalid_base_text = prompt_mod.build(base_repo .. "/.debrief.json", base_repo, "--upload-pack=touch")
  contains(invalid_base_text, '"base": null', "option-shaped base is dropped")
  eq(invalid_base_text:find("--upload-pack", 1, true), nil, "invalid base never reaches the prompt")
  vim.fn.delete(base_repo, "rf")

  -- prompt: renames surface as R lines with both paths (staged in status,
  -- committed in the base diff), never as a bare new name hiding the old.
  do
    local rename_repo = vim.fn.tempname()
    vim.fn.mkdir(rename_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", rename_repo })
    vim.fn.writefile({ "one", "two", "three" }, rename_repo .. "/old.lua")
    run_git({ "git", "-C", rename_repo, "add", "." })
    run_git({
      "git",
      "-C",
      rename_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "init",
    })
    run_git({ "git", "-C", rename_repo, "checkout", "-qb", "feature" })
    run_git({ "git", "-C", rename_repo, "mv", "old.lua", "new.lua" })
    local staged_text = prompt_mod.build(rename_repo .. "/.debrief.json", rename_repo)
    contains(staged_text, "R  old.lua -> new.lua", "prompt lists a staged rename with both paths")
    run_git({
      "git",
      "-C",
      rename_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "rename",
    })
    local committed_text = prompt_mod.build(rename_repo .. "/.debrief.json", rename_repo, "main")
    contains(committed_text, "R100\told.lua\tnew.lua", "prompt lists a committed rename with both paths")
    contains(committed_text, "old_file", "prompt tells the agent the renamed step shape")
    vim.fn.delete(rename_repo, "rf")
  end

  -- prompt: the baked diff is line-numbered for the new file (added/context
  -- at their own numbers, deleted at old numbers, no @@ headers to count
  -- from), for the worktree diff, the committed base diff, and any
  -- uncommitted diff layered on a based round.
  do
    local diff_repo = vim.fn.tempname()
    vim.fn.mkdir(diff_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", diff_repo })
    vim.fn.writefile({
      "local function loaded() -- current step (1 when no debrief loaded)",
      "local b = 2",
      "local c = 3",
      "local d = 4",
      "local e = 5",
    }, diff_repo .. "/src.lua")
    run_git({ "git", "-C", diff_repo, "add", "." })
    run_git({
      "git",
      "-C",
      diff_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    vim.fn.writefile({
      "local function loaded() -- current step (1 when no debrief loaded)",
      "local function compute()",
      "  return 2",
      "end",
      "local c = 3",
      "local d = 4",
      "local e = 5",
    }, diff_repo .. "/src.lua")
    -- Forced color output must not break the numbered-diff parse.
    run_git({ "git", "-C", diff_repo, "config", "color.diff", "always" })
    local worktree_text = prompt_mod.build(diff_repo .. "/.debrief.json", diff_repo)
    run_git({ "git", "-C", diff_repo, "config", "--unset", "color.diff" })
    contains(worktree_text, "Line-numbered diff vs HEAD (worktree numbers", "prompt bakes a numbered worktree diff")
    contains(worktree_text, " 1:local function loaded()", "numbered diff numbers context lines")
    contains(worktree_text, "+2:local function compute()", "numbered diff numbers added lines")
    contains(worktree_text, "+3:  return 2", "numbered diff keeps added line text verbatim")
    contains(worktree_text, "-2:local b = 2", "numbered diff numbers deleted lines at old numbers")
    eq(worktree_text:find("@@ -1,", 1, true), nil, "numbered diff carries no raw hunk headers")
    run_git({ "git", "-C", diff_repo, "checkout", "-qb", "feature" })
    run_git({ "git", "-C", diff_repo, "add", "." })
    run_git({
      "git",
      "-C",
      diff_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "change",
    })
    local committed_text = prompt_mod.build(diff_repo .. "/.debrief.json", diff_repo, "main")
    contains(
      committed_text,
      "Line-numbered diff main...HEAD (HEAD-tree numbers",
      "based prompt labels its committed diff by tree"
    )
    contains(committed_text, "+2:local function compute()", "based prompt bakes a numbered committed diff")
    eq(
      committed_text:find("Line-numbered uncommitted diff", 1, true),
      nil,
      "clean worktree adds no uncommitted numbered diff"
    )
    vim.fn.writefile({
      "local function loaded() -- current step (1 when no debrief loaded)",
      "local function compute()",
      "  return 2",
      "end",
      "local c = 3",
      "local d = 4",
      "local e = 5",
      "local f = 6",
    }, diff_repo .. "/src.lua")
    local uncommitted_text = prompt_mod.build(diff_repo .. "/.debrief.json", diff_repo, "main")
    contains(uncommitted_text, "Line-numbered uncommitted diff", "based prompt bakes a numbered uncommitted diff")
    contains(uncommitted_text, "+8:local f = 6", "uncommitted numbered diff numbers the appended line")
    vim.fn.delete(diff_repo, "rf")

    -- An oversized diff is skipped by name instead of being baked: the
    -- prompt keeps the range to inspect and carries no numbered lines.
    local huge_repo = vim.fn.tempname()
    vim.fn.mkdir(huge_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", huge_repo })
    vim.fn.writefile({ "one" }, huge_repo .. "/big.lua")
    run_git({ "git", "-C", huge_repo, "add", "." })
    run_git({
      "git",
      "-C",
      huge_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    local huge_lines = { "one" }
    for i = 2, 10002 do
      huge_lines[i] = "local x" .. i .. " = 1"
    end
    vim.fn.writefile(huge_lines, huge_repo .. "/big.lua")
    local huge_text = prompt_mod.build(huge_repo .. "/.debrief.json", huge_repo)
    contains(huge_text, "diff too large to bake", "oversized diff prompt names the skipped bake")
    eq(huge_text:find("+10000:", 1, true), nil, "oversized diff prompt bakes no numbered lines")
    vim.fn.delete(huge_repo, "rf")
  end

  -- Numbered-diff budget: shared evenly across files, so a large first
  -- file cannot spend the whole cap and starve later files of anchor
  -- context. Both files below bake 801 lines against a 1000-line cap:
  -- first-come order would cut z.lua at line 198 and keep a.lua line 600.
  do
    local fair_repo = vim.fn.tempname()
    vim.fn.mkdir(fair_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", fair_repo })
    for _, prefix in ipairs({ "a", "z" }) do
      vim.fn.writefile({ "local " .. prefix .. "1 = 1" }, fair_repo .. "/" .. prefix .. ".lua")
    end
    run_git({ "git", "-C", fair_repo, "add", "." })
    run_git({
      "git",
      "-C",
      fair_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    for _, prefix in ipairs({ "a", "z" }) do
      local lines = { "local " .. prefix .. "1 = 1" }
      for i = 2, 800 do
        lines[i] = "local " .. prefix .. i .. " = " .. i
      end
      vim.fn.writefile(lines, fair_repo .. "/" .. prefix .. ".lua")
    end

    local fair_text = prompt_mod.build(fair_repo .. "/.debrief.json", fair_repo)

    contains(fair_text, "+400:local z400 = 400", "numbered-diff budget keeps later-file lines")
    eq(
      fair_text:find("+600:local a600 = 600", 1, true),
      nil,
      "numbered-diff budget truncates the first file at its share"
    )
    contains(fair_text, "... diff truncated; inspect the rest yourself", "shared budget still names the overflow")
    vim.fn.delete(fair_repo, "rf")
  end

  -- Numbered-diff budget: request.diff_lines overrides the 1000 default
  -- for the prompt build; clearing setup restores the default. Both
  -- files below bake 201 lines, so a 300-line override shares 150 each.
  do
    local budget_repo = vim.fn.tempname()
    vim.fn.mkdir(budget_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", budget_repo })
    for _, prefix in ipairs({ "a", "z" }) do
      vim.fn.writefile({ "local " .. prefix .. "1 = 1" }, budget_repo .. "/" .. prefix .. ".lua")
    end
    run_git({ "git", "-C", budget_repo, "add", "." })
    run_git({
      "git",
      "-C",
      budget_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    for _, prefix in ipairs({ "a", "z" }) do
      local lines = { "local " .. prefix .. "1 = 1" }
      for i = 2, 200 do
        lines[i] = "local " .. prefix .. i .. " = " .. i
      end
      vim.fn.writefile(lines, budget_repo .. "/" .. prefix .. ".lua")
    end
    prompt_mod.setup({ diff_lines = 300 })
    local capped_text = prompt_mod.build(budget_repo .. "/.debrief.json", budget_repo)
    prompt_mod.setup({})
    local default_text = prompt_mod.build(budget_repo .. "/.debrief.json", budget_repo)

    contains(capped_text, "+120:local z120 = 120", "diff_lines override keeps later-file lines at its share")
    eq(
      capped_text:find("+180:local a180 = 180", 1, true),
      nil,
      "diff_lines override truncates the first file at its share"
    )
    contains(default_text, "+180:local a180 = 180", "cleared diff_lines restores the 1000 default")
    vim.fn.delete(budget_repo, "rf")
  end

  -- Untracked files: baked like tracked additions (git diff never shows
  -- them), sharing the numbered-diff budget; ignored and lockfile
  -- untracked files stay out.
  do
    local untracked_repo = vim.fn.tempname()
    vim.fn.mkdir(untracked_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", untracked_repo })
    vim.fn.writefile({ "ignored.log" }, untracked_repo .. "/.gitignore")
    vim.fn.writefile({ "local base = 1" }, untracked_repo .. "/base.lua")
    run_git({ "git", "-C", untracked_repo, "add", "." })
    run_git({
      "git",
      "-C",
      untracked_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    vim.fn.writefile({ "local fresh = 1", "local function made()", "end" }, untracked_repo .. "/new.lua")
    vim.fn.writefile({ "ignored sentinel" }, untracked_repo .. "/ignored.log")
    vim.fn.writefile({ "untracked lock sentinel" }, untracked_repo .. "/yarn.lock")

    local untracked_text = prompt_mod.build(untracked_repo .. "/.debrief.json", untracked_repo)

    contains(untracked_text, "+1:local fresh = 1", "untracked file is baked as additions")
    contains(untracked_text, "+2:local function made()", "untracked block starts are baked for anchors")
    eq(untracked_text:find("ignored sentinel", 1, true), nil, "ignored untracked file is not baked")
    eq(untracked_text:find("untracked lock sentinel", 1, true), nil, "untracked lockfile is not baked")
    vim.fn.delete(untracked_repo, "rf")
  end

  -- Untracked files in a based round bake in the uncommitted worktree
  -- section; tracked and untracked sections share one fair budget.
  do
    local function commit_all(repo, message)
      run_git({ "git", "-C", repo, "add", "." })
      run_git({
        "git",
        "-C",
        repo,
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        message,
      })
    end

    local based_ut_repo = vim.fn.tempname()
    vim.fn.mkdir(based_ut_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", based_ut_repo })
    vim.fn.writefile({ "local base = 1" }, based_ut_repo .. "/base.lua")
    commit_all(based_ut_repo, "initial")
    run_git({ "git", "-C", based_ut_repo, "checkout", "-qb", "feature" })
    vim.fn.writefile({ "local base = 1", "local extra = 2" }, based_ut_repo .. "/base.lua")
    commit_all(based_ut_repo, "tracked change")
    vim.fn.writefile({ "local fresh = 1" }, based_ut_repo .. "/new.lua")

    local based_ut_text = prompt_mod.build(based_ut_repo .. "/.debrief.json", based_ut_repo, "main")

    contains(based_ut_text, "Line-numbered uncommitted diff", "based prompt carries an uncommitted section")
    contains(based_ut_text, "+1:local fresh = 1", "based prompt bakes untracked files in the worktree section")
    vim.fn.delete(based_ut_repo, "rf")

    local shared_repo = vim.fn.tempname()
    vim.fn.mkdir(shared_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", shared_repo })
    vim.fn.writefile({ "local a1 = 1" }, shared_repo .. "/a.lua")
    commit_all(shared_repo, "initial")
    local tracked_lines = { "local a1 = 1" }
    local untracked_lines = {}
    for i = 1, 800 do
      tracked_lines[i + 1] = "local a" .. (i + 1) .. " = " .. (i + 1)
      untracked_lines[i] = "local u" .. i .. " = " .. i
    end
    vim.fn.writefile(tracked_lines, shared_repo .. "/a.lua")
    vim.fn.writefile(untracked_lines, shared_repo .. "/u.lua")

    local shared_text = prompt_mod.build(shared_repo .. "/.debrief.json", shared_repo)

    contains(shared_text, "+400:local a400 = 400", "tracked file keeps its share beside untracked")
    contains(shared_text, "+400:local u400 = 400", "untracked file keeps its share beside tracked")
    eq(shared_text:find("+600:local a600 = 600", 1, true), nil, "tracked file truncates at the shared budget")
    eq(shared_text:find("+600:local u600 = 600", 1, true), nil, "untracked file truncates at the shared budget")
    contains(shared_text, "... diff truncated; inspect the rest yourself", "shared overflow names the truncation")
    vim.fn.delete(shared_repo, "rf")
  end

  -- Untracked edges: symlinks (to a directory, and outside the repo) and
  -- non-ASCII names must not break or escape the bake; regular files
  -- beside them still bake.
  do
    local edge_repo = vim.fn.tempname()
    vim.fn.mkdir(edge_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", edge_repo })
    vim.fn.writefile({ "local base = 1" }, edge_repo .. "/base.lua")
    run_git({ "git", "-C", edge_repo, "add", "." })
    run_git({
      "git",
      "-C",
      edge_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    vim.fn.mkdir(edge_repo .. "/realdir", "p")
    vim.fn.writefile({ "linked dir sentinel" }, edge_repo .. "/realdir/inner.lua")
    local outside = vim.fn.tempname()
    vim.fn.writefile({ "outside sentinel" }, outside)
    vim.fn.writefile({ "local regular = 1" }, edge_repo .. "/regular.lua")
    vim.fn.writefile({ "local cafe = 1" }, edge_repo .. "/café.lua")
    local link_dir_ok, link_dir_res = pcall(vim.fn.symlink, edge_repo .. "/realdir", edge_repo .. "/dirlink")
    local link_file_ok, link_file_res = pcall(vim.fn.symlink, outside, edge_repo .. "/extlink.lua")

    local edge_text = prompt_mod.build(edge_repo .. "/.debrief.json", edge_repo)

    contains(edge_text, "+1:local regular = 1", "regular untracked file bakes beside edge cases")
    contains(edge_text, "+1:local cafe = 1", "non-ASCII untracked filename bakes")
    if link_dir_ok and link_dir_res == 0 then
      eq(edge_text:find("linked dir sentinel", 1, true), nil, "symlinked dir content is not baked")
    end
    if link_file_ok and link_file_res == 0 then
      eq(edge_text:find("outside sentinel", 1, true), nil, "symlink to an outside file is not baked")
    end
    vim.fn.delete(edge_repo, "rf")
    vim.fn.delete(outside)
  end

  -- Lockfiles: out of the baked diff (they neither spend the numbered
  -- cap nor trip the oversized skip) and out of the main changed-files
  -- lists, for worktree and based rounds; named in their own excluded
  -- section, exempt from the deleted/renamed step rules.
  do
    local function commit_all(repo, message)
      run_git({ "git", "-C", repo, "add", "." })
      run_git({
        "git",
        "-C",
        repo,
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        message,
      })
    end

    local lock_repo = vim.fn.tempname()
    vim.fn.mkdir(lock_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", lock_repo })
    vim.fn.writefile({ "local a = 1" }, lock_repo .. "/src.lua")
    vim.fn.writefile({ '"lockfileVersion": 3' }, lock_repo .. "/package-lock.json")
    vim.fn.mkdir(lock_repo .. "/sub", "p")
    vim.fn.writefile({ "nested lock" }, lock_repo .. "/sub/yarn.lock")
    commit_all(lock_repo, "initial")
    vim.fn.writefile({ "local a = 1", "local function compute()", "end" }, lock_repo .. "/src.lua")
    local lock_lines = { '"lockfileVersion": 3' }
    for i = 2, 10002 do
      lock_lines[i] = '"sentinel' .. i .. '": 1,'
    end
    vim.fn.writefile(lock_lines, lock_repo .. "/package-lock.json")
    vim.fn.writefile({ "nested lock changed sentinel" }, lock_repo .. "/sub/yarn.lock")
    local lock_text = prompt_mod.build(lock_repo .. "/.debrief.json", lock_repo)
    contains(lock_text, "+2:local function compute()", "lockfile churn does not crowd out the baked diff")
    eq(lock_text:find("sentinel10000", 1, true), nil, "baked diff carries no lockfile lines")
    eq(lock_text:find("diff too large to bake", 1, true), nil, "lockfile churn does not trip the oversized skip")
    contains(lock_text, "excluding lockfiles", "prompt tells the agent to exclude lockfiles from its own inspection")
    contains(
      lock_text,
      "exclude those exact paths from any git diff you run yourself",
      "prompt tells the agent to keep lockfiles out of its own diff runs"
    )
    contains(lock_text, "Lockfiles changed (excluded from the diff", "lockfiles get their own excluded section")
    local lock_heading_at = lock_text:find("Lockfiles changed (excluded from the diff", 1, true)
    local lock_name_at = lock_text:find("package-lock.json", 1, true)
    eq(
      lock_name_at ~= nil and lock_name_at > lock_heading_at,
      true,
      "root lockfile is named only under the excluded heading"
    )
    contains(
      lock_text:sub(assert(lock_heading_at)),
      "sub/yarn.lock",
      "nested lockfile is named in the excluded section"
    )
    contains(
      lock_text,
      "Lockfiles get no entry and are excluded from the diff above, even when deleted or renamed",
      "prompt exempts lockfiles from the deleted/renamed step rule"
    )
    contains(
      lock_text,
      "never skip a deleted or renamed non-lockfile file",
      "prompt scopes the never-skip rule to non-lockfiles"
    )

    -- The same exclusion holds for a committed round vs a base: the
    -- vs-base list splits lockfiles out and the committed numbered diff
    -- carries no lockfile lines.
    run_git({ "git", "-C", lock_repo, "checkout", "-qb", "feature" })
    commit_all(lock_repo, "round")
    local lock_based_text = prompt_mod.build(lock_repo .. "/.debrief.json", lock_repo, "main")
    contains(lock_based_text, "+2:local function compute()", "based prompt bakes the committed diff without lockfiles")
    eq(lock_based_text:find("sentinel10000", 1, true), nil, "based prompt bakes no committed lockfile lines")
    local vs_base_at = lock_based_text:find("Changed files vs main", 1, true)
    local based_lock_heading_at = lock_based_text:find("Lockfiles changed (excluded from the diff", vs_base_at, true)
    local based_lock_at = lock_based_text:find("package-lock.json", vs_base_at, true)
    eq(
      based_lock_at ~= nil and based_lock_heading_at ~= nil and based_lock_at > based_lock_heading_at,
      true,
      "committed lockfile is named only under the excluded heading after the vs-base list"
    )
    vim.fn.delete(lock_repo, "rf")

    -- Classification is by the new path: renaming a file onto a lockfile
    -- name counts as a lockfile (pinned behavior).
    local rename_lock_repo = vim.fn.tempname()
    vim.fn.mkdir(rename_lock_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", rename_lock_repo })
    vim.fn.writefile({ "notes" }, rename_lock_repo .. "/notes.txt")
    commit_all(rename_lock_repo, "initial")
    run_git({ "git", "-C", rename_lock_repo, "mv", "notes.txt", "yarn.lock" })
    local rename_lock_text = prompt_mod.build(rename_lock_repo .. "/.debrief.json", rename_lock_repo)
    local rename_heading_at = rename_lock_text:find("Lockfiles changed (excluded from the diff", 1, true)
    contains(
      rename_lock_text:sub(assert(rename_heading_at)),
      "notes.txt -> yarn.lock",
      "renaming onto a lockfile name counts as a lockfile"
    )
    eq(
      rename_lock_text:find("notes", 1, true) > rename_heading_at,
      true,
      "rename onto a lockfile name stays out of the main list"
    )
    vim.fn.delete(rename_lock_repo, "rf")
  end

  -- changed_paths: the uncapped union of the prompt's worktree-status and
  -- vs-base sets, reduced to new paths, lockfiles excluded.
  do
    local function commit_all(repo, message)
      run_git({ "git", "-C", repo, "add", "." })
      run_git({
        "git",
        "-C",
        repo,
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        message,
      })
    end

    local changed_repo = vim.fn.tempname()
    vim.fn.mkdir(changed_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", changed_repo })
    vim.fn.writefile({ "a" }, changed_repo .. "/a.lua")
    vim.fn.writefile({ "b" }, changed_repo .. "/b.lua")
    vim.fn.writefile({ "old" }, changed_repo .. "/old.lua")
    vim.fn.writefile({ "lock" }, changed_repo .. "/yarn.lock")
    commit_all(changed_repo, "initial")
    vim.fn.writefile({ "a changed" }, changed_repo .. "/a.lua")
    vim.fn.writefile({ "lock changed" }, changed_repo .. "/yarn.lock")
    vim.fn.writefile({ "fresh" }, changed_repo .. "/c.lua")
    vim.fn.delete(changed_repo .. "/b.lua")
    run_git({ "git", "-C", changed_repo, "mv", "old.lua", "new.lua" })

    local status_paths = table.concat(prompt_mod.changed_paths(changed_repo), ",")
    eq(
      status_paths,
      "a.lua,b.lua,c.lua,new.lua",
      "changed_paths lists worktree changes minus lockfiles, new rename path only"
    )
    eq(status_paths:find("yarn.lock", 1, true), nil, "changed_paths excludes lockfiles")
    eq(status_paths:find("old.lua", 1, true), nil, "changed_paths names a rename by its new path only")

    run_git({ "git", "-C", changed_repo, "checkout", "-qb", "feature" })
    commit_all(changed_repo, "round")
    vim.fn.writefile({ "a changed again" }, changed_repo .. "/a.lua")
    local union_paths = table.concat(prompt_mod.changed_paths(changed_repo, "main"), ",")
    eq(union_paths, "a.lua,b.lua,c.lua,new.lua", "changed_paths unions the committed base set with the worktree set")

    -- An option-shaped base (untrusted tour JSON can carry one) is
    -- ignored instead of reaching `git diff` as an option.
    local pwned = changed_repo .. "/pwned.txt"
    local guarded_paths = table.concat(prompt_mod.changed_paths(changed_repo, "--output=" .. pwned), ",")
    eq(guarded_paths, "a.lua", "changed_paths ignores an option-shaped base")
    eq(vim.fn.filereadable(pwned), 0, "option-shaped base writes no git output file")

    -- An unstaged rename reads as a delete plus an untracked add.
    eq(vim.fn.rename(changed_repo .. "/new.lua", changed_repo .. "/moved.lua"), 0, "unstaged rename fixture moves")
    local unstaged_paths = table.concat(prompt_mod.changed_paths(changed_repo), ",")
    eq(unstaged_paths, "a.lua,moved.lua,new.lua", "changed_paths lists both paths of an unstaged rename")
    vim.fn.delete(changed_repo, "rf")
  end
end
