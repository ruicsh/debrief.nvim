-- Parse suite: tour schema, anchors, treesitter snap, meta, malformed input.
local tour_mod = require("debrief.tour")
local render_mod = require("debrief.render")

return function(H)
  local eq, contains = H.eq, H.contains
  -- parse: the documented schema, with line numbers as numbers.
  local fixtures = H.sample_tours()
  local root, parsed, err, bare, deleted_tour =
    fixtures.root, fixtures.parsed, fixtures.err, fixtures.bare, fixtures.deleted_tour
  eq(err, nil, "parse object err")
  parsed = assert(parsed)
  eq(parsed.title, "Auth refactor", "parse title")
  eq(#parsed.steps, 2, "parse step count")
  local first_step = assert(parsed.steps[1])
  eq(first_step.abs_path, "/repo/src/api.ts", "parse resolves against tour dir")
  eq(first_step.end_line, 20, "parse end_line")

  -- parse: only the documented object shape; alias spellings do not count.
  do
    local rejected, rejected_err = tour_mod.parse({
      { file = "a.lua", line = 7, why = "Bare step." },
    }, root, root .. "/.debrief.json")
    eq(rejected, nil, "parse bare array rejected")
    contains(rejected_err or "", "no steps", "parse bare array says why")
    rejected, rejected_err = tour_mod.parse({
      steps = { { path = "a.lua", line = 7, why = "Alias step." } },
    }, root, root .. "/.debrief.json")
    eq(rejected, nil, "parse path alias rejected")
    contains(rejected_err or "", "missing file", "parse path alias says why")
    rejected, rejected_err = tour_mod.parse({
      steps = { { file = "a.lua", line = "7", why = "String line." } },
    }, root, root .. "/.debrief.json")
    eq(rejected, nil, "parse numeric string line rejected")
    contains(rejected_err or "", "not a number", "parse numeric string line says why")
  end
  eq(bare.title, "Debrief", "parse default title")
  local bare_first = assert(bare.steps[1])
  local bare_second = assert(bare.steps[2])
  eq(bare_first.line, 7, "parse line kept")
  eq(bare_second.line, 9, "parse second line kept")
  eq(bare_second.end_line, 9, "parse end_line clamped to line")

  do
    -- parse: also annex entries resolve like main locations (defaults),
    -- without needing their own why.
    local also_tour = assert(tour_mod.parse({
      steps = {
        {
          file = "src/main.ts",
          line = 1,
          why = "Main change.",
          also = {
            { file = "test/main.test.ts", line = 2, end_line = 3 },
            { file = "docs/main.md" },
            { file = "gone.ts", line = 1, kind = "deleted" },
          },
        },
      },
    }, root, root .. "/.debrief.json"))
    local also_entries = assert(also_tour.steps[1]).also
    eq(#also_entries, 3, "parse also keeps every annex entry")
    eq(assert(also_entries[1]).abs_path, "/repo/test/main.test.ts", "parse also resolves against the root")
    eq(assert(also_entries[1]).line, 2, "parse also line")
    eq(assert(also_entries[1]).end_line, 3, "parse also end_line")
    eq(assert(also_entries[2]).line, 1, "parse also line defaults to 1")
    eq(assert(also_entries[2]).end_line, nil, "parse also end_line optional")
    eq(assert(also_entries[3]).kind, "deleted", "parse also keeps deleted kind")
    local single_also = tour_mod.parse({
      steps = { { file = "a.lua", line = 1, why = "x", also = { file = "b.lua", line = 4 } } },
    }, root, "/t.json")
    eq(single_also, nil, "parse also lone object rejected")
    local also_missing, also_missing_count, also_missing_set = tour_mod.missing_steps(also_tour)
    eq(also_missing_count, 3, "missing check counts main plus live also entries, never deleted")
    eq(also_missing[1], true, "missing check names the missing main step")
    eq(also_missing_set[1][1], true, "missing check names the missing also entry")
    eq(also_missing_set[1][2], true, "missing check names the second also entry")
    eq(also_missing_set[1][3], nil, "missing check never names a deleted also entry")

    local bad_also, bad_also_err = tour_mod.parse({
      steps = { { file = "a.lua", line = 1, why = "x", also = "b.lua" } },
    }, root, "/t.json")
    eq(bad_also, nil, "parse non-list also rejected")
    contains(bad_also_err, "step 1", "parse also error names the step")
    contains(bad_also_err, "also is not a list", "parse also error says why")
    local bad_also2, bad_also_err2 = tour_mod.parse({
      steps = { { file = "a.lua", line = 1, why = "x", also = { { line = 1 } } } },
    }, root, "/t.json")
    eq(bad_also2, nil, "parse also entry without file rejected")
    contains(bad_also_err2, "step 1 also 1", "parse also error names the entry")
    contains(bad_also_err2, "missing file", "parse also entry error says why")
    local bad_also3, bad_also_err3 = tour_mod.parse({
      steps = { { file = "a.lua", line = 1, why = "x", also = { { file = "b.lua", line = "soon" } } } },
    }, root, "/t.json")
    eq(bad_also3, nil, "parse also entry with non-number line rejected")
    contains(bad_also_err3, "not a number", "parse also line error says why")
  end

  do
    -- parse: an anchor (exact quoted code) resolves line/end_line on load,
    -- with the drifted numbers only as a proximity hint/fallback.
    local anchor_dir = vim.fn.tempname()
    vim.fn.mkdir(anchor_dir, "p")
    vim.fn.writefile({
      "alpha",
      "  beta   gamma",
      "delta",
      "repeat_me",
      "epsilon",
      "zeta",
      "repeat_me",
      "eta",
      "  total = compute_total(items) + tax",
      "theta",
      "first of pair",
      "second of pair",
      "iota",
    }, anchor_dir .. "/main.lua")
    local function anchor_tour(step)
      return assert(tour_mod.parse({ steps = { step } }, anchor_dir, anchor_dir .. "/t.json"))
    end
    local drifted = anchor_tour({ file = "main.lua", line = 1, anchor = "theta", why = "Drifted hint." })
    local drifted_step = assert(drifted.steps[1])
    eq(drifted_step.line, 10, "anchor resolves a drifted line to the quoted code")
    eq(drifted_step.end_line, nil, "single-line anchor gives no end_line")
    eq(drifted_step.anchor, "theta", "parse keeps the anchor")
    local pair = anchor_tour({
      file = "main.lua",
      line = 1,
      end_line = 3,
      anchor = "\n  first of pair\nsecond of pair  \n",
      why = "Pair.",
    })
    local pair_step = assert(pair.steps[1])
    eq(pair_step.line, 11, "multi-line anchor resolves to its first line")
    eq(pair_step.end_line, 13, "hinted block span shifts with the anchor")
    eq(pair_step.anchor, "first of pair\nsecond of pair", "anchor trims outer blank lines and space")
    -- The prompt's generic-first-line case: a bare `}` repeats, so the
    -- second line is what pins the occurrence; with no hinted end_line the
    -- anchor pair itself supplies it.
    vim.fn.writefile({ "}", "return 1", "}", "return 2", "}", "return 3" }, anchor_dir .. "/generic.lua")
    local generic = anchor_tour({ file = "generic.lua", line = 1, anchor = "}\nreturn 3", why = "Generic pair." })
    eq(assert(generic.steps[1]).line, 5, "two-line anchor disambiguates a generic first line")
    eq(assert(generic.steps[1]).end_line, 6, "two-line anchor supplies end_line when none is hinted")
    local clamped = anchor_tour({ file = "main.lua", line = 1, end_line = 99, anchor = "theta", why = "Clamp." })
    eq(assert(clamped.steps[1]).line, 10, "anchor with a long hinted span resolves its line")
    eq(assert(clamped.steps[1]).end_line, 13, "shifted end_line clamps to the file end")
    local duplicate = anchor_tour({ file = "main.lua", line = 6, anchor = "repeat_me", why = "Dup." })
    eq(assert(duplicate.steps[1]).line, 7, "duplicate anchor picks the occurrence nearest the hint")
    local fragment = anchor_tour({ file = "main.lua", line = 1, anchor = "compute_total(items)", why = "Frag." })
    eq(assert(fragment.steps[1]).line, 9, "substring anchor resolves inside its line")
    local spaced = anchor_tour({ file = "main.lua", line = 1, anchor = "beta   gamma", why = "Spaced." })
    eq(assert(spaced.steps[1]).line, 2, "anchor matching ignores indentation and spacing runs")
    local unmatched = anchor_tour({ file = "main.lua", line = 5, end_line = 6, anchor = "not in file", why = "Miss." })
    eq(assert(unmatched.steps[1]).line, 5, "unmatched anchor falls back to the hinted line")
    eq(assert(unmatched.steps[1]).end_line, 6, "unmatched anchor falls back to the hinted end_line")
    eq(drifted_step.anchor_hit, true, "locate.resolve records an anchor hit per location")
    eq(assert(unmatched.steps[1]).anchor_hit, false, "locate.resolve records an anchor miss per location")
    local junk = anchor_tour({ file = "main.lua", line = 3, anchor = 42, why = "Junk anchor." })
    eq(assert(junk.steps[1]).anchor, nil, "non-string anchor drops instead of failing the load")
    eq(assert(junk.steps[1]).line, 3, "junk anchor keeps the hinted line")
    eq(assert(junk.steps[1]).anchor_hit, nil, "no anchor records no hit or miss")
    local unreadable = anchor_tour({ file = "gone.lua", line = 3, anchor = "theta", why = "Gone file." })
    eq(assert(unreadable.steps[1]).anchor_hit, nil, "unreadable file records no anchor hit or miss")
    eq(assert(unreadable.validation).anchor_misses, 0, "unreadable file does not count as an anchor miss")
    local blank = anchor_tour({ file = "main.lua", line = 3, anchor = "  \n ", why = "Blank anchor." })
    eq(assert(blank.steps[1]).anchor, nil, "blank anchor drops instead of failing the load")
    local aliased = anchor_tour({ file = "main.lua", line = 1, snippet = "delta", why = "Alias." })
    eq(assert(aliased.steps[1]).line, 1, "snippet alias does not resolve like anchor")
    eq(assert(aliased.steps[1]).anchor, nil, "snippet alias stores no anchor")
    local annexed = assert(tour_mod.parse({
      steps = {
        {
          file = "main.lua",
          line = 1,
          why = "Main.",
          also = { { file = "main.lua", line = 1, anchor = "epsilon" } },
        },
      },
    }, anchor_dir, anchor_dir .. "/t.json"))
    eq(assert(assert(annexed.steps[1]).also[1]).line, 5, "also anchor resolves like a main anchor")
    local deleted_anchor = anchor_tour({
      file = "main.lua",
      line = 1,
      anchor = "theta",
      kind = "deleted",
      why = "Gone.",
    })
    eq(assert(deleted_anchor.steps[1]).line, 1, "deleted step never resolves its anchor")
    local renamed_anchor = anchor_tour({
      file = "main.lua",
      old_file = "old.lua",
      line = 1,
      anchor = "iota",
      kind = "renamed",
      why = "Moved.",
    })
    eq(assert(renamed_anchor.steps[1]).line, 13, "renamed step resolves its anchor in the new file")
    contains(table.concat(render_mod.lines(drifted, 40), "\n"), "main.lua:10", "hud shows the resolved line")
    -- validation: anchor hits/misses, blank why, and a duplicate resolved
    -- (file, line) are counted locally at parse; the tour still loads.
    local counted_tour = assert(tour_mod.parse({
      steps = {
        { file = "main.lua", line = 1, anchor = "theta", why = "Hit." },
        { file = "main.lua", line = 5, anchor = "not in file" },
        { file = "main.lua", line = 10, why = "Same resolved line as the hit." },
      },
    }, anchor_dir, anchor_dir .. "/t.json"))
    eq(assert(counted_tour.steps[1]).anchor_hit, true, "validation fixture first anchor hits")
    local counted_validation = assert(counted_tour.validation)
    eq(counted_validation.anchor_hits, 1, "validation counts anchor hits")
    eq(counted_validation.anchor_misses, 1, "validation counts anchor misses")
    eq(counted_validation.blank_why, 1, "validation counts blank-why steps")
    eq(counted_validation.duplicates, 1, "validation counts duplicate resolved locations")
    eq(counted_validation.uncovered_count, 0, "validation finds nothing uncovered outside a repository")
    eq(#counted_validation.uncovered, 0, "validation uncovered list is empty outside a repository")
    vim.fn.delete(anchor_dir, "rf")
  end

  do
    -- parse + treesitter: a resolved line on a block declaration snaps its
    -- end_line to the node's end when end_line is absent or wildly off;
    -- a close end_line counts as pinned, and mid-block lines never snap.
    -- `language.add` returns nil (no throw) for a missing parser on
    -- newer Neovim, so the guard checks the returned language, not pcall.
    local has_treesitter, has_rust = false, false
    if vim.treesitter ~= nil and vim.treesitter.language ~= nil and vim.treesitter.language.add ~= nil then
      local lua_ok, lua_lang = pcall(vim.treesitter.language.add, "lua")
      has_treesitter = lua_ok and lua_lang ~= nil
      local rust_ok, rust_lang = pcall(vim.treesitter.language.add, "rust")
      has_rust = rust_ok and rust_lang ~= nil
    end
    if has_treesitter then
      local snap_dir = vim.fn.tempname()
      vim.fn.mkdir(snap_dir, "p")
      vim.fn.writefile({
        "-- header",
        "local function compute(value)",
        "  if value then",
        "    return 1",
        "  end",
        "  return 2",
        "end",
        "local function other()",
        "  return 3",
        "end",
        "local plain = 1",
      }, snap_dir .. "/snap.lua")
      local function snap_tour(step)
        return assert(tour_mod.parse({ steps = { step } }, snap_dir, snap_dir .. "/t.json"))
      end
      local unpinned = snap_tour({ file = "snap.lua", line = 2, why = "Whole function." })
      eq(assert(unpinned.steps[1]).end_line, 7, "treesitter snap ends an unpinned function at its end")
      local drifted = snap_tour({
        file = "snap.lua",
        line = 1,
        end_line = 3,
        anchor = "local function compute(value)",
        why = "Drifted span.",
      })
      eq(assert(drifted.steps[1]).line, 2, "anchor resolves before the treesitter snap")
      eq(assert(drifted.steps[1]).end_line, 7, "treesitter snap fixes a wildly short end_line")
      local overshot = snap_tour({ file = "snap.lua", line = 2, end_line = 99, why = "Overshot." })
      eq(assert(overshot.steps[1]).end_line, 7, "treesitter snap fixes a wildly overshot end_line")
      local pinned = snap_tour({ file = "snap.lua", line = 2, end_line = 6, why = "Pinned close." })
      eq(assert(pinned.steps[1]).end_line, 6, "treesitter snap keeps a close pinned end_line")
      local inner_if = snap_tour({ file = "snap.lua", line = 3, why = "Inner if." })
      eq(assert(inner_if.steps[1]).end_line, 5, "treesitter snap ends an if block at its end")
      local middle = snap_tour({ file = "snap.lua", line = 4, end_line = 4, anchor = "return 1", why = "Mid." })
      eq(assert(middle.steps[1]).end_line, 4, "treesitter snap never fires mid-block")
      local gone = snap_tour({ file = "gone.lua", line = 2, why = "Missing file." })
      eq(assert(gone.steps[1]).end_line, nil, "missing file keeps its unpinned end_line")
      if has_rust then
        -- Rust spellings: `fn` is a `function_item` (suffix rule),
        -- `if` is an `if_expression` (exact block type), and the struct
        -- literal line is a `let_declaration` (suffix rule) wrapping the
        -- `struct_expression` — the declaration end is the snap target.
        vim.fn.writefile({
          "fn main() {",
          "  if true {",
          "    let a = 1;",
          "  }",
          "  let x = Foo {",
          "    a: 1,",
          "    b: 2,",
          "  };",
          "}",
        }, snap_dir .. "/main.rs")
        local rust_fn = snap_tour({ file = "main.rs", line = 1, why = "Rust fn." })
        eq(assert(rust_fn.steps[1]).end_line, 9, "treesitter snap ends a Rust function_item at its end")
        local rust_if = snap_tour({ file = "main.rs", line = 2, why = "Rust if." })
        eq(assert(rust_if.steps[1]).end_line, 4, "treesitter snap ends a Rust if_expression at its end")
        local rust_struct = snap_tour({ file = "main.rs", line = 5, why = "Struct literal." })
        eq(assert(rust_struct.steps[1]).end_line, 8, "treesitter snap ends a Rust let_declaration at its end")
      end
      vim.fn.delete(snap_dir, "rf")
    end
  end

  -- parse: timestamp/repo/branch/head are stamped from git at load, so a
  -- file's own copies never reach the stale check; junk stored meta is
  -- stamped over the same way. `base` is kept from the file (the viewer
  -- cannot derive the ref a round was diffed against). The fixture is a
  -- real repository with a commit, so the stamped branch/head are
  -- non-nil and a later commit must read as stale.
  local meta_repo = vim.fn.tempname()
  vim.fn.mkdir(meta_repo, "p")
  H.run_git({ "git", "init", "-q", "-b", "main", meta_repo })
  H.run_git({
    "git",
    "-C",
    meta_repo,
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
  local meta_root = assert(tour_mod.git_root(meta_repo))
  local meta_tour = assert(tour_mod.parse({
    timestamp = 1730000000,
    repo = "/elsewhere",
    branch = "feat/test",
    head = "abc1234",
    base = "main",
    steps = { { file = "a.lua", line = 1, why = "Meta step." } },
  }, meta_root, "/store/tour.json"))
  eq(meta_tour.timestamp == 1730000000, false, "parse stamps timestamp at load, ignoring the stored copy")
  eq(type(meta_tour.timestamp), "number", "parse stamps a numeric timestamp")
  eq(meta_tour.repo, meta_root, "parse stamps repo from the resolution root")
  eq(meta_tour.branch, "main", "parse stamps branch from git, ignoring the stored copy")
  eq(meta_tour.head, tour_mod.head_of(meta_root), "parse stamps head from git, ignoring the stored copy")
  eq(meta_tour.head ~= nil, true, "parse stamps a non-nil head inside a repository")
  eq(meta_tour.base, "main", "parse keeps the stored base")
  local junk_meta = assert(tour_mod.parse({
    timestamp = "1730000000",
    HEAD = "abc1234",
    steps = { { file = "a.lua", line = 1, why = "Junk meta step." } },
  }, meta_root, "/t.json"))
  eq(type(junk_meta.timestamp), "number", "parse stamps timestamp over string junk")
  eq(junk_meta.head, tour_mod.head_of(meta_root), "parse stamps head over junk meta, HEAD alias ignored")
  eq(junk_meta.repo, meta_root, "parse repo defaults to the resolution root")
  eq(tour_mod.stale_reason(meta_tour), nil, "a freshly stamped tour is not stale")
  H.run_git({
    "git",
    "-C",
    meta_repo,
    "-c",
    "user.email=t@example.com",
    "-c",
    "user.name=t",
    "commit",
    "-q",
    "--allow-empty",
    "-m",
    "second",
  })
  contains(tour_mod.stale_reason(meta_tour) or "", "head changed", "stale check sees a commit after the stamp")
  vim.fn.delete(meta_repo, "rf")

  -- parse: a deleted step keeps its kind, is never missing, and a literal
  -- % in a path is not expanded. Only `kind` names the role.
  eq(assert(deleted_tour.steps[1]).kind, "deleted", "parse keeps deleted kind")
  eq(assert(deleted_tour.steps[2]).kind, nil, "parse ignores the status alias")
  local _, deleted_missing = tour_mod.missing_steps(deleted_tour)
  eq(deleted_missing, 1, "only the canonical deleted step is never missing")
  local literal_tour = assert(tour_mod.parse({
    steps = { { file = "~/x/%s.ts", line = 1, why = "Literal percent." } },
  }, root, root .. "/.debrief.json"))
  eq(
    assert(literal_tour.steps[1]).abs_path,
    vim.fs.normalize(vim.fn.expand("~") .. "/x/%s.ts"),
    "step path expands only leading ~"
  )

  -- parse: malformed tours fail with the step named, never a partial tour.
  local bad, bad_err = tour_mod.parse({ steps = { { line = 1, why = "x" } } }, root, "/t.json")
  eq(bad, nil, "parse missing file rejected")
  contains(bad_err, "step 1", "parse missing file names the step")
  contains(bad_err, "missing file", "parse missing file says why")
  local bad2, bad_err2 = tour_mod.parse({ steps = { { file = "a.lua", line = "soon", why = "x" } } }, root, "/t.json")
  eq(bad2, nil, "parse non-number line rejected")
  contains(bad_err2, "not a number", "parse non-number line says why")
  local bad3, bad_err3 = tour_mod.parse({ steps = {} }, root, "/t.json")
  eq(bad3, nil, "parse empty steps rejected")
  contains(bad_err3, "no steps", "parse empty steps says why")

  -- parse: one step without a why loads with a blank why instead of
  -- rejecting the whole tour; a junk why loads blank and no alias rescues it.
  bad = assert(tour_mod.parse({ steps = { { file = "a.lua", line = 1 } } }, root, "/t.json"))
  eq(assert(bad.steps[1]).why, "", "parse missing why loads with blank why")
  bad = assert(
    tour_mod.parse({ steps = { { file = "a.lua", line = 1, why = vim.NIL, reason = "Because." } } }, root, "/t.json")
  )
  eq(assert(bad.steps[1]).why, "", "parse null why loads blank, reason ignored")
  bad =
    assert(tour_mod.parse({ steps = { { file = "a.lua", line = 1, why = 42, reason = "Because." } } }, root, "/t.json"))
  eq(assert(bad.steps[1]).why, "", "parse junk why loads blank, reason ignored")
end
