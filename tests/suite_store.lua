-- Store suite: default store path, branch/head stamping, stale check, configured path.
local tour_mod = require("debrief.tour")

return function(H)
  local eq, contains = H.eq, H.contains
  local run_git = H.run_git
  -- store path (no path option set yet): one file per (repository, branch)
  -- in the data dir, revoir-style: <hash>-<sanitized branch>.json, detached
  -- keyed to the commit, and meta naming repo/branch/head/timestamp.
  local store_repo = vim.fn.tempname()
  vim.fn.mkdir(store_repo, "p")
  run_git({ "git", "init", "-q", "-b", "feat/test", store_repo })
  local store_root = assert(tour_mod.git_root(store_repo))
  local feat_path = tour_mod.default_path(store_repo)
  local data_prefix = vim.fn.stdpath("data") .. "/debrief/"
  eq(feat_path:sub(1, #data_prefix), data_prefix, "store tour lives in the data dir")
  eq(feat_path:sub(-#"feat_test.json"), "feat_test.json", "store tour sanitizes the branch name")
  run_git({ "git", "-C", store_root, "symbolic-ref", "HEAD", "refs/heads/other" })
  local other_path = tour_mod.default_path(store_repo)
  eq(other_path:sub(-#"-other.json"), "-other.json", "store tour follows the branch")
  eq(other_path ~= feat_path, true, "different branches get different tour files")
  run_git({
    "git",
    "-C",
    store_root,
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
  local short_head = assert(tour_mod.head_of(store_root))
  -- Parse stamps branch/head from git at load, so a tour loaded earlier is
  -- simulated by overwriting the stamped fields afterwards.
  local function stamped_tour(branch, head)
    local stamped = assert(tour_mod.parse({
      steps = { { file = "a.lua", line = 1, why = "Stamped step." } },
    }, store_root, store_root .. "/t.json"))
    stamped.branch = branch
    stamped.head = head
    return stamped
  end
  local live_branch = assert(tour_mod.branch_of(store_root))
  eq(
    tour_mod.stale_reason(stamped_tour(live_branch, short_head)),
    nil,
    "stale check passes a tour naming this branch and head"
  )
  contains(
    tour_mod.stale_reason(stamped_tour(live_branch, "0000000")) or "",
    "head changed",
    "stale check names a moved head"
  )
  contains(
    tour_mod.stale_reason(stamped_tour("other-branch", short_head)) or "",
    "branch changed",
    "stale check names a changed branch"
  )
  run_git({ "git", "-C", store_root, "checkout", "-q", "--detach", "HEAD" })
  local detached_path = tour_mod.default_path(store_repo)
  local detached_suffix = "-detached-" .. short_head .. ".json"
  eq(detached_path:sub(-#detached_suffix), detached_suffix, "detached HEAD keys the store to the commit")
  eq(tour_mod.branch_of(store_root), nil, "detached HEAD has no branch")
  local store_meta = tour_mod.meta(store_root)
  eq(store_meta.repo, store_root, "meta names the repo")
  eq(store_meta.head, short_head, "meta names the short HEAD")
  eq(store_meta.branch, nil, "meta has no branch when detached")
  eq(type(store_meta.timestamp), "number", "meta carries a timestamp")
  do
    -- default load reads only the store path: a root `.debrief.json` is
    -- not a fallback, so the missing store file is reported by its path.
    vim.fn.writefile({
      vim.fn.json_encode({ title = "Legacy", steps = { { file = "a.lua", line = 1, why = "Legacy step." } } }),
    }, store_root .. "/.debrief.json")
    eq(vim.fn.filereadable(detached_path), 0, "store tour absent beside a legacy root tour")
    local prev_cwd = vim.fn.getcwd()
    local load_warnings = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(load_warnings, msg)
    end
    vim.fn.chdir(store_repo)
    local loaded = require("debrief").load()
    vim.fn.chdir(prev_cwd)
    vim.notify = orig_notify
    eq(loaded, false, "default load ignores a legacy root tour")
    contains(table.concat(load_warnings, "\n"), detached_path, "default load reports the store path missing")
  end
  vim.fn.delete(store_repo, "rf")
  local plain_dir = vim.fn.tempname()
  vim.fn.mkdir(plain_dir, "p")
  eq(
    tour_mod.default_path(plain_dir):sub(-#"-detached.json"),
    "-detached.json",
    "no-git store falls back to a detached segment"
  )
  vim.fn.delete(plain_dir, "rf")

  -- configured path: non-normalized absolute and ~ paths stay absolute.
  tour_mod.setup("/abs/../debrief.json")
  eq(tour_mod.default_path(), "/debrief.json", "default_path keeps non-normalized absolute path")
  tour_mod.setup("~/debrief.json")
  eq(tour_mod.default_path(), vim.fs.normalize(vim.fn.expand("~")) .. "/debrief.json", "default_path expands ~")
  tour_mod.setup(".debrief.json")
end
