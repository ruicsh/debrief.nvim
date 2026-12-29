-- Render suite: HUD lines/spans, why box, status icons, annex rows, devicon resolver.
local tour_mod = require("debrief.tour")
local render_mod = require("debrief.render")
local icons_mod = require("debrief.icons")

return function(H)
  local eq, contains = H.eq, H.contains

  -- Shared sample tours (see helpers.lua); parse coverage of these
  -- shapes lives in suite_parse.lua.
  local fixtures = H.sample_tours()
  local root, parsed, bare, deleted_tour = fixtures.root, fixtures.parsed, fixtures.bare, fixtures.deleted_tour
  -- hud lines: 1-row/1-col padding, location first, why wrapped and
  -- indented, ranges per step (offset by the top padding row).
  local lines, ranges, files = render_mod.lines(parsed, 40)
  eq(lines[1], "", "hud top padding row")
  eq(lines[2], "  Session handling moved", "hud renders the summary under the top padding")
  eq(lines[3], "", "hud separates the summary from the steps")
  eq(lines[4], " 1. src/api.ts:10-20", "hud location line padded left")
  local why_line = assert(lines[5])
  contains(why_line, "Entry point validates", "hud why line")
  eq(why_line:sub(1, 4), "    ", "hud why line padded and indented")
  eq(lines[#lines], "", "hud bottom padding row")
  local first_range = assert(ranges[1])
  local second_range = assert(ranges[2])
  eq(first_range.first, 4, "hud first step starts after summary and separator")
  eq(second_range.first > first_range.last, true, "hud second step follows the first")
  do
    -- blank why: no indented blank row under the location line.
    local bad = assert(tour_mod.parse({ steps = { { file = "a.lua", line = 1 } } }, root, "/t.json"))
    eq(#render_mod.lines(bad, 40), 3, "hud blank why renders no why row")
  end
  -- filename spans: byte offsets into the location line, filename only.
  local first_file = assert(files[1])
  eq(
    assert(lines[first_file.row]):sub(first_file.col_start + 1, first_file.col_end),
    "src/api.ts",
    "hud filename span covers the first step file"
  )
  eq(first_file.row, first_range.first, "hud filename span sits on the location row")
  do
    -- select: a fourth destructure local would breach the 200-local limit.
    local first_line_range = assert(select(4, render_mod.lines(parsed, 40))[1])
    eq(
      assert(lines[first_line_range.row]):sub(first_line_range.col_start + 1, first_line_range.col_end),
      ":10-20",
      "hud line range span covers the first step range"
    )
    eq(first_line_range.col_start, first_file.col_end, "hud line range starts where the filename ends")
  end

  -- hud lines: a location longer than the width truncates instead of wrapping.
  local long_tour = assert(tour_mod.parse({
    steps = { { file = "very/long/path/to/some/file.lua", line = 12, why = "Why." } },
  }, "/repo", "/repo/.debrief.json"))
  local long_lines, _, long_files = render_mod.lines(long_tour, 20)
  local long_loc = assert(long_lines[2])
  eq(#long_loc <= 20, true, "hud long location truncated to width")
  contains(long_loc, "...", "hud long location ends with ellipsis")
  local long_file = assert(long_files[1])
  eq(
    long_loc:sub(long_file.col_start + 1, long_file.col_end),
    "ve...file.lua",
    "hud filename span covers the truncated filename, not the line suffix"
  )
  do
    local long_line_range = assert(select(4, render_mod.lines(long_tour, 20))[1])
    eq(
      long_loc:sub(long_line_range.col_start + 1, long_line_range.col_end),
      ":12",
      "hud line range span covers the suffix after a truncated filename"
    )
  end

  -- hud lines: a tour without a summary starts straight at step 1, and a
  -- long summary is capped instead of pushing every step off the HUD.
  local bare_lines = render_mod.lines(bare, 40)
  eq(bare_lines[2], " 1. a.lua:7", "hud without summary starts at first step")
  local long_summary = assert(tour_mod.parse({
    summary = string.rep("word ", 40),
    steps = { { file = "a.lua", line = 1, why = "Why." } },
  }, root, "/t.json"))
  local capped = render_mod.lines(long_summary, 20)
  local capped_step_row
  for i, line in ipairs(capped) do
    if line:find("1. a.lua:1", 1, true) then
      capped_step_row = i
      break
    end
  end
  eq(capped_step_row ~= nil and capped_step_row <= 6, true, "hud caps rendered summary lines")
  contains(table.concat(capped, "\n"), "...", "hud capped summary ends with ellipsis")

  -- hud lines: a multibyte summary word is cut by display columns, not
  -- bytes, so no line exceeds the HUD width or splits a character.
  local wide_summary = assert(tour_mod.parse({
    summary = string.rep("é", 30),
    steps = { { file = "a.lua", line = 1, why = "Why." } },
  }, root, "/t.json"))
  local wide_lines = render_mod.lines(wide_summary, 20)
  local wide_ok = false
  for _, line in ipairs(wide_lines) do
    if line:find("...", 1, true) or line:find("é", 1, true) then
      wide_ok = vim.fn.strdisplaywidth(line) <= 20
    end
  end
  eq(wide_ok, true, "hud truncates multibyte summary by display width")

  -- why box: rounded border, padded content, every line the same width.
  local box = render_mod.why_box("one two three four five six seven", 20)
  local box_top = assert(box[1])
  eq(box_top[1][2], "DebriefWhy", "why box borders use DebriefWhy")
  eq(box_top[1][1]:find("^╭") ~= nil, true, "why box opens with a rounded corner")
  eq(box[#box][1][1]:find("^╰") ~= nil, true, "why box closes with a rounded corner")
  local box_width = vim.fn.strdisplaywidth(box_top[1][1])
  local box_even = true
  for _, vline in ipairs(box) do
    if vim.fn.strdisplaywidth(vline[1][1]) ~= box_width then
      box_even = false
    end
  end
  eq(box_even, true, "why box lines are padded to one width")
  local capped_box = render_mod.why_box(string.rep("word ", 30), 200)
  local capped_ok = true
  for _, vline in ipairs(capped_box) do
    if vim.fn.strdisplaywidth(vline[1][1]) > 84 then
      capped_ok = false
    end
  end
  eq(capped_ok, true, "why box wraps at 80 columns regardless of requested width")

  -- hud lines + missing check: a missing step file is marked in the HUD
  -- and reported by index, without failing the load.
  local missing_lines = render_mod.lines(parsed, 40, { [2] = true })
  local span_status = assert(select(5, render_mod.lines(parsed, 40, { [2] = true }))[2])
  eq(
    assert(missing_lines[span_status.row]):sub(span_status.col_start + 1, span_status.col_end),
    "!",
    "hud marks a missing step with ! just before its filename"
  )
  span_status = assert(select(5, render_mod.lines(parsed, 40, { [2] = true }))[1])
  eq(span_status.col_start, span_status.col_end, "hud gives an unmarked step no status icon")
  local deleted_lines = render_mod.lines(deleted_tour, 40)
  local tagged_deleted = false
  for _, line in ipairs(deleted_lines) do
    if line:find("1. D gone.ts:1", 1, true) then
      tagged_deleted = line:find("[deleted]", 1, true) ~= nil
    end
  end
  eq(tagged_deleted, false, "hud puts no [deleted] tag on a deleted step")
  span_status = assert(select(5, render_mod.lines(deleted_tour, 40))[1])
  eq(
    assert(deleted_lines[span_status.row]):sub(span_status.col_start + 1, span_status.col_end),
    "D",
    "hud puts D just before the filename of a deleted step"
  )
  eq(span_status.group, "DebriefStatus", "render names the deleted status group")
  do
    -- hud lines: on a narrow HUD the D status survives truncation.
    local narrow_tour = assert(tour_mod.parse({
      steps = {
        { file = "very/long/path/to/some/file.lua", line = 12, why = "Removed.", kind = "deleted" },
      },
    }, "/repo", "/repo/.debrief.json"))
    local narrow_lines = render_mod.lines(narrow_tour, 20)
    local narrow_loc = assert(narrow_lines[2])
    eq(narrow_loc:find(" D ", 1, true) ~= nil, true, "hud keeps the D status at a narrow width")
    eq(vim.fn.strdisplaywidth(narrow_loc) <= 20, true, "hud narrow deleted location fits the width")
  end
  do
    -- parse + hud lines: a renamed step names the new path in `file` and
    -- the old one in `old_file` (canonical spellings only; alias spellings
    -- and the arrow form are plain values, junk drops). The HUD shows
    -- old -> new with M just before the filename (D for deleted); a
    -- missing mark wins over M, and no tag trails.
    local renamed_tour = assert(tour_mod.parse({
      steps = {
        { file = "new.lua", old_file = "old.lua", line = 2, why = "Moved.", kind = "renamed" },
        { file = "c.lua", renamed_from = "b.lua", line = 1, why = "Also moved.", kind = "rename" },
        { file = "e.lua -> d.lua", line = 1, why = "Arrow form.", kind = "renamed" },
        { file = "f.lua", old_file = 42, line = 1, why = "Junk old path drops.", kind = "renamed" },
        { file = "h.lua", from = "g.lua", line = 1, why = "Boolean flag.", renamed = true },
        { file = "j.lua", old_file = "i.lua", line = 1, why = "Moved spelling.", kind = "moved" },
        { file = "l.lua", old_file = "k.lua", line = 1, why = "Core kind, moved file.", kind = "core" },
        { file = "o.lua -> n.lua", old_file = "n.lua", line = 1, why = "Arrow with stale old.", kind = "renamed" },
        { file = "p.lua", old_file = "p.lua", line = 1, why = "Same old and new.", kind = "renamed" },
      },
    }, root, root .. "/.debrief.json"))
    local renamed_step = assert(renamed_tour.steps[1])
    eq(renamed_step.kind, "renamed", "parse keeps renamed kind")
    eq(renamed_step.file, "new.lua", "parse keeps the new path as file")
    eq(renamed_step.old_file, "old.lua", "parse keeps old_file")
    eq(renamed_step.abs_path, "/repo/new.lua", "parse resolves a renamed step to the new path")
    eq(assert(renamed_tour.steps[2]).kind, "rename", "parse keeps a non-canonical kind as a plain label")
    eq(assert(renamed_tour.steps[2]).old_file, nil, "parse ignores the renamed_from alias")
    local arrow_step = assert(renamed_tour.steps[3])
    eq(arrow_step.file, "e.lua -> d.lua", "parse keeps the arrow form as a plain path")
    eq(arrow_step.old_file, nil, "parse arrow form gives no old_file")
    eq(assert(renamed_tour.steps[4]).old_file, nil, "parse drops a non-string old_file")
    eq(assert(renamed_tour.steps[5]).kind, nil, "parse ignores a boolean renamed flag")
    eq(assert(renamed_tour.steps[5]).old_file, nil, "parse ignores the from alias")
    eq(assert(renamed_tour.steps[6]).kind, "moved", "parse keeps moved as a plain label")
    eq(assert(renamed_tour.steps[7]).kind, "core", "parse keeps a core kind beside old_file")
    eq(assert(renamed_tour.steps[7]).old_file, "k.lua", "parse keeps old_file beside a core kind")
    local arrow_stale_step = assert(renamed_tour.steps[8])
    eq(arrow_stale_step.file, "o.lua -> n.lua", "parse keeps an arrow path beside an explicit old_file")
    eq(arrow_stale_step.old_file, "n.lua", "parse keeps old_file beside a literal arrow path")
    eq(assert(renamed_tour.steps[9]).old_file, nil, "parse drops an old_file equal to file")
    local _, renamed_missing = tour_mod.missing_steps(renamed_tour)
    eq(renamed_missing, 9, "renamed steps are missing when the new path is gone")
    local renamed_lines, _, renamed_files, _, renamed_statuses = render_mod.lines(renamed_tour, 60)
    local arrow_loc, status_arrow, status_bare, tagged_renamed, status_core = nil, false, false, false, false
    for _, line in ipairs(renamed_lines) do
      if line:find("1. M old.lua -> new.lua:2", 1, true) then
        arrow_loc = line
        status_arrow = line:find(" M old.lua", 1, true) ~= nil
      end
      if line:find("4. M f.lua:1", 1, true) then
        status_bare = line:find(" M f.lua", 1, true) ~= nil
        tagged_renamed = line:find("[renamed]", 1, true) ~= nil
      end
      if line:find("7. M k.lua -> l.lua:1", 1, true) then
        status_core = line:find(" M k.lua", 1, true) ~= nil
      end
    end
    eq(arrow_loc ~= nil, true, "hud shows old -> new for a renamed step")
    eq(status_arrow, true, "hud puts M just before the filename of a renamed step")
    eq(status_bare, true, "hud puts M just before the filename without an old path")
    eq(status_core, true, "hud puts M just before the filename for an old_file beside a core kind")
    eq(tagged_renamed, false, "hud puts no [renamed] tag on a renamed step")
    local moved_status = assert(renamed_statuses[1])
    eq(
      assert(renamed_lines[moved_status.row]):sub(moved_status.col_start + 1, moved_status.col_end),
      "M",
      "render spans the M icon before the filename"
    )
    eq(moved_status.group, "DebriefStatus", "render names the moved status group")
    moved_status = assert(renamed_statuses[4])
    eq(
      assert(renamed_lines[moved_status.row]):sub(moved_status.col_start + 1, moved_status.col_end),
      "M",
      "render spans the M icon sans path"
    )
    local renamed_missing_lines, _, _, _, renamed_missing_statuses = render_mod.lines(renamed_tour, 60, { [1] = true })
    moved_status = assert(renamed_missing_statuses[1])
    eq(
      assert(renamed_missing_lines[moved_status.row]):sub(moved_status.col_start + 1, moved_status.col_end),
      "!",
      "hud missing mark wins over M just before the filename"
    )
    eq(moved_status.group, "DebriefStatus", "render names the missing status group when it wins")
    local arrow_file = assert(renamed_files[1])
    eq(
      assert(renamed_lines[arrow_file.row]):sub(arrow_file.col_start + 1, arrow_file.col_end),
      "old.lua -> new.lua",
      "hud filename span covers the whole old -> new display"
    )
    local narrow_renamed = assert(tour_mod.parse({
      steps = {
        {
          file = "very/long/path/to/some/newfile.lua",
          old_file = "very/long/path/to/some/oldfile.lua",
          line = 12,
          why = "Moved.",
          kind = "renamed",
        },
      },
    }, "/repo", "/repo/.debrief.json"))
    local narrow_renamed_lines = render_mod.lines(narrow_renamed, 20)
    eq(
      vim.fn.strdisplaywidth(assert(narrow_renamed_lines[2])) <= 20,
      true,
      "hud narrow renamed location fits the width"
    )
    eq(assert(narrow_renamed_lines[2]):find(" M ", 1, true) ~= nil, true, "hud keeps the M status at a narrow width")
  end
  local missing_set, missing_count = tour_mod.missing_steps(parsed)
  eq(missing_count, 2, "missing check counts files that do not exist")
  eq(missing_set[1], true, "missing check names the missing step index")

  -- hud lines: a long location ellipsizes the middle so the basename
  -- survives, and the pure mouse/ref helpers agree with the ranges.
  contains(long_loc, "file.lua:12", "hud long location keeps basename and line number")
  local tiny_loc_tour = assert(tour_mod.parse({
    steps = { { file = "very/long/path/to/some/file.lua", line = 123456, end_line = 1234567, why = "Why." } },
  }, root, "/t.json"))
  local tiny_lines = render_mod.lines(tiny_loc_tour, 20)
  eq(
    vim.fn.strdisplaywidth(assert(tiny_lines[2])) <= 20,
    true,
    "hud location stays within width even with a tiny budget"
  )
  local _, bare_ranges = render_mod.lines(bare, 40)
  eq(render_mod.step_at_row(assert(bare_ranges[1]).first, bare_ranges), 1, "step lookup hits the step rows")
  eq(render_mod.step_at_row(1, bare_ranges), nil, "step lookup misses padding rows")
  eq(render_mod.step_ref(assert(parsed.steps[1])), "src/api.ts:10", "step ref is file:line")

  do
    -- hud lines: also entries render as dash annex rows inside the
    -- step range, with their own spans and missing status.
    local annex_tour = assert(tour_mod.parse({
      steps = {
        {
          file = "src/main.ts",
          line = 10,
          end_line = 12,
          why = "Main why.",
          also = {
            { file = "test/main.test.ts", line = 2, end_line = 3 },
            { file = "docs/main.md", line = 1 },
          },
        },
      },
    }, root, "/t.json"))
    local annex_lines, annex_ranges, _, _, _, annex_rows =
      render_mod.lines(annex_tour, 60, nil, { [1] = { [2] = true } })
    eq(annex_lines[2], " 1. src/main.ts:10-12", "hud annex main location line")
    eq(annex_lines[4], "    - test/main.test.ts:2-3", "hud annex first row is a dash item under the why")
    eq(annex_lines[5], "    - ! docs/main.md:1", "hud annex missing row carries the ! status")
    eq(assert(annex_ranges[1]).first, 2, "hud annex step range starts at the main line")
    eq(assert(annex_ranges[1]).last, 5, "hud annex step range covers the annex rows")
    eq(render_mod.step_at_row(4, annex_ranges), 1, "step lookup hits an annex row")
    local annex_row1 = assert(annex_rows[1])
    eq(annex_row1.step, 1, "hud annex row names its step")
    eq(annex_row1.sub, 1, "hud annex row names its subindex")
    eq(annex_row1.row, 4, "hud annex row names its display row")
    eq(annex_row1.file_col_start, 6, "hud annex file span starts after the dash indent")
    local annex_row2 = assert(annex_rows[2])
    eq(annex_row2.status_group, "DebriefStatus", "hud annex missing row paints its status")
    eq(annex_row2.status_col_start, 6, "hud annex status span starts after the dash")
    eq(annex_row2.file_col_start, 8, "hud annex file span starts after dash indent and status")
  end

  do
    local annex_mod = require("debrief.annex")
    local fake_step = assert(assert(tour_mod.parse({
      steps = {
        {
          file = "a.ts",
          line = 1,
          why = "x",
          also = { { file = "b.ts" }, { file = "c.ts", kind = "deleted" }, { file = "d.ts" } },
        },
      },
    }, root, "/t.json")).steps[1])
    eq(annex_mod.count(fake_step), 4, "annex count includes the main file")
    eq(annex_mod.clamp(fake_step, 99), 3, "annex clamp caps at the last entry")
    eq(annex_mod.clamp(fake_step, -2), 0, "annex clamp floors at the main file")
    eq(annex_mod.at(fake_step, 0), fake_step, "annex at 0 is the main step")
    eq(assert(annex_mod.at(fake_step, 2)).file, "c.ts", "annex at subindex is the entry")
    eq(#annex_mod.live(fake_step, false, nil), 3, "annex live skips the deleted entry")
    eq(annex_mod.cycle(fake_step, 0, 1, 1, false, { [3] = true }), 1, "annex cycle next live entry")
    eq(annex_mod.cycle(fake_step, 0, 1, 1000001, false, { [3] = true }), 1, "annex cycle huge count by modulo")
    eq(annex_mod.cycle(fake_step, 1, -1, 1, false, nil), 0, "annex cycle prev to the main file")
    eq(annex_mod.cycle(fake_step, 2, 1, 1, false, nil), 3, "annex cycle from a deleted origin goes next live")
    eq(annex_mod.cycle(fake_step, 2, -1, 1, false, nil), 1, "annex cycle from a deleted origin goes prev live")
    eq(
      annex_mod.cycle(fake_step, 0, 1, 1, true, { [1] = true, [3] = true }),
      nil,
      "annex cycle with nothing live is nil"
    )
  end

  do
    -- hud lines: a caller-supplied icon resolver (devicons in the HUD)
    -- prefixes main and annex location lines after the status icon, with
    -- its own span + group; filenames keep their span, narrow widths
    -- keep the icon slot while the path ellipsizes.
    local seen = {}
    local function fake_icon_for(path)
      table.insert(seen, path)
      if path:match("%.ts$") then
        return "T", "DevIconTs"
      end
      if path:match("%.md$") then
        return "m", "DevIconMd"
      end
      if path == "new.py" then
        return "N", "DevIconPy"
      end
      return "", nil
    end
    local icon_tour = assert(tour_mod.parse({
      steps = {
        { file = "src/api.ts", line = 10, why = "Main.", also = { { file = "docs/api.md", line = 1 } } },
        { file = "new.py", old_file = "old.lua", line = 2, why = "Moved.", kind = "renamed" },
        { file = "plain.txt", line = 1, why = "No icon." },
      },
    }, root, "/t.json"))
    local icon_lines, _, icon_files, _, icon_statuses, icon_also, icon_spans = render_mod.lines(
      icon_tour,
      60,
      { [1] = true },
      { [1] = { [1] = true } },
      fake_icon_for
    )
    eq(icon_lines[2], " 1. ! T src/api.ts:10", "hud icon sits after the status, before the filename")
    eq(icon_lines[4], "    - ! m docs/api.md:1", "hud annex row carries its status and file icon")
    local main_icon = assert(icon_spans[1])
    eq(
      assert(icon_lines[main_icon.row]):sub(main_icon.col_start + 1, main_icon.col_end),
      "T",
      "render spans the file icon"
    )
    eq(main_icon.group, "DevIconTs", "render names the file icon group")
    local main_file = assert(icon_files[1])
    eq(
      assert(icon_lines[main_file.row]):sub(main_file.col_start + 1, main_file.col_end),
      "src/api.ts",
      "hud filename span excludes the file icon"
    )
    local main_status = assert(icon_statuses[1])
    eq(
      assert(icon_lines[main_status.row]):sub(main_status.col_start + 1, main_status.col_end),
      "!",
      "render status span survives beside the file icon"
    )
    local annex_icon = assert(icon_also[1])
    eq(
      icon_lines[annex_icon.row]:sub(annex_icon.icon_col_start + 1, annex_icon.icon_col_end),
      "m",
      "render spans the annex file icon"
    )
    eq(annex_icon.icon_group, "DevIconMd", "render names the annex file icon group")
    eq(annex_icon.status_group, "DebriefStatus", "render names the annex status beside its icon")
    eq(annex_icon.status_col_start, 6, "render annex status span starts after the dash")
    eq(
      icon_lines[annex_icon.row]:sub(annex_icon.status_col_start + 1, annex_icon.status_col_end),
      "!",
      "render spans the annex status beside its icon"
    )
    eq(annex_icon.icon_col_start, 8, "render annex icon span starts after dash and status")
    eq(annex_icon.file_col_start, 10, "render annex file span starts after dash, status, and icon")
    local renamed_icon_line = false
    for _, line in ipairs(icon_lines) do
      if line:find(" 2. M N old.lua -> new.py:2", 1, true) then
        renamed_icon_line = true
      end
    end
    eq(renamed_icon_line, true, "hud renamed icon comes from the new path")
    eq(vim.tbl_contains(seen, "new.py"), true, "icon resolver sees the new path")
    eq(vim.tbl_contains(seen, "old.lua -> new.py"), false, "icon resolver never sees the old path display")
    local plain_icon = assert(icon_spans[3])
    eq(plain_icon.group, nil, "render gives an iconless step no icon group")
    eq(plain_icon.col_end > plain_icon.col_start, false, "render gives an iconless step an empty icon span")
    local narrow_icon_lines = render_mod.lines(icon_tour, 20, nil, nil, fake_icon_for)
    eq(vim.fn.strdisplaywidth(assert(narrow_icon_lines[2])) <= 20, true, "hud narrow icon location fits the width")
    eq(assert(narrow_icon_lines[2]):find("^ 1%. T ") ~= nil, true, "hud keeps the file icon at a narrow width")
    eq(render_mod.lines(icon_tour, 60)[2], " 1. src/api.ts:10", "without a resolver the location layout is unchanged")
  end

  do
    -- devicon resolver: basename + extension into get_icon (default icon
    -- on), group passed through; a broken or absent plugin yields "".
    local seen_opts
    package.loaded["nvim-web-devicons"] = {
      get_icon = function(name, ext, opts)
        seen_opts = opts
        return "[" .. name .. "|" .. (ext or "") .. "]", "DevIconStub"
      end,
    }
    local glyph, group = icons_mod.for_path("src/deep/api.ts")
    eq(glyph, "[api.ts|ts]", "devicon resolver passes basename and extension")
    eq(group, "DevIconStub", "devicon resolver passes the group through")
    eq(seen_opts and seen_opts.default, true, "devicon resolver asks for the default icon")
    glyph = icons_mod.for_path("Makefile")
    eq(glyph, "[Makefile|]", "devicon resolver passes extensionless names whole")
    glyph = icons_mod.for_path("Src/Foo.TS")
    eq(glyph, "[Foo.TS|ts]", "devicon resolver lowercases the extension")
    package.loaded["nvim-web-devicons"] = {
      get_icon = function()
        error("boom")
      end,
    }
    glyph, group = icons_mod.for_path("a.ts")
    eq(glyph, "", "devicon resolver swallows a broken devicons")
    eq(group, nil, "broken devicons gives no group")
    package.loaded["nvim-web-devicons"] = {}
    glyph, group = icons_mod.for_path("a.ts")
    eq(glyph, "", "devicon resolver is empty without a get_icon")
    eq(group, nil, "malformed devicons gives no group")
    package.loaded["nvim-web-devicons"] = nil
    glyph, group = icons_mod.for_path("a.ts")
    eq(glyph, "", "devicon resolver is empty without the plugin")
    eq(group, nil, "absent devicons gives no group")
  end

  -- pending lines: the spinner glyph advances with the frame.
  local pending_first = table.concat(render_mod.pending_lines(60, 1), "\n")
  local pending_second = table.concat(render_mod.pending_lines(60, 2), "\n")
  contains(pending_first, "waiting for the agent", "pending lines name the wait")
  eq(pending_first == pending_second, false, "pending spinner frame changes the glyph")
  local labelled_pending = table.concat(render_mod.pending_lines(60, 1, "opencode"), "\n")
  contains(labelled_pending, "via opencode — waiting", "pending lines name the delivery label")
end
