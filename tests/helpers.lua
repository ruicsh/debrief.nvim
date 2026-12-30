-- Shared harness for the suites in this directory: check counting,
-- the dummy clipboard provider, and fixtures/suite loading. Each suite
-- is a function taking this table; the runner (test_debrief.lua) owns
-- the order and the exit code.
local H = { checks = 0 }

-- vim.uv arrived in 0.10; 0.9 exposes the same libuv binding as vim.loop.
H.uv = vim.uv or vim.loop

-- Captured at load (the runner starts at the repo root): suites may
-- chdir into fixture repositories, so suite files must not resolve
-- against the current directory.
local suite_root = vim.fn.getcwd()

function H.eq(actual, expected, msg)
  H.checks = H.checks + 1
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", msg, vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

function H.contains(haystack, needle, msg)
  H.checks = H.checks + 1
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error(string.format("%s: %q not found in %s", msg, needle, vim.inspect(haystack)), 2)
  end
end

-- Dummy clipboard provider (tee/cat verbs, POSIX only) for the suite:
-- headless CI may have no xclip/wl-copy/pbcopy, and provider detection
-- caches on first use, so this must land before any setreg("+") below
-- (the runner calls it before running any suite).
function H.setup_clipboard()
  H.clip_capture_path = vim.fn.tempname()
  if vim.fn.has("win32") == 0 then
    vim.fn.writefile({}, H.clip_capture_path)
    vim.g.clipboard = {
      name = "debrief-test",
      copy = { ["+"] = "tee " .. H.clip_capture_path, ["*"] = "tee " .. H.clip_capture_path },
      paste = { ["+"] = "cat " .. H.clip_capture_path, ["*"] = "cat " .. H.clip_capture_path },
    }
  end
end

-- Bare 0.9 sets no Normal colours, which cursor.define() needs for its
-- foreground fallback (DebriefCurrent is background-only); give Normal
-- explicit colours so the HUD cursor recolour path runs on every
-- supported version.
function H.ensure_normal_colors()
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  if normal.fg == nil or normal.bg == nil then
    vim.api.nvim_set_hl(0, "Normal", { fg = 0xFFFFFF, bg = 0x000000 })
  end
end

---Run a git fixture command, asserting it succeeded.
---@param args string[]
function H.run_git(args)
  vim.fn.system(args)
  H.eq(vim.v.shell_error, 0, "git fixture command succeeds")
end

---Load a suite module (tests/<name>.lua, returning a function).
---@param name string
function H.suite(name)
  local suite = dofile(suite_root .. "/tests/" .. name .. ".lua")
  return suite
end

---Extmarks in the debrief.line namespace of the current buffer, with details.
function H.line_marks()
  local ns_id = vim.api.nvim_get_namespaces()["debrief.line"]
  local all = vim.api.nvim_buf_get_extmarks(0, ns_id, 0, -1, { details = true })
  local highlights = {}
  for _, mark in ipairs(all) do
    if mark[4].line_hl_group then
      table.insert(highlights, mark)
    end
  end
  return highlights
end

---Tours shared by the parse and render suites: the canonical tour (with
---its parse err), the bare two-step tour, and the deleted-step tour.
---@return table
function H.sample_tours()
  local tour_mod = require("debrief.tour")
  local root = "/repo"
  local parsed, err = tour_mod.parse({
    title = "Auth refactor",
    summary = "Session handling moved",
    steps = {
      { file = "src/api.ts", line = 10, end_line = 20, why = "Entry point validates the session." },
      { file = "src/auth.ts", line = 3, why = "Core session logic lives here." },
    },
  }, root, root .. "/.debrief.json")
  local bare = assert(tour_mod.parse({
    steps = {
      { file = "a.lua", line = 7, why = "First step." },
      { file = "b.lua", line = 9, end_line = 4, why = "End before start clamps." },
    },
  }, root, root .. "/.debrief.json"))
  local deleted_tour = assert(tour_mod.parse({
    steps = {
      { file = "gone.ts", line = 1, why = "Removed.", kind = "deleted" },
      { file = "alsogone.ts", line = 1, why = "Also removed.", status = "removed" },
    },
  }, root, root .. "/.debrief.json"))
  return { bare = bare, deleted_tour = deleted_tour, err = err, parsed = parsed, root = root }
end

return H
