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
  contains(text, "read an untracked file only as far as needed to quote its anchors", "prompt limits untracked reads")
  contains(text, "15 steps or fewer", "prompt gives a soft step target")
  contains(text, "Fold mechanical companions", "prompt folds tests/docs/config into supporting steps")
  contains(text, '"also"', "prompt schema carries also annex entries")
  contains(text, '"anchor"', "prompt schema carries anchor")
  contains(text, "1-3 sentences on the overall change", "prompt schema asks for a 1-3 sentence summary")
  contains(
    text,
    '"anchor": "exact single line of code starting the block"',
    "prompt schema carries a single-line anchor"
  )
  contains(text, "verbatim, trimmed single line", "prompt asks for a verbatim trimmed anchor")
  contains(text, "approximate line and end_line values", "prompt takes approximate lines from the diff")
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
  contains(text, '"timestamp":', "prompt schema carries timestamp")
  contains(text, '"repo": "/repo"', "prompt stamps the repo")
  contains(text, '"branch": null', "prompt renders a missing branch as null")
  contains(text, '"head": null', "prompt renders a missing head as null")
  contains(text, "parallel blocks", "prompt batches independent tool calls")
  contains(text, "don't re-run", "prompt skips git listings already baked in")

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
      "except lockfiles, which get none even when deleted or renamed",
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
end
