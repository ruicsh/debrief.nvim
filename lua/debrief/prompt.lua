local M = {}

local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled
local agent_mod = require("debrief.agent")
local tour_mod = require("debrief.tour")

---@class DebriefRequestOpts
---@field base? string ref the round is diffed against (explicit request arg
---  wins, then this, then the upstream); nil with none resolvable

---@type DebriefRequestOpts
local opts = {}

---@param o? DebriefRequestOpts
function M.setup(o)
  opts = o or {}
end

---Whether `v` is shaped like a git ref usable as a diff base: ref
---characters only, no leading `-` (option injection into the git argv),
---no `..` (range syntax, and invalid in refnames anyway). Resolution
---additionally verifies the ref names a commit in the repository.
---@param v any
---@return boolean
function M.is_valid_base_shape(v)
  return type(v) == "string"
    and v ~= ""
    and v:sub(1, 1) ~= "-"
    and v:find("%.%.") == nil
    and v:match("^[%w%./_@~^%-{}]+$") ~= nil
end

---`git -C root` argv output lines, or nil on any failure (no git, not a
---repository, bad ref). Output is data for the prompt, never shell input.
---@param root string
---@param args string[]
---@return string[]|nil
local function git_lines(root, args)
  if vim.fn.executable("git") ~= 1 then
    return nil
  end
  local argv = { "git", "-C", root }
  vim.list_extend(argv, args)
  local out = vim.fn.systemlist(argv)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return out
end

---Lines capped at 50, with the overflow named, so a huge refactor does not
---make the prompt itself huge.
---@param out string[]
---@return string[]
local function cap_lines(out)
  local lines = {}
  for i, text_line in ipairs(out) do
    if i > 50 then
      table.insert(lines, string.format("... and %d more", #out - 50))
      break
    end
    table.insert(lines, text_line)
  end
  return lines
end

---Changed files in `root`, one `git status --porcelain` line each, capped.
---`--find-renames` keeps a staged rename paired (`R  old -> new`) even
---under a `diff.renames=false` config, where it would read as a separate
---delete plus add. Empty outside a repository or on a clean tree; the
---agent still runs its own git commands.
---@param root string
---@return string[]
local function changed_files(root)
  local out = git_lines(root, { "status", "--porcelain", "--find-renames" })
  return out and cap_lines(out) or {}
end

---Files changed vs `base` (`git diff --name-status --find-renames
---base...HEAD`), capped; this is what names a committed round, where
---status alone is clean. `--name-status` (not `--name-only`) plus explicit
---rename detection keeps both paths of a rename (`R100 old new`) instead
---of a bare new name — or, with renames off, an unrelated-looking add and
---delete.
---@param root string
---@param base string
---@return string[]
local function changed_vs_base(root, base)
  local out = git_lines(root, { "diff", "--name-status", "--find-renames", base .. "...HEAD" })
  return out and cap_lines(out) or {}
end

---Whether `ref` is shaped like a ref and names a commit in `root`.
---@param root string
---@param ref any
---@return boolean
local function verify_ref(root, ref)
  if not M.is_valid_base_shape(ref) then
    return false
  end
  return git_lines(root, { "rev-parse", "--verify", "--quiet", ref .. "^{commit}" }) ~= nil
end

---Effective diff base for a request in `root`: the explicit arg, else the
---configured `request.base`, else the upstream ref; nil when none resolves
---(an explicit but unverifiable base drops to nil rather than failing the
---whole request — the prompt still tells the agent to inspect status/diff).
---@param root string
---@param explicit? string
---@return string|nil
function M.resolve_base(root, explicit)
  local base = explicit or opts.base
  if base ~= nil then
    if verify_ref(root, base) then
      return base
    end
    return nil
  end
  local out = git_lines(root, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" })
  local upstream = out and out[1]
  if upstream and upstream ~= "" and verify_ref(root, upstream) then
    return upstream
  end
  return nil
end

---The prompt that asks the agent for a tour at `path`: where to write it, the
---JSON shape, and the ordering and accuracy rules that make it a walkthrough
---instead of another alphabetical diff listing. The changed-file list is
---baked in when git can name it, so the agent starts from the right set.
---@param path string absolute tour file path
---@param root string repository root the tour steps are relative to
---@param base? string explicit diff base (wins over the configured one)
---@return string
function M.build(path, root, base)
  local base_ref = M.resolve_base(root, base)
  local meta = tour_mod.meta(root, base_ref)
  local inspect_line = "Inspect the changes yourself (the full git diff --find-renames HEAD hunks for the files listed below "
    .. "plus any untracked files), then read only targeted snippets around changed hunks and claimed lines. "
    .. "Do not read whole changed files. Then write this JSON:"
  if base_ref then
    inspect_line = "Inspect the changes yourself (the full git diff --find-renames "
      .. base_ref
      .. "...HEAD hunks, plus any uncommitted changes), then read only targeted snippets around changed hunks and claimed lines. "
      .. "Do not read whole changed files. Then write this JSON:"
  end
  local meta_rule = "- Copy the meta fields (timestamp, repo, branch, head"
    .. (base_ref and ", base" or "")
    .. ") into the tour exactly as shown above; they name the state the line numbers refer to."
  local lines = {
    "A coding round just finished. Write a guided walkthrough tour of it to "
      .. path
      .. " so a human can read the changes in logical order.",
    "",
    inspect_line,
    "",
    "{",
    '  "timestamp": ' .. vim.fn.json_encode(meta.timestamp) .. ",",
    '  "repo": ' .. vim.fn.json_encode(meta.repo) .. ",",
    '  "branch": ' .. vim.fn.json_encode(meta.branch) .. ",",
    '  "head": ' .. vim.fn.json_encode(meta.head) .. ",",
    '  "base": ' .. vim.fn.json_encode(meta.base) .. ",",
    '  "title": "short name for this round",',
    '  "summary": "one or two sentences on the whole round",',
    '  "steps": [',
    '    { "file": "path/relative/to/the/repository/root", "kind": "core", "line": 42, "end_line": 57, "why": "one sentence: what changed here and why", "also": [{ "file": "path/to/a/related/file", "line": 1, "end_line": 2 }] }',
    "  ]",
    "}",
    "",
    "Rules:",
    meta_rule,
    "- Step file paths resolve relative to the repository root ("
      .. root
      .. "); write them relative to that root, not the tour file's directory.",
    "- Order steps as a reader should meet them: entry point first, then the core logic, then supporting changes, then tests. Not alphabetical, not diff order.",
    "- One waypoint per logical change, not per file, function, or hunk. Aim for 15 steps or fewer; exceed that only for genuinely independent changes. Merge nearby or related hunks in a file into one step at the main hunk (mention the rest in why); add a second waypoint in the same file only for an unrelated change in a distant region.",
    "- Every line/end_line must point at the current code. Read only targeted snippets around the diff hunks and claimed lines; never read whole changed files; never copy line numbers from a diff hunk header unchecked.",
    "- Work fast: batch independent git/read calls into single parallel blocks (one block of reads, not one file per turn), run the full diff once, and don't re-run the git status/--name-status listings already given below.",
    "- why is one sentence on the reason for the change, not a restatement of the code.",
    "- Cover every behavior-meaningful change. Fold mechanical companions into the step they support as also entries (each with its own verified file/line/end_line) and name the folded group in its why: tests for one behavior are also entries of the behavior's step, docs/config for one change likewise, and pure formatting, generated files, and lockfiles get no entry unless they change behavior. also entries are annex stops the reader visits on request; the step's file is where the walk lands. Deleted and renamed files always get their own step. No waypoints for unchanged code.",
    '- kind labels the step role ("entry", "core", "support", "test", "config", "docs"); for a file you deleted use "kind": "deleted" with its old path instead of skipping it.',
    '- for a renamed file use one step with "kind": "renamed", the new path in "file" and the old path in "old_file", lines pointing at the new file (no separate deleted step for the old path); an unstaged plain mv shows as a deletion plus an untracked file, so match those by content when they are the same file.',
    "- Write only the JSON to the file, then reply with a one-line summary of the round.",
  }
  local changed = changed_files(root)
  if #changed > 0 then
    table.insert(lines, "")
    table.insert(lines, "Changed files right now (git status --porcelain --find-renames):")
    vim.list_extend(lines, changed)
  end
  if base_ref then
    local vs_base = changed_vs_base(root, base_ref)
    if #vs_base > 0 then
      table.insert(lines, "")
      table.insert(
        lines,
        "Changed files vs " .. base_ref .. " (git diff --name-status --find-renames " .. base_ref .. "...HEAD):"
      )
      vim.list_extend(lines, vs_base)
    end
  end
  if debug_enabled() then
    debug_log(
      string.format("prompt built: path=%s root=%s base=%s changed_files=%d", path, root, tostring(base_ref), #changed)
    )
  end
  return table.concat(lines, "\n")
end

---Configured tour path and current repository root.
---@return string path
---@return string root
function M.context()
  local root = tour_mod.git_root(vim.fn.getcwd()) or vim.fn.getcwd()
  local path = tour_mod.default_path()
  -- A stored tour lives outside the repo; make its directory before the
  -- agent is told to write there, since not every writer creates parents.
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  return path, root
end

---Ask an agent for a tour at `path` (from `M.context`, computed once by the
---caller): build the prompt for `root` and deliver it (failures still
---report). Watching for the file the agent writes is the caller's job
---(`on_requested` fires on delivery; its third argument, `completed`,
---marks a delivery that already ran to completion and wrote the file).
---@param path string absolute tour file path
---@param root string repository root the tour steps are relative to
---@param on_requested fun(path: string, root: string, completed: boolean)
---@param on_failed? fun(err: string)
---@param base? string explicit diff base for this request
function M.request(path, root, on_requested, on_failed, base)
  local text = M.build(path, root, base)
  agent_mod.deliver(text, function(ok, err, completed)
    if not ok then
      -- A cancel is the user taking the request back, not a failure.
      if err ~= "cancelled" then
        notify("Failed to send debrief request: " .. tostring(err or "sink reported failure"), vim.log.levels.ERROR)
      end
      if on_failed then
        on_failed(err or "sink reported failure")
      end
      return
    end
    on_requested(path, root, completed == true)
  end, root, path)
end

return M
