local M = {}

local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled
local agent_mod = require("debrief.agent")
local tour_mod = require("debrief.tour")

local uv = vim.uv or vim.loop

---@class DebriefRequestOpts
---@field base? string ref the round is diffed against (explicit request arg
---  wins, then this, then the upstream); nil with none resolvable
---@field diff_lines? number numbered-diff lines baked per prompt section,
---  fair-shared across files; nil = the default budget
---@field sink? fun(text: string, done: fun(ok?: boolean, err?: string, completed?: boolean)): boolean|nil receives
---  the prompt instead of a direct agent (consumed by debrief.agent)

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

---`git -C root` argv output split on the NUL separator (`-z` paths), or
---nil on any failure. Plain newline output C-quotes non-ASCII and
---control-character paths, which then open nothing; NUL separation
---keeps names verbatim. `system()` delivers NUL bytes as `\1`, so the
---split is on that.
---@param root string
---@param args string[]
---@return string[]|nil
local function git_z_lines(root, args)
  if vim.fn.executable("git") ~= 1 then
    return nil
  end
  local argv = { "git", "-C", root }
  vim.list_extend(argv, args)
  local out = vim.fn.system(argv)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return vim.split(out, "\1", { plain = true, trimempty = true })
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

---Lockfile basenames kept out of the baked diff: a dependency bump churns
---thousands of generated lines that eat the numbered-diff cap and the
---10,000-change bake budget while offering no line worth anchoring. They
---stay named in their own prompt section, so a bump remains visible
---without the agent being asked to analyze them.
local LOCKFILE_NAMES = {
  "Cargo.lock",
  "Gemfile.lock",
  "Pipfile.lock",
  "bun.lock",
  "bun.lockb",
  "composer.lock",
  "flake.lock",
  "go.sum",
  "mix.lock",
  "npm-shrinkwrap.json",
  "package-lock.json",
  "pdm.lock",
  "pnpm-lock.yaml",
  "poetry.lock",
  "pubspec.lock",
  "uv.lock",
  "yarn.lock",
}

---@type table<string, boolean>
local lockfile_names = {}
for _, name in ipairs(LOCKFILE_NAMES) do
  lockfile_names[name] = true
end

---Git pathspec excludes for every lockfile basename, at the repository
---root and at any depth (a bare `**/name` misses root-level files).
---@type string[]
local lockfile_excludes = {}
for _, name in ipairs(LOCKFILE_NAMES) do
  table.insert(lockfile_excludes, ":(exclude)" .. name)
  table.insert(lockfile_excludes, ":(exclude)**/" .. name)
end

---Whether `path`'s basename is a lockfile name.
---@param path string
---@return boolean
local function is_lockfile(path)
  return lockfile_names[path:match("[^/]+$") or ""] == true
end

---The path one changed-files line names: the last tab field for
---`--name-status` (`R100 old new`), else the text after the two status
---columns for porcelain (`XY path`, `XY old -> new`, new path wins).
---Surrounding quotes go, so a quoted lockfile path still matches.
---@param line string
---@return string
local function changed_line_path(line)
  local path = line
  if line:find("\t", 1, true) then
    path = line:match("[^\t]+$") or line
  elseif #line > 3 then
    path = line:sub(4)
    path = path:match("^.* %-> (.+)$") or path
  end
  return (path:gsub('^"', ""):gsub('"$', ""))
end

---Split changed-file lines into lockfile lines and the rest (uncapped):
---lockfiles get their own prompt section instead of spending main-list
---slots. Classification is by the new path: renaming a file onto a
---lockfile name makes it a lockfile here.
---@param out string[]|nil
---@return string[] main
---@return string[] lockfiles
local function split_lockfile_lines(out)
  local main, lockfiles = {}, {}
  for _, line in ipairs(out or {}) do
    if is_lockfile(changed_line_path(line)) then
      table.insert(lockfiles, line)
    else
      table.insert(main, line)
    end
  end
  return main, lockfiles
end

---Append one changed-files section (main list, then its lockfiles under
---their own excluded heading) to `lines`.
---@param lines string[]
---@param heading string
---@param main string[]
---@param lockfiles string[]
local function append_changed_files(lines, heading, main, lockfiles)
  if #main > 0 then
    table.insert(lines, "")
    table.insert(lines, heading)
    vim.list_extend(lines, main)
  end
  if #lockfiles > 0 then
    table.insert(lines, "")
    table.insert(
      lines,
      "Lockfiles changed (excluded from the diff; do not inspect them, exclude these paths from any diff you run yourself, and give them no step):"
    )
    vim.list_extend(lines, lockfiles)
  end
end

---Worktree changed lines in `root` (uncapped, lockfiles split out):
---`--find-renames` keeps a staged rename paired (`R  old -> new`) even
---under a `diff.renames=false` config, where it would read as a separate
---delete plus add.
---@param root string
---@return string[] main
---@return string[] lockfiles
local function status_changed_lines(root)
  local out = git_lines(root, { "status", "--porcelain", "--find-renames" })
  return split_lockfile_lines(out)
end

---Changed lines vs `base` (uncapped, lockfiles split out):
---`--name-status` (not `--name-only`) plus explicit rename detection
---keeps both paths of a rename (`R100 old new`) instead of a bare new
---name — or, with renames off, an unrelated-looking add and delete.
---@param root string
---@param base string
---@return string[] main
---@return string[] lockfiles
local function base_changed_lines(root, base)
  local out =
    git_lines(root, { "diff", "--name-status", "--find-renames", "--no-color", "--no-ext-diff", base .. "...HEAD" })
  return split_lockfile_lines(out)
end

---Changed files in `root`, one `git status --porcelain` line each, capped,
---lockfiles split into their own list (`split_lockfile_lines`). Empty
---outside a repository or on a clean tree; the agent still runs its own
---git commands.
---@param root string
---@return string[] main
---@return string[] lockfiles
local function changed_files(root)
  local main, lockfiles = status_changed_lines(root)
  return cap_lines(main), cap_lines(lockfiles)
end

---Files changed vs `base` (`git diff --name-status --find-renames
---base...HEAD`), capped, lockfiles split likewise; this is what names a
---committed round, where status alone is clean.
---@param root string
---@param base string
---@return string[] main
---@return string[] lockfiles
local function changed_vs_base(root, base)
  local main, lockfiles = base_changed_lines(root, base)
  return cap_lines(main), cap_lines(lockfiles)
end

---Changed non-lockfile paths in `root` (uncapped, sorted, de-duplicated):
---the union of the worktree status set above and, when `base` is given,
---the committed `base...HEAD` set, each reduced to its new path.
---The HUD subtracts the paths a tour references from this set locally.
---Empty outside a repository or on a clean tree. A `base` that fails
---`is_valid_base_shape` is ignored (status set only): tour JSON is
---untrusted input, and a leading `-` would reach `git diff` as an option.
---@param root string
---@param base? string
---@return string[]
function M.changed_paths(root, base)
  ---@type table<string, boolean>
  local seen = {}
  local paths = {}
  local function add(lines)
    for _, line in ipairs(lines) do
      local path = changed_line_path(line)
      if path ~= "" and not seen[path] then
        seen[path] = true
        paths[#paths + 1] = path
      end
    end
  end
  local status_main = status_changed_lines(root)
  add(status_main)
  if base and M.is_valid_base_shape(base) then
    local base_main = base_changed_lines(root, base)
    add(base_main)
  end
  table.sort(paths)
  return paths
end

---Old/new start lines of one unified-diff hunk header (`@@ -a[,n] +b[,m] @@`):
---tokens are scanned for the `-`/`+` numbered ones (no pattern needed for
---the optional counts) until the second `@@`, where the trailing context
---text begins — a `-- comment` there must not overwrite the starts.
---@param header string
---@return number|nil old_start
---@return number|nil new_start
local function hunk_starts(header)
  local old_start, new_start
  local markers = 0
  for token in header:gmatch("%S+") do
    if token == "@@" then
      markers = markers + 1
      if markers == 2 then
        break
      end
    elseif token:sub(1, 1) == "-" then
      old_start = tonumber(token:match("^-(%d+)"))
    elseif token:sub(1, 1) == "+" then
      new_start = tonumber(token:match("^%+(%d+)"))
    end
  end
  return old_start, new_start
end

---Numbered-diff lines to bake into the prompt is capped so a huge round
---does not make the prompt itself huge; the budget is shared evenly
---across files (water-filled: unused share redistributes), so one large
---file cannot starve later files of anchor context. Untracked files join
---the same budget on worktree diffs. The truncation marker names the
---range to inspect for the rest.
local NUMBERED_DIFF_CAP = 1000

---Changed-line budget for baking a diff at all: past this many
---insertions+deletions the diff is skipped by name (its range is still in
---the changed-file lists and the inspect line) instead of materializing a
---potentially unbounded `git diff` capture just to keep a capped prefix
---of it.
local NUMBERED_DIFF_MAX_CHANGES = 10000

---Untracked-bake bounds: buffered untracked content is capped in
---sections and in lines (a multiple of the line budget), so a tree full
---of unignored untracked files cannot make prompt building open and
---buffer unboundedly. Files past a bound are omitted and the truncation
---marker names the overflow. Baked lines are also capped in characters:
---anchors quote line starts, so a long minified line keeps its start.
local MAX_UNTRACKED_SECTIONS = 256
local UNTRACKED_BUFFER_FACTOR = 8
local MAX_BAKED_LINE_CHARS = 512

---Effective numbered-diff budget: the configured `request.diff_lines`
---floored to a whole line, else the default above. A non-positive or
---non-number value (a setup that bypassed validate) falls back to it.
---@return integer
local function diff_cap()
  local configured = math.floor(tonumber(opts.diff_lines) or 0)
  if configured < 1 or configured ~= configured then
    return NUMBERED_DIFF_CAP
  end
  return configured
end

---Per-section takes sharing `budget` evenly, water-filled: each round
---every unfinished section takes an equal share of what remains, and a
---section that finishes returns its unused share to the next round.
---@param counts integer[]
---@param budget integer
---@return integer[]
local function even_takes(counts, budget)
  local takes = {}
  local active = {}
  for i, count in ipairs(counts) do
    takes[i] = 0
    if count > 0 then
      active[#active + 1] = i
    end
  end
  local remaining = budget
  while remaining > 0 and #active > 0 do
    local share = math.floor(remaining / #active)
    if share < 1 then
      share = 1
    end
    local next_active = {}
    for _, i in ipairs(active) do
      if remaining == 0 then
        next_active[#next_active + 1] = i
      else
        local add = math.min(share, counts[i] - takes[i])
        takes[i] = takes[i] + add
        remaining = remaining - add
        if takes[i] < counts[i] then
          next_active[#next_active + 1] = i
        end
      end
    end
    active = next_active
  end
  return takes
end

---One untracked file's baked section (`diff --git` header plus `+N:`
---lines), or nil when binary, unreadable, empty, or the read fails.
---Reading stops at `budget` lines, which no take can exceed, and baked
---lines are capped in characters.
---@param abs_path string
---@param path string
---@param budget integer
---@return string[]|nil
local function untracked_section(abs_path, path, budget)
  local handle = io.open(abs_path, "r")
  if not handle then
    return nil
  end
  local section = { string.format("diff --git a/%s b/%s", path, path) }
  local binary = false
  local lineno = 0
  local ok = pcall(function()
    while true do
      local line = handle:read("l")
      if not line then
        break
      end
      lineno = lineno + 1
      if line:find("%z") then
        binary = true
        break
      end
      local text = line:sub(1, MAX_BAKED_LINE_CHARS)
      section[#section + 1] = string.format("+%d:%s", lineno, text)
      if lineno >= budget then
        break
      end
    end
  end)
  handle:close()
  if not ok or binary or #section <= 1 then
    return nil
  end
  return section
end

---Sections for untracked files in `root`, shaped like tracked diff
---sections so the shared budget covers them too: `git diff` never shows
---untracked content, and a round that creates files would otherwise bake
---none of it. Ignored files stay out (`--exclude-standard`), as do
---lockfiles, binaries, and anything that is not a plain file at its
---listed path. Symlinks are never followed: the resolved path must
---equal the listed path under the resolved root, so nothing outside the
---repo, or behind a linked directory, is baked. Volume is bounded by
---MAX_UNTRACKED_SECTIONS and the buffered-lines factor; omitted files
---come back flagged for the truncation marker.
---@param root string
---@return string[][] sections
---@return boolean omitted
local function untracked_sections(root)
  local budget = diff_cap()
  local paths = git_z_lines(root, { "ls-files", "--others", "--exclude-standard", "--full-name", "-z" }) or {}
  local real_root = uv.fs_realpath(root) or root
  local slash_root = real_root:gsub("\\", "/")
  local sections = {}
  local omitted = false
  local buffered = 0
  for _, path in ipairs(paths) do
    if not is_lockfile(path) then
      if #sections >= MAX_UNTRACKED_SECTIONS or buffered >= budget * UNTRACKED_BUFFER_FACTOR then
        omitted = true
      else
        local abs_path = root .. "/" .. path
        local stat = uv.fs_lstat(abs_path)
        local real = uv.fs_realpath(abs_path)
        local resolved = real and real:gsub("\\", "/") or nil
        if stat and stat.type == "file" and resolved == slash_root .. "/" .. path then
          local section = untracked_section(abs_path, path, budget)
          if section then
            buffered = buffered + #section
            sections[#sections + 1] = section
          end
        end
      end
    end
  end
  return sections, omitted
end

---`git diff` output for `args` in `root`, rewritten with the new file's own
---line numbers applied per line (`+N:` added, ` N:` context, `-N:` deleted
---at its old number) and the `@@` headers dropped: the agent copies numbers
---instead of doing hunk-offset math, which is where off-by-N drift starts.
---File headers (`diff --git` lines) stay so hunks keep their file; other
---metadata (`index`, `---`, `+++`, mode lines) drops. Lockfiles are kept
---out by pathspec, so they neither spend the cap below nor count toward
---the oversized-skip budget. The NUMBERED_DIFF_CAP budget is shared
---evenly across files (`even_takes`), with the overflow named.
---Untracked sections join the same budget when `include_untracked`
---(worktree diffs only; a committed range cannot contain them). Empty
---when git cannot answer or the diff is empty.
---@param root string
---@param args string[] full `git diff` argv (without `git -C root`, without a pathspec), carrying `--no-color`/`--no-ext-diff` so parsing never sees ANSI codes or an external diff driver; the lockfile excludes are appended after `--`
---@param range_text string diff command text named in the truncation/skip markers
---@param range_ref string diff range (`HEAD`, `base...HEAD`) the `--shortstat` precheck measures
---@param include_untracked boolean bake untracked files into the budget (worktree diffs)
---@return string[]
local function numbered_diff_lines(root, args, range_text, range_ref, include_untracked)
  -- Size precheck on the one-line `--shortstat` summary: an oversized diff
  -- returns just its skip marker, so the full capture below stays bounded
  -- by NUMBERED_DIFF_MAX_CHANGES changed lines however huge the round is.
  local stat_args = { "diff", "--shortstat", range_ref, "--" }
  vim.list_extend(stat_args, lockfile_excludes)
  local stat_lines = git_lines(root, stat_args)
  if stat_lines then
    local stat_text = table.concat(stat_lines, " ")
    local insertions = tonumber(stat_text:match("(%d+) insertion")) or 0
    local deletions = tonumber(stat_text:match("(%d+) deletion")) or 0
    if insertions + deletions > NUMBERED_DIFF_MAX_CHANGES then
      return {
        string.format("... diff too large to bake; inspect it yourself (%s)", range_text),
      }
    end
  end
  local diff_args = {}
  vim.list_extend(diff_args, args)
  table.insert(diff_args, "--")
  vim.list_extend(diff_args, lockfile_excludes)
  local raw = git_lines(root, diff_args)
  if not raw then
    return {}
  end
  local sections = {}
  ---@type string[]|nil
  local section
  local old_lineno, new_lineno
  for _, diff_line in ipairs(raw) do
    if diff_line:match("^diff %-%-git ") then
      section = { diff_line }
      sections[#sections + 1] = section
      old_lineno, new_lineno = nil, nil
    elseif section ~= nil and diff_line:sub(1, 3) == "@@ " then
      old_lineno, new_lineno = hunk_starts(diff_line)
    elseif section ~= nil and new_lineno ~= nil and old_lineno ~= nil then
      local first = diff_line:sub(1, 1)
      if first == "+" then
        section[#section + 1] = string.format("+%d:%s", new_lineno, diff_line:sub(2))
        new_lineno = new_lineno + 1
      elseif first == "-" then
        section[#section + 1] = string.format("-%d:%s", old_lineno, diff_line:sub(2))
        old_lineno = old_lineno + 1
      elseif first == " " then
        section[#section + 1] = string.format(" %d:%s", new_lineno, diff_line:sub(2))
        new_lineno = new_lineno + 1
        old_lineno = old_lineno + 1
      elseif first == "\\" then
        section[#section + 1] = diff_line
      end
    end
  end
  local omitted = false
  if include_untracked then
    local extra, extra_omitted = untracked_sections(root)
    vim.list_extend(sections, extra)
    omitted = extra_omitted
  end
  local counts = {}
  for i, file_lines in ipairs(sections) do
    counts[i] = #file_lines
  end
  local budget = diff_cap()
  local takes = even_takes(counts, budget)
  local lines = {}
  local truncated = omitted
  for i, section_lines in ipairs(sections) do
    for j = 1, takes[i] do
      lines[#lines + 1] = section_lines[j]
    end
    if takes[i] < #section_lines then
      truncated = true
    end
  end
  if truncated then
    table.insert(lines, string.format("... diff truncated; inspect the rest yourself (%s)", range_text))
  end
  return lines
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
  local inspect_line = "Inspect the changes yourself (the full git diff --find-renames HEAD hunks for the files listed below, excluding lockfiles, "
    .. "plus any untracked files; lockfiles are listed separately below, get no steps, and must not be inspected — exclude those exact paths from any git diff you run yourself; untracked files are baked below when they fit the budget; read one only past the truncation point). "
    .. "Do not read whole changed files just to count lines. Then write this JSON:"
  if base_ref then
    inspect_line = "Inspect the changes yourself (the full git diff --find-renames "
      .. base_ref
      .. "...HEAD hunks, plus any uncommitted changes, excluding lockfiles; lockfiles are listed separately below, get no steps, and must not be inspected — exclude those exact paths from any git diff you run yourself; untracked files are baked below when they fit the budget; read one only past the truncation point). "
      .. "Do not read whole changed files just to count lines. Then write this JSON:"
  end
  local meta_rule = '- Copy the "base" field exactly as shown; do not write timestamp/repo/branch/head'
    .. " — the viewer stamps them from git when the tour loads."
  local lines = {
    "A coding round just finished. Write a guided walkthrough tour of it to "
      .. path
      .. " so a human can read the changes in logical order.",
    "",
    inspect_line,
    "",
    "{",
    '  "base": ' .. vim.fn.json_encode(base_ref) .. ",",
    '  "title": "Short title",',
    '  "summary": "1-3 sentences on the overall change.",',
    '  "steps": [',
    "    {",
    '      "file": "path/to/file",',
    '      "kind": "core",',
    '      "anchor": "exact line(s) of code starting the block",',
    '      "line": 42,',
    '      "end_line": 57,',
    '      "why": "One sentence explaining why this change exists.",',
    '      "also": [',
    '        { "file": "path/to/test", "anchor": "exact line", "line": 10, "end_line": 25 }',
    "      ]",
    "    }",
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
    "- For every non-deleted step and also entry, set anchor to a verbatim, trimmed line of code from the start of the target block, visible right in the baked diff output (strip the diff marker and leading indentation). When that line is generic on its own (`}`, `return`, `end`, `)`, `});`), use two consecutive lines instead — the generic line plus the next line — in the one anchor string.",
    "- Use the diff hunk header (@@ -a,b +c,d @@) — or the numbers already applied in the line-numbered diff below — for an approximate line hint, and include end_line only when the block end is visible in the diff. Omit end_line when unsure instead of guessing: the viewer snaps a declaration's end from Treesitter on load, and a missing end_line otherwise highlights just the anchor line(s). Do not run extra file reads just to count or verify line numbers; the viewer resolves anchor dynamically on load.",
    '- For a deleted file, omit anchor and line/end_line and set "kind": "deleted" with its old path.',
    "- Work fast: batch independent git/read calls into single parallel blocks (one block of reads, not one file per turn), run the full diff once, and don't re-run the git status/--name-status listings already given below.",
    "- why is one sentence on the reason for the change, not a restatement of the code.",
    "- Cover every behavior-meaningful change.",
    "- Fold mechanical companions into the step they support as also entries (each with its own anchor and hinted file/line; end_line only when its end is visible).",
    "- Name the folded group in that step's why: tests for one behavior are also entries of the behavior's step, and docs/config for one change likewise.",
    "- Pure formatting and generated files get no entry unless they change behavior.",
    "- Deleted and renamed non-lockfile files always get their own step.",
    "- Lockfiles get no entry and are excluded from the diff above, even when deleted or renamed.",
    "- Mention a dependency bump in the summary only when its manifest (package.json, go.mod, Cargo.toml) changed.",
    "- also entries are annex stops the reader visits on request; the step's file is where the walk lands.",
    "- No waypoints for unchanged code.",
    '- kind labels the step role ("entry", "core", "support", "test", "config", "docs"); include old_file only for a renamed file, and never skip a deleted or renamed non-lockfile file.',
    '- for a renamed file use one step with "kind": "renamed", the new path in "file" and the old path in "old_file", lines pointing at the new file (no separate deleted step for the old path); an unstaged plain mv shows as a deletion plus an untracked file, so match those by content when they are the same file.',
    "Example steps (shape only; do not copy their paths, anchors, or lines):",
    '  { "file": "src/main.lua", "kind": "entry", "anchor": "local function main()", "line": 1, "end_line": 5, "why": "Starts the report workflow so each release gets one summary.", "also": [] },',
    '  { "file": "src/report.lua", "kind": "core", "anchor": "local function build_report()", "line": 10, "end_line": 40, "why": "Centralizes report assembly so all callers share one format; its tests are folded in as also entries.", "also": [{ "file": "tests/test_report.lua", "anchor": "test_build_report_works", "line": 1, "end_line": 20 }] }',
    "- Before writing, silently re-check the draft against the rules and the baked diff above; make no new reads or tool calls for the check. Confirm every step has a why, steps follow the reader order above, each folded test/docs/config companion is an also entry named in its step's why, and every deleted or renamed non-lockfile has its own step.",
    "- Write only the JSON to the file, then reply with a one-line summary of the round.",
  }
  local changed, changed_lockfiles = changed_files(root)
  append_changed_files(
    lines,
    "Changed files right now (git status --porcelain --find-renames):",
    changed,
    changed_lockfiles
  )
  if base_ref then
    local vs_base, vs_base_lockfiles = changed_vs_base(root, base_ref)
    append_changed_files(
      lines,
      "Changed files vs " .. base_ref .. " (git diff --name-status --find-renames " .. base_ref .. "...HEAD):",
      vs_base,
      vs_base_lockfiles
    )
  end
  -- Line-numbered diff context, when git can produce it: the same ranges
  -- the inspect line names (worktree vs HEAD, or committed base...HEAD plus
  -- any uncommitted worktree diff), with numbers already applied so the
  -- agent never counts offsets from @@ headers. Each heading names the tree
  -- its numbers refer to — HEAD-tree numbers are stale once uncommitted
  -- edits land above them, worktree numbers are the files on disk.
  local numbered_diffs = {}
  if base_ref then
    local committed_ref = base_ref .. "...HEAD"
    local committed_range = "git diff --find-renames -U3 " .. committed_ref
    numbered_diffs[#numbered_diffs + 1] = {
      heading = "Line-numbered diff "
        .. committed_ref
        .. " (HEAD-tree numbers already applied; '+' added, '-' deleted at old numbers; lockfiles excluded):",
      lines = numbered_diff_lines(
        root,
        { "diff", "--find-renames", "--no-color", "--no-ext-diff", "-U3", committed_ref },
        committed_range,
        committed_ref,
        false
      ),
    }
    local worktree_range = "git diff --find-renames -U3 HEAD"
    local worktree_lines = numbered_diff_lines(
      root,
      { "diff", "--find-renames", "--no-color", "--no-ext-diff", "-U3", "HEAD" },
      worktree_range,
      "HEAD",
      true
    )
    if #worktree_lines > 0 then
      numbered_diffs[#numbered_diffs + 1] = {
        heading = "Line-numbered uncommitted diff vs HEAD (worktree numbers already applied; '+' added, '-' deleted at old numbers; lockfiles excluded):",
        lines = worktree_lines,
      }
    end
  else
    local worktree_range = "git diff --find-renames -U3 HEAD"
    numbered_diffs[#numbered_diffs + 1] = {
      heading = "Line-numbered diff vs HEAD (worktree numbers already applied; '+' added, '-' deleted at old numbers; lockfiles excluded):",
      lines = numbered_diff_lines(
        root,
        { "diff", "--find-renames", "--no-color", "--no-ext-diff", "-U3", "HEAD" },
        worktree_range,
        "HEAD",
        true
      ),
    }
  end
  for _, section in ipairs(numbered_diffs) do
    if #section.lines > 0 then
      table.insert(lines, "")
      table.insert(lines, section.heading)
      vim.list_extend(lines, section.lines)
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
---@param on_failed? fun(err: string, reason?: string)
---@param base? string explicit diff base for this request
function M.request(path, root, on_requested, on_failed, base)
  local text = M.build(path, root, base)
  agent_mod.deliver(text, function(ok, err, completed, reason)
    if not ok then
      -- A cancel is the user taking the request back, not a failure.
      if err ~= "cancelled" then
        notify("Failed to send debrief request: " .. tostring(err or "sink reported failure"), vim.log.levels.ERROR)
      end
      if on_failed then
        on_failed(err or "sink reported failure", reason)
      end
      return
    end
    on_requested(path, root, completed == true)
  end, root, path)
end

return M
