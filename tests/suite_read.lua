-- Read suite: tour file loading, stored-repo resolution, BOM/stray-backslash decode.
local tour_mod = require("debrief.tour")

return function(H)
  local eq, contains = H.eq, H.contains
  -- Own fixture dir (the HUD suite's tour dir is its scenario state).
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "x" }, dir .. "/a.ts")
  -- read: a missing file errors by path instead of loading an empty tour.
  local missing, missing_err = tour_mod.read(dir .. "/nope.json")
  eq(missing, nil, "read missing rejected")
  contains(missing_err, "nope.json", "read missing names the path")

  -- read: a stored tour resolves steps against its stored repo, not the
  -- store directory the file lives in; an explicit root wins over both.
  local store_dir = vim.fn.tempname()
  vim.fn.mkdir(store_dir, "p")
  vim.fn.writefile({
    vim.fn.json_encode({
      repo = dir,
      timestamp = 1730000000,
      branch = "main",
      head = "abc1234",
      steps = { { file = "a.ts", line = 1, why = "Stored tour." } },
    }),
  }, store_dir .. "/tour.json")
  local stored = assert(tour_mod.read(store_dir .. "/tour.json"))
  eq(stored.root, dir, "read resolves against the stored repo")
  local stored_step = assert(stored.steps[1])
  eq(stored_step.abs_path, dir .. "/a.ts", "stored tour step resolves into the repo")
  eq(stored.branch, "main", "read keeps the stored branch")
  local _, stored_missing = tour_mod.missing_steps(stored)
  eq(stored_missing, 0, "missing check passes step files that exist")
  local overridden = assert(tour_mod.read(store_dir .. "/tour.json", dir .. "-elsewhere"))
  local overridden_step = assert(overridden.steps[1])
  eq(overridden_step.abs_path, dir .. "-elsewhere/a.ts", "explicit read root wins over the stored repo")

  -- read: a UTF-8 BOM (Windows writers) is stripped before decoding, and
  -- stray single backslashes in strings (Windows paths, regex anchors)
  -- are escaped on a retry instead of rejecting the whole tour.
  do
    vim.fn.writefile({
      "\239\187\191" .. vim.fn.json_encode({ steps = { { file = "a.ts", line = 1, why = "BOM tour." } } }),
    }, store_dir .. "/bom.json")
    local bom_tour = assert(tour_mod.read(store_dir .. "/bom.json", dir))
    eq(assert(bom_tour.steps[1]).why, "BOM tour.", "read strips a UTF-8 BOM")
    vim.fn.writefile({
      '{"steps":[{"file":"a.ts","line":1,"why":"see src\\app and \\d+ flags"}]}',
    }, store_dir .. "/stray.json")
    local stray_tour = assert(tour_mod.read(store_dir .. "/stray.json", dir))
    local stray_why = assert(stray_tour.steps[1]).why
    contains(stray_why, "src\\app", "read escapes a stray backslash in a Windows path")
    contains(stray_why, "\\d+", "read escapes a stray backslash in a regex anchor")
  end
  vim.fn.delete(store_dir, "rf")
  vim.fn.delete(dir, "rf")
end
