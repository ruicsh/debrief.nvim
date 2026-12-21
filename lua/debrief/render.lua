---Pure layout for the debrief HUD: wrapped lines, truncated paths,
---and the boxed `why` note. Extracted from hud.lua, which owns the
---window, state, and keys; this module only shapes text.
local M = {}

---Word-wrap `text` to `width` columns. A word longer than the width stays
---whole on its own line instead of being cut mid-word.
---@param text string
---@param width number
---@return string[]
local function wrap(text, width)
  local out, line = {}, ""
  for word in text:gsub("%s+", " "):gmatch("[^ ]+") do
    if line == "" then
      line = word
    elseif #line + 1 + #word <= width then
      line = line .. " " .. word
    else
      table.insert(out, line)
      line = word
    end
  end
  if line ~= "" then
    table.insert(out, line)
  end
  if #out == 0 then
    table.insert(out, "")
  end
  return out
end

---Leading `width` display columns of `text`, never splitting a character.
---@param text string
---@param width number
---@return string
local function take_columns(text, width)
  local used = 0
  local out = {}
  for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
    local w = vim.fn.strdisplaywidth(ch)
    if used + w > width then
      break
    end
    table.insert(out, ch)
    used = used + w
  end
  return table.concat(out)
end

---Truncate `text` to at most `width` display columns, ending in "..."
---when cut. Display-width aware: byte slicing (`sub`) can split a
---multibyte character and overstates the width of wide ones.
---@param text string
---@param width number
---@return string
local function truncate(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local budget = math.max(1, math.floor(width - 3))
  return take_columns(text, budget) .. "..."
end

---Truncate a path to `width` columns by ellipsizing its middle, so the
---basename (the part that identifies the file) always survives; a single
---over-long component falls back to a tail cut.
---@param text string
---@param width number
---@return string
local function middle_truncate(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local base = text:match("[^/\\]*$") or text
  local base_width = vim.fn.strdisplaywidth(base)
  local head_width = math.floor(width) - base_width - 3
  if head_width < 1 then
    return truncate(text, width)
  end
  return take_columns(text, head_width) .. "..." .. base
end

---Boxed virtual lines for a step's `why`, in the style of revoir.nvim's
---comment marks: a rounded border around the text wrapped to `width`
---columns, capped at 80 so a wide window never stretches the note.
---@param text string
---@param width number content width in display cells
---@return table[] virt_lines
function M.why_box(text, width)
  width = math.min(width, 80)
  local lines = {}
  local max_width = 20
  for _, line in ipairs(wrap(text, width)) do
    local cut = truncate(line, width)
    table.insert(lines, cut)
    max_width = math.max(max_width, vim.fn.strdisplaywidth(cut))
  end
  local box = { { { "╭" .. string.rep("─", max_width + 2) .. "╮", "DebriefWhy" } } }
  for _, line in ipairs(lines) do
    local pad = string.rep(" ", math.floor(max_width - vim.fn.strdisplaywidth(line)))
    table.insert(box, { { "│ " .. line .. pad .. " │", "DebriefWhy" } })
  end
  table.insert(box, { { "╰" .. string.rep("─", max_width + 2) .. "╯", "DebriefWhy" } })
  return box
end

---Braille frames cycled while `pending`, one column each.
---@type string[]
local spinner_frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---Spinner glyph for a 1-based `frame` (wrapping); frame 1 when nil.
---@param frame? number
---@return string
function M.spinner_glyph(frame)
  local n = (frame or 1) - 1
  return assert(spinner_frames[n % #spinner_frames + 1])
end

---Display lines for `t` at `width` columns, plus the 1-based row range each
---step occupies and the byte spans of the filename, the line range, and
---the status icon on each step's location line (0-based starts,
---exclusive ends, for extmarks).
---Padded by one blank row top and bottom and one column left and right
---inside the border (the right column is left blank by wrapping `why`
---narrower, not by trailing spaces). Pure, so tests assert the layout
---without a window.
---@param t DebriefTour
---@param width number
---@param missing_steps? table<number, boolean> step indices whose files are gone
---@return string[] lines
---@return { first: number, last: number }[] ranges
---@return { row: integer, col_start: integer, col_end: integer }[] files
---@return { row: integer, col_start: integer, col_end: integer }[] line_ranges
---@return { row: integer, col_start: integer, col_end: integer, group: string|nil }[] statuses
function M.lines(t, width, missing_steps)
  local lines, ranges, files, line_ranges, statuses = { "" }, {}, {}, {}, {}
  -- The summary heads the tour, capped at three lines so a verbose agent
  -- cannot push the steps below the HUD's height cap.
  if t.summary and t.summary:match("%S") then
    local wrapped = wrap(t.summary, math.max(10, width - 3))
    local shown = 0
    for _, text in ipairs(wrapped) do
      shown = shown + 1
      if shown > 3 then
        break
      end
      -- The capped last line ends in "..."; every line is also cut to the
      -- display width (a no-op for lines `wrap` already fitted, and the
      -- only guard for a multibyte word `wrap` kept whole).
      local budget = math.max(1, math.floor(width - 3))
      if shown == 3 and #wrapped > 3 then
        text = truncate(text .. "...", budget)
      else
        text = truncate(text, budget)
      end
      table.insert(lines, "  " .. text)
    end
    table.insert(lines, "")
  end
  -- 1 left pad + 1 right pad on top of the 3-space indent `why` had before.
  local why_width = math.max(10, width - 5)
  for i, step in ipairs(t.steps) do
    local range = step.end_line and step.end_line ~= step.line and ("-" .. step.end_line) or ""
    local deleted = step.kind == "deleted"
    local moved = not deleted and (step.kind == "renamed" or step.old_file ~= nil)
    -- Status icon just before the filename: D deleted, ! missing (wins
    -- over M: a broken step outranks its provenance), M moved/renamed;
    -- no icon otherwise.
    local status = ""
    if deleted then
      status = "D"
    elseif missing_steps and missing_steps[i] then
      status = "!"
    elseif moved then
      status = "M"
    end
    local status_group = status ~= "" and "DebriefStatus" or nil
    local icon = status == "" and "" or status .. " "
    local number = string.format(" %d. ", i)
    local prefix = number .. icon
    local suffix = string.format(":%d%s", step.line, range)
    local shown_file = step.file
    if step.old_file and not deleted then
      shown_file = step.old_file .. " -> " .. step.file
    end
    local loc = prefix .. shown_file .. suffix
    if vim.fn.strdisplaywidth(loc) > width then
      local budget = math.floor(width) - vim.fn.strdisplaywidth(prefix) - vim.fn.strdisplaywidth(suffix)
      shown_file = middle_truncate(shown_file, budget)
      loc = prefix .. shown_file .. suffix
      -- A tiny budget makes middle_truncate emit at least "x...", which
      -- can still overflow; the tail clamp is the final bound.
      if vim.fn.strdisplaywidth(loc) > width then
        loc = truncate(loc, math.floor(width))
      end
    end
    -- Byte spans of the shown filename and its line range: `#prefix` and
    -- `#prefix + #shown_file` into the line, clamped to the line when the
    -- tail truncation above cut into the suffix.
    local file_end = #prefix + #shown_file
    files[i] = { row = #lines + 1, col_start = #prefix, col_end = math.min(#loc, file_end) }
    line_ranges[i] = {
      row = #lines + 1,
      col_start = math.min(#loc, file_end),
      col_end = math.min(#loc, file_end + #suffix),
    }
    statuses[i] = {
      row = #lines + 1,
      col_start = math.min(#loc, #number),
      col_end = math.min(#loc, #number + #status),
      group = status_group,
    }
    table.insert(lines, loc)
    local first = #lines
    for _, text in ipairs(wrap(step.why, why_width)) do
      table.insert(lines, "    " .. text)
    end
    ranges[i] = { first = first, last = #lines }
  end
  table.insert(lines, "")
  return lines, ranges, files, line_ranges, statuses
end

---Display lines for the pending (waiting-for-the-agent) state at `width`
---columns, padded like the tour lines, with the spinner heading the first
---line. Pure, so tests assert the layout without a window.
---@param width number
---@param frame? number spinner frame; frame 1 when nil
---@param label? string delivery label (agent name + permission scope, or "custom sink")
---@return string[] lines
function M.pending_lines(width, frame, label)
  local lines = { "" }
  local text = "Debrief request sent — waiting for the agent…"
  if label and label ~= "" then
    text = "Debrief request sent via " .. label .. " — waiting for the agent…"
  end
  local wrapped = wrap(text, math.max(10, width - 5))
  for i, wrapped_line in ipairs(wrapped) do
    if i == 1 then
      table.insert(lines, "  " .. M.spinner_glyph(frame) .. " " .. wrapped_line)
    else
      table.insert(lines, "  " .. wrapped_line)
    end
  end
  table.insert(lines, "")
  return lines
end

---1-based step whose display rows contain `row`, or nil over padding,
---the summary, or separators. Pure, so mouse lookup tests without a click.
---@param row number
---@param ranges { first: number, last: number }[]
---@return number|nil
function M.step_at_row(row, ranges)
  for i, range in ipairs(ranges) do
    if row >= range.first and row <= range.last then
      return i
    end
  end
  return nil
end

---Clipboard text for a step: its repo-relative `file:line`.
---@param step DebriefStep
---@return string
function M.step_ref(step)
  return string.format("%s:%d", step.file, step.line)
end

return M
