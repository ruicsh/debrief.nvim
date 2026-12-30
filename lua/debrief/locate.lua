---Load-time location resolution for a parsed tour: anchor text matching
---against the files on disk, then the Treesitter block snap on the resolved
---lines. Extracted from tour.lua, which owns JSON parsing, step schema, and
---the store; this module owns only turning hinted lines into landed lines.
local M = {}

local uv = vim.uv or vim.loop

---One line normalized for anchor comparison: whitespace runs collapse to a
---single space and the ends trim, so indentation and spacing the agent did
---not copy faithfully cannot defeat the match.
---@param line string
---@return string
local function normalized_text(line)
  local collapsed = line:gsub("%s+", " ")
  local trimmed = collapsed:gsub("^ ", ""):gsub(" $", "")
  return trimmed
end

---Normalized lines of an anchor snippet, outer blank lines dropped (interior
---blanks stay: they are part of the quoted code).
---@param anchor string
---@return string[]
local function anchor_lines_of(anchor)
  local lines = {}
  for _, line in ipairs(vim.split(anchor, "\n", { plain = true })) do
    lines[#lines + 1] = normalized_text(line)
  end
  while lines[1] == "" do
    table.remove(lines, 1)
  end
  while lines[#lines] == "" do
    table.remove(lines)
  end
  return lines
end

---Start line of `anchor_lines` in normalized `file_lines`: the occurrence
---nearest `hint` wins, so a snippet repeated in the file (a bare `return`,
---a closing brace) lands where the agent meant. Exact consecutive-line
---equality matches first; a single-line anchor then also matches as a plain
---substring of a line (the quoted first line of a hunk, trailing code and
---all). Nil when nothing matches.
---@param file_lines string[]
---@param anchor_lines string[]
---@param hint number hinted line (`step.line` as written)
---@return number|nil
local function find_anchor(file_lines, anchor_lines, hint)
  if #anchor_lines == 0 or #file_lines == 0 then
    return nil
  end
  local best, best_distance
  for start = 1, #file_lines - #anchor_lines + 1 do
    local matches = true
    for offset = 1, #anchor_lines do
      if file_lines[start + offset - 1] ~= anchor_lines[offset] then
        matches = false
        break
      end
    end
    if matches then
      local distance = math.abs(start - hint)
      if best == nil or distance < best_distance then
        best, best_distance = start, distance
        if distance == 0 then
          return best
        end
      end
    end
  end
  if best ~= nil or #anchor_lines > 1 then
    return best
  end
  local needle = anchor_lines[1]
  ---@cast needle string
  for i, line in ipairs(file_lines) do
    if line:find(needle, 1, true) then
      local distance = math.abs(i - hint)
      if best == nil or distance < best_distance then
        best, best_distance = i, distance
        if distance == 0 then
          return best
        end
      end
    end
  end
  return best
end

---Normalized lines of the file at `path`, cached per parse (several steps
---often share one file), or nil when unreadable. A false cache entry marks
---the unreadable path so a missing file is statted once, not per step.
---@param cache table<string, string[]|false>
---@param path string
---@return string[]|nil
local function normalized_file_lines(cache, path)
  local cached = cache[path]
  if cached ~= nil then
    if cached == false then
      return nil
    end
    return cached
  end
  local handle = io.open(path, "r")
  if not handle then
    cache[path] = false
    return nil
  end
  local lines = {}
  for line in handle:lines() do
    ---@cast line string
    lines[#lines + 1] = normalized_text(line)
  end
  handle:close()
  cache[path] = lines
  return lines
end

---Resolve one parsed location's hinted lines against its `anchor`: the
---match nearest the hinted `line` replaces it, and a hinted `end_line`
---shifts by the same delta (span preserved), clamped to the file end. No
---anchor, no match, or an unreadable/deleted file keeps the hinted lines
---exactly as written. Records `anchor_hit` on the location: true when the
---anchor matched, false when an anchor was present but matched nothing,
---nil when no anchor was attempted (absent, blank, unreadable file, or a
---deleted location, whose anchor is never resolved).
---@param cache table<string, string[]|false>
---@param loc table location with anchor/abs_path/line/end_line/kind
local function resolve_anchor(cache, loc)
  loc.anchor_hit = nil
  if loc.anchor == nil or loc.kind == "deleted" then
    return
  end
  local anchor_lines = anchor_lines_of(loc.anchor)
  if #anchor_lines == 0 then
    return
  end
  local file_lines = normalized_file_lines(cache, loc.abs_path)
  if not file_lines then
    return
  end
  local hint_line = loc.line
  local found = find_anchor(file_lines, anchor_lines, hint_line)
  if not found then
    loc.anchor_hit = false
    return
  end
  loc.anchor_hit = true
  local delta = found - hint_line
  loc.line = found
  if loc.end_line then
    local shifted = math.min(#file_lines, loc.end_line + delta)
    loc.end_line = math.max(found, shifted)
  elseif #anchor_lines > 1 then
    loc.end_line = math.min(#file_lines, found + #anchor_lines - 1)
  end
end

---Resolve every step and `also` entry anchor in a parsed tour, sharing one
---file cache across the tour.
---@param steps DebriefStep[]
local function resolve_anchors(steps)
  ---@type table<string, string[]|false>
  local cache = {}
  for _, step in ipairs(steps) do
    resolve_anchor(cache, step)
    for _, entry in ipairs(step.also or {}) do
      resolve_anchor(cache, entry)
    end
  end
end

---Node types that name a whole logical block by their exact spelling: the
---if/for/while family in both statement and expression grammars, plus the
---declaration spellings that carry no `_declaration`/`_definition` suffix
---(bare `function`/`method`/`class` in Ruby and Gleam, anonymous functions).
---Matching is exact or by declaration suffix only — never by substring, so
---expressions that merely contain a declaration word (`struct_expression`,
---`method_invocation`, `function_call`) cannot masquerade as blocks.
---@type table<string, boolean>
local BLOCK_NODE_TYPES = {
  if_statement = true,
  if_expression = true,
  for_statement = true,
  for_expression = true,
  foreach_statement = true,
  while_statement = true,
  while_expression = true,
  do_statement = true,
  try_statement = true,
  try_expression = true,
  switch_statement = true,
  match_statement = true,
  match_expression = true,
  with_statement = true,
  loop_expression = true,
  ["function"] = true,
  method = true,
  class = true,
  module = true,
  singleton_class = true,
  arrow_function = true,
  function_expression = true,
  anonymous_function = true,
  lambda = true,
  lambda_expression = true,
}

---Declaration suffixes every grammar spells its block declarations with:
---`function_declaration`, `function_definition`, `function_item`,
---`method_definition`, `class_declaration`, `struct_specifier`, ...
---@type string[]
local BLOCK_NODE_SUFFIXES = { "_declaration", "_definition", "_item", "_specifier" }

---Whether a treesitter node type declares a block whose end a step may
---highlight whole: an exact block type above, or any type ending in a
---declaration suffix. Calls and expressions (`function_call`,
---`method_invocation`, `struct_expression`) match neither rule, and a bare
---body `block` is excluded too (its first line is mid-function, not a
---declaration). The tree root is never a candidate (see `block_end_at`), so
---a grammar whose root is spelled `module` cannot snap a whole file.
---@param node_type string
---@return boolean
local function is_block_node(node_type)
  if BLOCK_NODE_TYPES[node_type] then
    return true
  end
  for _, suffix in ipairs(BLOCK_NODE_SUFFIXES) do
    if #node_type > #suffix and node_type:sub(-#suffix) == suffix then
      return true
    end
  end
  return false
end

---1-based last line of the block node declared on `target_row` (0-based) in
---`root`, or nil when no block declaration starts there. The outermost such
---node wins (largest end, then earliest start): a line opening both a
---function and its first `if` names the function, not the `if`. The root
---itself is never a candidate, so a whole-file root node cannot snap.
---@param root userdata treesitter root node
---@param target_row number 0-based row of the resolved line
---@return number|nil
local function block_end_at(root, target_row)
  local found = false
  local best_end_row = -1
  local best_start_col = math.huge
  local best_end_col = -1
  local stack = { root }
  while #stack > 0 do
    local node = table.remove(stack)
    local start_row, start_col, end_row, end_col = node:range()
    if node ~= root and start_row == target_row and end_row > start_row and is_block_node(node:type()) then
      local better = not found
        or end_row > best_end_row
        or (
          end_row == best_end_row
          and (start_col < best_start_col or (start_col == best_start_col and end_col > best_end_col))
        )
      if better then
        found, best_end_row, best_start_col, best_end_col = true, end_row, start_col, end_col
      end
    end
    for child in node:iter_children() do
      stack[#stack + 1] = child
    end
  end
  if not found then
    return nil
  end
  return best_end_row + 1
end

---Treesitter root of the file at `path` parsed from its on-disk content, or
---nil when no parser is available for its filetype (absent, uninstalled, or
---a file too large to be worth parsing for a highlight). Every failure is a
---silent no-snap: the hinted/anchored lines stand as written.
---@param path string
---@return userdata|nil
local function load_treesitter_root(path)
  local treesitter = vim.treesitter
  if not (treesitter and treesitter.language and treesitter.get_string_parser) then
    return nil
  end
  local stat = uv.fs_stat(path)
  if not stat or (stat.size or 0) > 1000000 then
    return nil
  end
  local handle = io.open(path, "r")
  if not handle then
    return nil
  end
  local content = handle:read("*a")
  handle:close()
  if not content then
    return nil
  end
  local filetype = vim.filetype.match({ filename = path })
  local language = filetype and treesitter.language.get_lang(filetype)
  if not language then
    return nil
  end
  local ok, parser = pcall(treesitter.get_string_parser, content, language)
  if not ok or not parser then
    return nil
  end
  local ok_parse, trees = pcall(parser.parse, parser)
  if not ok_parse or type(trees) ~= "table" or not trees[1] then
    return nil
  end
  local ok_root, root = pcall(trees[1].root, trees[1])
  if not ok_root then
    return nil
  end
  return root
end

---Treesitter root of `path`, cached per parse; a false entry marks a path
---with no usable parser so sibling steps in it do not retry the load.
---@param cache table<string, userdata|false>
---@param path string
---@return userdata|nil
local function treesitter_root(cache, path)
  local cached = cache[path]
  if cached ~= nil then
    if cached == false then
      return nil
    end
    return cached
  end
  local root = load_treesitter_root(path)
  cache[path] = root or false
  return root
end

---How far a hinted `end_line` may sit from a block's true end and still
---count as pinned: within two lines the agent meant that range; further
---off (or absent) the end was guessed and the block end wins.
local SNAP_TOLERANCE = 2

---Snap one parsed location's `end_line` to its treesitter block end when
---the resolved `line` opens a block declaration and the current end is
---unpinned or wildly off. Anything else (mid-block line, close end,
---deleted/missing/unparseable file) keeps the lines as resolved.
---@param cache table<string, userdata|false>
---@param loc table location with abs_path/line/end_line/kind
local function snap_location(cache, loc)
  if loc.kind == "deleted" then
    return
  end
  local root = treesitter_root(cache, loc.abs_path)
  if not root then
    return
  end
  local node_end = block_end_at(root, loc.line - 1)
  if not node_end or node_end <= loc.line then
    return
  end
  if loc.end_line == nil or math.abs(loc.end_line - node_end) > SNAP_TOLERANCE then
    loc.end_line = node_end
  end
end

---Snap every step and `also` entry in a parsed tour, sharing one parser
---cache across the tour.
---@param steps DebriefStep[]
local function snap_treesitter(steps)
  ---@type table<string, userdata|false>
  local cache = {}
  for _, step in ipairs(steps) do
    snap_location(cache, step)
    for _, entry in ipairs(step.also or {}) do
      snap_location(cache, entry)
    end
  end
end

---Resolve every step and `also` entry in `steps` in place: anchors first
---(matched line replaces the hint, span shifts by the same delta), then the
---Treesitter snap on the resolved lines.
---@param steps DebriefStep[]
function M.resolve(steps)
  resolve_anchors(steps)
  snap_treesitter(steps)
end

return M
