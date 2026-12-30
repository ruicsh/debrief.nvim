local M = {}

local locate = require("debrief.locate")

---@class DebriefAlso
---@field file string annex path as written in the tour (relative to the tour root unless absolute)
---@field abs_path string absolute path the HUD jumps to
---@field anchor? string verbatim code snippet the line resolved from on load; nil when absent or junk
---@field anchor_hit? boolean whether `anchor` matched on load (locate.resolve); nil when no anchor was attempted
---@field line number first line to visit, >= 1 (resolved from `anchor` when one matches, else the hinted line)
---@field end_line? number last line of the changed block; nil for a single line
---@field kind? string annex role as written ("deleted" for a removed file, "renamed" for a moved one), nil when absent
---@field old_file? string for a moved annex entry, the path the file moved from; nil otherwise

---@class DebriefStep
---@field file string path as written in the tour (relative to the tour root unless absolute)
---@field abs_path string absolute path the HUD jumps to
---@field anchor? string verbatim code snippet the line resolved from on load; nil when absent or junk
---@field anchor_hit? boolean whether `anchor` matched on load (locate.resolve); nil when no anchor was attempted
---@field line number first line to visit, >= 1 (resolved from `anchor` when one matches, else the hinted line)
---@field end_line? number last line of the changed block; nil for a single line
---@field kind? string step role as written ("deleted" for a removed file, "renamed" for a moved one), nil when absent
---@field old_file? string for a moved step, the path the file moved from (drives the HUD M/arrow even when `kind` names another role); nil otherwise
---@field why string one sentence on what changed here and why it exists ("" when the agent omitted it)
---@field also DebriefAlso[] annex locations folded into this step (empty when absent); visited on request, never by step walks

---A tour: steps in the order the agent wants them read.
---@class DebriefTour
---@field title string
---@field summary? string
---@field steps DebriefStep[]
---@field path string absolute path of the tour JSON file
---@field root string directory step paths resolve against (the repository root for a stored tour)
---@field timestamp number epoch seconds the tour loaded at (viewer-stamped from git, never the file's copy)
---@field repo string repository root the tour describes (the resolution `root`)
---@field branch? string branch stamped at load; nil when detached
---@field head? string short HEAD stamped at load; nil outside a repository or before any commit
---@field base? string ref the round was diffed against, when the request named one
---@field validation? DebriefValidation local load-time checks set by parse; warn-only, never rejects a tour

---@class DebriefValidation
---@field anchor_hits integer locations whose anchor matched on load
---@field anchor_misses integer locations whose anchor was present but matched nothing
---@field blank_why integer steps whose why is blank
---@field duplicates integer locations repeating an earlier resolved (file, line)
---@field uncovered string[] changed non-lockfile paths no step or also entry references, sorted
---@field uncovered_count integer #uncovered

---@type string|nil nil keeps the per-(repository, branch) store path (see store_path)
local configured_path

-- vim.uv, vim.fs.joinpath and dot-resolving vim.fs.normalize arrived in
-- 0.10; 0.9 exposes the same libuv binding as vim.loop, has no joinpath,
-- and its normalize leaves "." and ".." components in place.
local uv = vim.uv or vim.loop

---@param ... string
---@return string
local function joinpath_fallback(...)
  local joined = table.concat({ ... }, "/")
  return (joined:gsub("//+", "/"))
end
local joinpath = vim.fs.joinpath or joinpath_fallback

local iswin = package.config:sub(1, 1) == "\\"

---Resolve "." and ".." components in a slash-separated path body.
---@param body string
---@param is_absolute boolean
---@return string
local function resolve_dots(body, is_absolute)
  local parts = {}
  for component in vim.gsplit(body, "/") do
    if component == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        table.remove(parts)
      elseif not is_absolute then
        table.insert(parts, component)
      end
    elseif component ~= "." and component ~= "" then
      table.insert(parts, component)
    end
  end
  return (is_absolute and "/" or "") .. table.concat(parts, "/")
end

---Split the anchor prefix (drive, UNC, or device path on Windows; a
---leading "//" elsewhere) from the body of a normalized path. 0.9's
---normalize already folded `\` and repeated slashes, so UNC and device
---prefixes are detected on the raw path and the same components dropped
---from the normalized body.
---@param raw string path as passed in, before 0.9 normalize folded it
---@param normalized string
---@return string prefix
---@return string body
---@return boolean is_absolute
local function split_prefix(raw, normalized)
  if not iswin then
    local double_slash = raw:sub(1, 2) == "//" and raw:sub(1, 3) ~= "///"
    -- An extra "/" ahead of resolve_dots' own leading slash makes "//".
    return double_slash and "/" or "", normalized, normalized:sub(1, 1) == "/"
  end
  local slash_raw = raw:gsub("\\", "/")
  local prefix = slash_raw:match("^//[?.]/[^/]+") or slash_raw:match("^//[^/]+/[^/]+")
  if prefix then
    local body = normalized
    local stripped = true
    for component in prefix:gmatch("[^/]+") do
      local head = "/" .. component
      if body:sub(1, #head) == head then
        body = body:sub(#head + 1)
      else
        stripped = false
      end
    end
    if stripped then
      return prefix, body, body:sub(1, 1) == "/"
    end
  end
  local drive = normalized:match("^%a:") or slash_raw:match("^%a:")
  if drive then
    local body = normalized:match("^%a:(.*)$") or normalized
    return drive, body, body:sub(1, 1) == "/"
  end
  return "", normalized, normalized:sub(1, 1) == "/"
end

---@param path string
---@return string
local function normalize_fallback(path)
  local normalized = vim.fs.normalize(path)
  if normalized == "" then
    return normalized
  end
  local prefix, body, is_absolute = split_prefix(path, normalized)
  local resolved = prefix .. resolve_dots(body, is_absolute)
  if resolved == "" then
    return "."
  end
  return resolved
end
local normalize = normalize_fallback
if vim.fn.has("nvim-0.10") == 1 then
  normalize = vim.fs.normalize
end

---@param path string
---@return boolean
local function is_abs(path)
  -- Not `vim.fs.isabs`: it rejects leading-slash paths on Windows, where a
  -- configured path or step starting with `/` or `\` is rooted, not
  -- repository-relative.
  local rooted = path:sub(1, 1) == "/" or path:sub(1, 1) == "\\"
  local drive = path:match("^%a:[/\\]") ~= nil
  local unc = path:sub(1, 2) == "\\\\"
  return rooted or drive or unc
end

---Expand a leading `~` (alone or before a separator) to the home directory;
---the rest of the path stays literal. Step and configured paths are written
---by agents, so `vim.fn.expand` would also expand `%`, `#`, wildcards and
---env syntax in what should be a plain path.
---@param path string
---@return string
local function expand_home(path)
  if path == "~" then
    return vim.fn.expand("~")
  end
  local sep = path:sub(2, 2)
  if path:sub(1, 1) == "~" and (sep == "/" or sep == "\\") then
    return vim.fn.expand("~") .. path:sub(2)
  end
  return path
end

---Record the tour file location option: absolute, or relative to the git root.
---Leaving it unset keeps the per-(repository, branch) store path.
---@param path? string
function M.setup(path)
  -- Non-string values are warned about in init.setup; keep the previous path.
  if type(path) == "string" then
    configured_path = path
  end
end

---@param args string[]
---@return string|nil
local function git_line(args)
  if vim.fn.executable("git") ~= 1 then
    return nil
  end
  local out = vim.fn.systemlist(args)
  if vim.v.shell_error ~= 0 or not out[1] or out[1] == "" then
    return nil
  end
  return out[1]
end

-- Successful lookups only: a repository's root and first commit never move,
-- so caching them is safe. Branch/HEAD are cached under a key made of the
-- `.git/HEAD` and ref-file stats below, so a checkout or commit in another
-- terminal invalidates instead of serving the old values forever.
---@type table<string, string|nil>
local root_cache = {}
---@type table<string, string|nil>
local id_cache = {}
---@type { root: string|nil, key: string|nil, branch: string|nil, head: string|nil }
local ref_cache = { root = nil, key = nil, branch = nil, head = nil }

---Stat fingerprint of `path`, or "" when it cannot be stated.
---@param path string
---@return string
local function stat_key(path)
  local stat = uv.fs_stat(path)
  if not stat then
    return ""
  end
  local mtime = stat.mtime or {}
  return table.concat(
    { tostring(stat.ino or ""), tostring(mtime.sec or ""), tostring(mtime.nsec or ""), tostring(stat.size or "") },
    ":"
  )
end

---First line of `path`, trimmed, or nil when unreadable or empty.
---@param path string
---@return string|nil
local function first_line(path)
  local handle = io.open(path, "r")
  if not handle then
    return nil
  end
  local line = handle:read("*l")
  handle:close()
  if not line or line == "" then
    return nil
  end
  return line
end

---Directory holding `root`'s HEAD file, following a `.git` file (worktrees
---link to `<main>/.git/worktrees/<name>`), or nil when `root` is no repo root.
---@param root string
---@return string|nil
local function git_dir_of(root)
  local dotgit = joinpath(root, ".git")
  local stat = uv.fs_stat(dotgit)
  if not stat then
    return nil
  end
  if stat.type == "directory" then
    return dotgit
  end
  local line = first_line(dotgit)
  local target = line and line:match("^gitdir:%s*(.+)$")
  if not target then
    return nil
  end
  if is_abs(target) then
    return target
  end
  return normalize(joinpath(root, target))
end

---Fingerprint of the state branch/HEAD answers depend on: HEAD file stat,
---plus the ref it names (in the common dir for worktrees) and packed-refs.
---Nil when no git dir can be located, in which case callers skip the cache.
---@param root string
---@return string|nil
local function ref_state_key(root)
  local git_dir = git_dir_of(root)
  if not git_dir then
    return nil
  end
  local head_path = joinpath(git_dir, "HEAD")
  local head = first_line(head_path)
  if not head then
    return nil
  end
  local common = git_dir
  local commondir = first_line(joinpath(git_dir, "commondir"))
  if commondir then
    common = normalize(joinpath(git_dir, commondir))
  end
  local parts = { stat_key(head_path), head }
  local ref = head:match("^ref:%s*(.+)$")
  if ref then
    table.insert(parts, stat_key(joinpath(common, ref)))
  end
  table.insert(parts, stat_key(joinpath(common, "packed-refs")))
  return table.concat(parts, "\31")
end

---Branch and short HEAD of `root` in one cache-aware lookup. Branch is
---symbolic-ref (not rev-parse --abbrev-ref) so an unborn branch of a
---commit-less repository names itself instead of failing like a detached
---HEAD does.
---@param root string
---@return string|nil branch
---@return string|nil head
local function ref_state(root)
  if vim.fn.executable("git") ~= 1 then
    return nil, nil
  end
  local key = ref_state_key(root)
  if key and ref_cache.root == root and ref_cache.key == key then
    return ref_cache.branch, ref_cache.head
  end
  local branch = git_line({ "git", "-C", root, "symbolic-ref", "--quiet", "--short", "HEAD" })
  local head = git_line({ "git", "-C", root, "rev-parse", "--short", "HEAD" })
  if key then
    ref_cache = { root = root, key = key, branch = branch, head = head }
  end
  return branch, head
end

---Git root at or above `dir`, or nil outside a repository or without git.
---@param dir string
---@return string|nil
function M.git_root(dir)
  if vim.fn.executable("git") ~= 1 then
    return nil
  end
  local cached = root_cache[dir]
  if cached then
    return cached
  end
  local root = git_line({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
  if root then
    root_cache[dir] = root
  end
  return root
end

---Branch `root` is on, or nil when detached or git cannot answer.
---@param root string
---@return string|nil
function M.branch_of(root)
  local branch = ref_state(root)
  return branch
end

---Short HEAD of `root`, or nil outside a repository (or before any commit).
---@param root string
---@return string|nil
function M.head_of(root)
  local _, head = ref_state(root)
  return head
end

---Identity surviving a clone or a move: the first commit of `root`. A
---repository with no commit yet falls back to its path until the first
---commit lands (the fallback is not cached), mirroring revoir.nvim's store
---keying.
---@param root string
---@return string
local function project_id(root)
  local cached = id_cache[root]
  if cached then
    return cached
  end
  local id = git_line({ "git", "-C", root, "rev-list", "--max-parents=0", "HEAD" })
  if id then
    id_cache[root] = id
  end
  return id or root
end

---Store filename hash: truncated sha256 of the identity key, so two
---repositories cannot collide into one store the way a short hash would.
---@param str string
---@return string
local function hash(str)
  local digest = vim.fn.sha256(str)
  return digest:sub(1, 16)
end

---State a tour loaded for `root` now names: when it loaded, which repository,
---branch, and short HEAD. The viewer stamps these onto a parsed tour at load;
---copies in the tour file are ignored, so an agent miscopying them cannot
---trip the stale check.
---@param root string
---@param base? string ref the round is diffed against, when resolved
---@return { timestamp: number, repo: string, branch: string|nil, head: string|nil, base: string|nil }
function M.meta(root, base)
  local branch, head = ref_state(root)
  return { timestamp = os.time(), repo = root, branch = branch, head = head, base = base }
end

---Why `t` no longer describes `t.root`, or nil when it still does. A tour
---names the branch and short HEAD stamped when it loaded; either moving
---since means its line numbers may point at different code. A dimension git
---cannot answer (detached HEAD, unborn branch, no git) is skipped, never
---guessed at.
---@param t DebriefTour
---@return string|nil
function M.stale_reason(t)
  if t.branch then
    local branch = M.branch_of(t.root)
    if branch and branch ~= t.branch then
      return string.format("branch changed (%s -> %s)", t.branch, branch)
    end
  end
  if t.head then
    local head = M.head_of(t.root)
    if head and head ~= t.head then
      return string.format("head changed (%s -> %s)", t.head, head)
    end
  end
  return nil
end

---Missing locations in `t`, so a load can say so up front instead of
---warning one jump at a time. A `deleted` step or annex entry names a file
---the round removed on purpose: absent is its expected state, never
---missing. A `renamed` step or entry names the new path in `file`, so it
---checks like any live location (missing when the new path is gone, never
---for the old one). `count` totals missing main steps and annex entries.
---@param t DebriefTour
---@return table<number, boolean> missing 1-based step indices whose main file is gone
---@return integer count missing locations (main steps plus also entries)
---@return table<number, table<number, boolean>> missing_also step index -> also index -> true
function M.missing_steps(t)
  local missing, count, missing_also = {}, 0, {}
  for i, step in ipairs(t.steps) do
    if step.kind ~= "deleted" and vim.fn.filereadable(step.abs_path) == 0 then
      missing[i] = true
      count = count + 1
    end
    for j, entry in ipairs(step.also or {}) do
      if entry.kind ~= "deleted" and vim.fn.filereadable(entry.abs_path) == 0 then
        if not missing_also[i] then
          missing_also[i] = {}
        end
        missing_also[i][j] = true
        count = count + 1
      end
    end
  end
  return missing, count, missing_also
end

---@param path string
---@param root string
---@return string|nil relative repository-relative form of `path`, or the normalized absolute path when it sits outside `root`
local function relative_to(path, root)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local expanded = normalize(expand_home(path))
  if not is_abs(expanded) then
    return expanded
  end
  local norm_root = normalize(root)
  local prefix = norm_root == "/" and "/" or norm_root .. "/"
  if expanded:sub(1, #prefix) == prefix then
    return expanded:sub(#prefix + 1)
  end
  return expanded
end

---Repository-relative paths `t` references, as a set: every step/`also`
---file (deleted entries name their removed file, a rename names both
---`old_file` and the new `file`), plus the tour file itself. Pure path
---work against `root` — the HUD layer subtracts this set from the
---changed-paths set (`debrief.prompt.changed_paths`), keeping this
---module free of both git and the prompt module that depends on it.
---@param t DebriefTour
---@param root string
---@return table<string, boolean> covered
function M.covered_paths(t, root)
  ---@type table<string, boolean>
  local covered = {}
  local function cover(path)
    local relative = relative_to(path, root)
    if relative then
      covered[relative] = true
    end
  end
  local function cover_location(loc)
    cover(loc.abs_path)
    cover(loc.file)
    cover(loc.old_file)
  end
  for _, step in ipairs(t.steps or {}) do
    cover_location(step)
    for _, entry in ipairs(step.also or {}) do
      cover_location(entry)
    end
  end
  cover(t.path)
  return covered
end

---Local validation counts for a resolved tour `t`. Warn-only: a tour that
---loads junk-tolerantly (blank `why`, unmatched anchors) loads here too —
---these counts only badge and warn, never reject. Pure (no git, no IO):
---anchor tallies read the per-location `anchor_hit` locate.resolve
---recorded; the duplicate tally counts each location whose resolved
---(file, line) repeats an earlier location's, main steps and `also`
---entries alike, in tour order. `uncovered` starts empty here; the HUD
---layer fills it from the repository's changed-paths set.
---@param t DebriefTour
---@return DebriefValidation
function M.validation(t)
  local anchor_hits, anchor_misses, blank_why, duplicates = 0, 0, 0, 0
  ---@type table<string, boolean>
  local seen = {}
  local function tally(loc)
    if loc.anchor_hit == true then
      anchor_hits = anchor_hits + 1
    elseif loc.anchor_hit == false then
      anchor_misses = anchor_misses + 1
    end
    local key = (loc.abs_path or loc.file or "") .. "\31" .. tostring(loc.line)
    if seen[key] then
      duplicates = duplicates + 1
    else
      seen[key] = true
    end
  end
  for _, step in ipairs(t.steps or {}) do
    if type(step.why) ~= "string" or step.why:match("%S") == nil then
      blank_why = blank_why + 1
    end
    tally(step)
    for _, entry in ipairs(step.also or {}) do
      tally(entry)
    end
  end
  return {
    anchor_hits = anchor_hits,
    anchor_misses = anchor_misses,
    blank_why = blank_why,
    duplicates = duplicates,
    uncovered = {},
    uncovered_count = 0,
  }
end

---Badge fragments for a validation table, in fixed order (uncovered,
---anchor misses, blank why, duplicates), shared by the HUD title and the
---load warning so counts and pluralization never diverge. Empty when
---every count is zero. The uncovered fragment is first when present.
---@param v DebriefValidation
---@return string[]
function M.validation_fragments(v)
  local fragments = {}
  if v.uncovered_count > 0 then
    fragments[#fragments + 1] = string.format("%d uncovered", v.uncovered_count)
  end
  if v.anchor_misses > 0 then
    fragments[#fragments + 1] = string.format("%d anchor miss%s", v.anchor_misses, v.anchor_misses == 1 and "" or "es")
  end
  if v.blank_why > 0 then
    fragments[#fragments + 1] = string.format("%d blank why", v.blank_why)
  end
  if v.duplicates > 0 then
    fragments[#fragments + 1] = string.format("%d duplicate%s", v.duplicates, v.duplicates == 1 and "" or "s")
  end
  return fragments
end

---Per-(repository, branch) tour file under the data dir, mirroring
---revoir.nvim's store: `<hash>-<branch>.json`, so tours written on different
---branches never overwrite or squash into each other the way a single
---repo-root file would. A detached HEAD keys to `detached-<short head>`
---instead of sharing one file across unrelated detached states; a plain
---directory with no branch or HEAD keys to a bare `detached`.
---@param root string repository root (or the working directory outside a repo)
---@return string
function M.store_path(root)
  local branch = M.branch_of(root)
  local head = M.head_of(root)
  local segment = branch or (head and ("detached-" .. head) or "detached")
  local safe = segment:gsub("[^%w%-_]", "_")
  local identity = project_id(root)
  local digest = hash(identity)
  local filename = string.format("%s-%s.json", digest, safe)
  local dir = vim.fn.stdpath("data") .. "/debrief"
  return normalize(joinpath(dir, filename))
end

---Absolute path of the tour file for the repository at `cwd` (default: the
---current directory). An explicit path option hangs off the git root when
---there is one, so the tour is found whichever subdirectory Neovim runs
---from; with no option the per-(repository, branch) store path applies.
---@param cwd? string
---@return string
function M.default_path(cwd)
  if configured_path then
    -- The user's own config: expand leading `~` and $ENV vars, nothing else.
    local expanded = expand_home(configured_path):gsub("%$([%w_]+)", function(name)
      return os.getenv(name) or ("$" .. name)
    end)
    if is_abs(expanded) then
      return normalize(expanded)
    end
    local root = M.git_root(cwd or vim.fn.getcwd()) or cwd or vim.fn.getcwd()
    return normalize(joinpath(root, expanded))
  end
  local dir = cwd or vim.fn.getcwd()
  local root = M.git_root(dir) or dir
  return M.store_path(root)
end

---A stored meta string, or nil when absent or not text. Meta is advisory
---(it names the state the lines refer to), so junk drops instead of
---failing a load the steps themselves are fine.
---@param value any
---@return string|nil
local function opt_string(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

---A line number from the tour: must be a JSON number. Anything else is an
---error naming the step, and a value below 1 clamps to the top of the file.
---@param value any
---@param at string step label for the error message
---@return number|nil line
---@return string|nil err
local function line_of(value, at)
  if value == nil then
    return nil
  end
  if type(value) ~= "number" then
    return nil, string.format("%s: line %q is not a number", at, tostring(value))
  end
  return math.max(1, math.floor(value))
end

---Step role from `kind`: a non-blank string is returned trimmed and
---lowercased; anything else is nil.
---@param raw table
---@return string|nil
local function kind_of(raw)
  local value = raw.kind
  if type(value) ~= "string" then
    return nil
  end
  local kind = value:lower():gsub("^%s+", ""):gsub("%s+$", "")
  if kind == "" then
    return nil
  end
  return kind
end

---Previous path of a renamed step (`old_file`), or nil when absent, blank,
---not text, or the same as `file`: junk drops instead of failing a load the
---step itself is fine.
---@param raw table
---@param file string
---@return string|nil
local function old_file_of(raw, file)
  local value = raw.old_file
  if type(value) ~= "string" then
    return nil
  end
  local old_file = value:gsub("^%s+", ""):gsub("%s+$", "")
  if old_file == "" or old_file == file then
    return nil
  end
  return old_file
end

---Anchor snippet of a raw location (`anchor`), trimmed of outer whitespace,
---or nil when absent, blank, or not text: junk drops instead of failing a
---load the hinted lines themselves are fine.
---@param raw table
---@return string|nil
local function anchor_of(raw)
  local value = raw.anchor
  if type(value) ~= "string" then
    return nil
  end
  local anchor = value:gsub("^%s+", ""):gsub("%s+$", "")
  if anchor == "" then
    return nil
  end
  return anchor
end

---Resolve one raw location (a step's main file, or an `also` entry) whose
---`file` the caller already validated: clamped lines, normalized kind and
---old_file, path resolved against `root`.
---@param raw table
---@param file string
---@param at string location label for errors
---@param root string
---@return table|nil location fields shared by steps and also entries
---@return string|nil err
local function location_of(raw, file, at, root)
  local line, err = line_of(raw.line, at)
  if err then
    return nil, err
  end
  local end_line, err2 = line_of(raw.end_line, at)
  if err2 then
    return nil, err2
  end
  line = line or 1
  if end_line and end_line < line then
    end_line = line
  end
  local anchor = anchor_of(raw)
  local kind = kind_of(raw)
  local old_file = old_file_of(raw, file)
  local expanded = expand_home(file)
  local abs_path = is_abs(expanded) and expanded or joinpath(root, expanded)
  return {
    file = file,
    abs_path = normalize(abs_path),
    anchor = anchor,
    line = line,
    end_line = end_line,
    kind = kind,
    old_file = old_file,
  }
end

---Annex locations folded into one step (`also` list), validated like main
---locations but without their own `why`: the step's why speaks for the
---group.
---@param raw table step table carrying the optional `also` field
---@param at string step label for errors
---@param root string
---@return DebriefAlso[]|nil
---@return string|nil err
local function parse_also(raw, at, root)
  local raw_also = raw.also
  if raw_also == nil then
    return {}
  end
  if type(raw_also) ~= "table" or (raw_also[1] == nil and next(raw_also) ~= nil) then
    return nil, at .. ": also is not a list"
  end
  local entries = {}
  for j, entry_raw in ipairs(raw_also) do
    local entry_at = string.format("%s also %d", at, j)
    if type(entry_raw) ~= "table" then
      return nil, entry_at .. ": not an object"
    end
    local file = entry_raw.file
    if type(file) ~= "string" or file == "" then
      return nil, entry_at .. ": missing file"
    end
    local entry, err = location_of(entry_raw, file, entry_at, root)
    if err then
      return nil, err
    end
    entries[#entries + 1] = entry
  end
  return entries
end

---Validate one raw step and resolve its path against `root`.
---@param raw any
---@param i number
---@param root string
---@return DebriefStep|nil
---@return string|nil err
local function parse_step(raw, i, root)
  local at = string.format("step %d", i)
  if type(raw) ~= "table" then
    return nil, at .. ": not an object"
  end
  local file = raw.file
  if type(file) ~= "string" or file == "" then
    return nil, at .. ": missing file"
  end
  -- A missing or junk why must not reject the whole tour: one step
  -- without one (copilot omitted it on step 14 of a 50-file round) left
  -- every step undisplayed. A non-blank string `why` wins; anything else
  -- loads "".
  local why = ""
  if type(raw.why) == "string" and raw.why:gsub("%s+", "") ~= "" then
    why = raw.why
  end
  local step, err = location_of(raw, file, at, root)
  if err then
    return nil, err
  end
  step = assert(step)
  local also, also_err = parse_also(raw, at, root)
  if also_err then
    return nil, also_err
  end
  step.why = why
  step.also = also
  return step
end

---Parse decoded tour JSON into a validated tour. Accepts only the
---documented object (`{ title, summary, steps }`). Step paths resolve
---against `root`, which `read` takes from the stored `repo` (or an explicit
---root) so a stored tour carries repository-relative paths even though the
---file lives in the data dir. `timestamp`/`repo`/`branch`/`head` are stamped
---from git at load (file copies ignored); `base` is kept from the file,
---since the viewer cannot derive the ref a round was diffed against.
---@param data any decoded JSON
---@param root string
---@param path string absolute tour file path
---@return DebriefTour|nil
---@return string|nil err
function M.parse(data, root, path)
  local raw_steps, title, summary, base
  if type(data) == "table" and data.steps ~= nil then
    raw_steps, title, summary = data.steps, data.title, data.summary
    base = opt_string(data.base)
  else
    return nil, "debrief has no steps"
  end
  if type(raw_steps) ~= "table" or #raw_steps == 0 then
    return nil, "debrief has no steps"
  end
  local steps = {}
  for i, raw in ipairs(raw_steps) do
    local step, err = parse_step(raw, i, root)
    if err then
      return nil, err
    end
    steps[#steps + 1] = step
  end
  -- Anchors and the Treesitter snap resolve here, on load (via `read` or a
  -- direct parse): a matched anchor replaces its drifted hinted lines, then
  -- a block declaration whose guessed end is absent or wildly off snaps
  -- whole. Unmatched hints pass through unchanged.
  locate.resolve(steps)
  if type(title) ~= "string" or title == "" then
    title = "Debrief"
  end
  if type(summary) ~= "string" or summary == "" then
    summary = nil
  end
  local stamped = M.meta(root, base)
  local timestamp, repo, branch, head = stamped.timestamp, stamped.repo, stamped.branch, stamped.head
  ---@type DebriefTour
  local parsed = {
    title = title,
    summary = summary,
    steps = steps,
    path = path,
    root = root,
    timestamp = timestamp,
    repo = repo,
    branch = branch,
    head = head,
    base = base,
  }
  -- Local validation counts (anchor hits/misses, blank why, duplicate
  -- resolved locations, uncovered changed files) ride along for the HUD
  -- badges; they warn only and never reject a tour parse accepted.
  parsed.validation = M.validation(parsed)
  return parsed
end

---Escape stray backslashes inside JSON strings (an invalid escape such as
---`\a` in a Windows path or `\d` in a quoted regex anchor): valid escapes
---pass through, any other `\x` becomes `\\x`. Only tried after strict
---decoding fails, so sound JSON never takes this path. Known limits: a
---stray backslash before a legal escape letter (`C:\bin`) still decodes as
---the control character, and a trailing `\"` reads as an escaped quote.
---@param content string
---@return string
local function escape_stray_backslashes(content)
  local valid = '"\\/bfnrtu'
  local out = {}
  local in_string = false
  local i = 1
  while i <= #content do
    ---@type string
    local ch = content:sub(i, i)
    if in_string and ch == "\\" then
      local next_ch = content:sub(i + 1, i + 1)
      if next_ch ~= "" and valid:find(next_ch, 1, true) then
        table.insert(out, "\\" .. next_ch)
        i = i + 2
      else
        table.insert(out, "\\\\")
        i = i + 1
      end
    elseif ch == '"' then
      in_string = not in_string
      table.insert(out, ch)
      i = i + 1
    else
      table.insert(out, ch)
      i = i + 1
    end
  end
  return table.concat(out)
end

---Read and parse the tour at `path`. Step paths resolve against `root` when
---given, else the tour's stored `repo` (older tours carry one), else the git
---root at the working directory for a tour in the debrief store, else the
---tour file's directory. A missing or malformed file returns an error
---naming the path, never a partial tour.
---@param path string
---@param root? string directory step paths resolve against
---@return DebriefTour|nil
---@return string|nil err
function M.read(path, root)
  local abs_path = normalize(vim.fn.fnamemodify(path, ":p"))
  local handle = io.open(abs_path, "r")
  if not handle then
    return nil, string.format("no debrief at %s (ask the agent to write one with :Debrief request)", abs_path)
  end
  local content = handle:read("*a")
  handle:close()
  local text = content or ""
  -- Windows writers often prefix a UTF-8 BOM, which json_decode rejects.
  if text:sub(1, 3) == "\239\187\191" then
    text = text:sub(4)
  end
  local ok, data = pcall(vim.fn.json_decode, text)
  if not ok then
    local repaired = escape_stray_backslashes(text)
    local repaired_ok, repaired_data = pcall(vim.fn.json_decode, repaired)
    data, ok = repaired_data, repaired_ok
  end
  if not ok then
    return nil, string.format("debrief at %s is not valid JSON: %s", abs_path, tostring(data))
  end
  local base = root
  if not base and type(data) == "table" then
    base = opt_string(data.repo)
  end
  if not base then
    -- A tour in the debrief store lives outside the repository it
    -- describes, so its steps resolve against the working directory's
    -- git root; every other tour keeps resolving against its own
    -- directory. Configured-path tours get their root from the caller
    -- (`init.store_root`), not from here.
    local tour_dir = vim.fn.fnamemodify(abs_path, ":h")
    local store_dir = normalize(joinpath(vim.fn.stdpath("data"), "debrief"))
    if tour_dir == store_dir then
      base = M.git_root(vim.fn.getcwd())
    end
    if not base then
      base = tour_dir
    end
  end
  local resolved = normalize(vim.fn.fnamemodify(base, ":p"))
  return M.parse(data, resolved, abs_path)
end

return M
