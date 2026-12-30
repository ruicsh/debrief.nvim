-- Golden rounds suite: representative rounds kept as reproducible fixtures
-- (small, refactor, rename/delete, diff over 300 lines), each with the tour
-- an ideal agent writes for it. Scoring reuses the item-1 instrumentation:
-- tour.validation (anchor hits/misses, blank why, duplicates) plus the HUD
-- uncovered remainder (prompt.changed_paths minus tour.covered_paths, as
-- computed in hud.lua). The substring tests in suite_prompt measure prompt
-- shape; this suite measures tour semantics through the real parse/anchor
-- pipeline against the round's files on disk. Score lines print per round.
local prompt_mod = require("debrief.prompt")
local tour_mod = require("debrief.tour")

return function(H)
  local eq = H.eq
  local run_git = H.run_git

  local function new_repo()
    local repo = vim.fn.tempname()
    vim.fn.mkdir(repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", repo })
    return repo
  end

  local function commit_all(repo, message)
    run_git({ "git", "-C", repo, "add", "." })
    run_git({
      "git",
      "-C",
      repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      message,
    })
  end

  local function write_file(repo, path, lines)
    local parent = path:match("^(.+)/[^/]+$")
    if parent then
      vim.fn.mkdir(repo .. "/" .. parent, "p")
    end
    vim.fn.writefile(lines, repo .. "/" .. path)
  end

  -- Anchor hit rate is hits over attempts (hits + misses); locations with
  -- no anchor attempted (deleted steps) count in neither.
  local function score_round(name, tour_data, root, expected)
    local tour = assert(tour_mod.parse(tour_data, root, root .. "/.debrief.json"))
    local parsed_validation = assert(tour.validation)
    local covered = tour_mod.covered_paths(tour, root)
    local uncovered = {}
    for _, path in ipairs(prompt_mod.changed_paths(root, tour.base)) do
      if not covered[path] then
        uncovered[#uncovered + 1] = path
      end
    end
    local attempted = parsed_validation.anchor_hits + parsed_validation.anchor_misses
    local rate = attempted > 0 and parsed_validation.anchor_hits / attempted or 1
    print(
      string.format(
        "golden %-14s steps=%d anchor_hit_rate=%.2f (%d/%d) uncovered=%d blank_why=%d duplicates=%d",
        name,
        #tour.steps,
        rate,
        parsed_validation.anchor_hits,
        attempted,
        #uncovered,
        parsed_validation.blank_why,
        parsed_validation.duplicates
      )
    )
    eq(#tour.steps, expected.steps, name .. ": step count")
    eq(parsed_validation.anchor_hits, expected.hits, name .. ": anchor hits")
    eq(parsed_validation.anchor_misses, 0, name .. ": anchor misses")
    eq(rate, 1, name .. ": anchor hit rate")
    eq(#uncovered, 0, name .. ": uncovered files")
    eq(parsed_validation.blank_why, 0, name .. ": blank why count")
    eq(parsed_validation.duplicates, 0, name .. ": duplicate locations")
  end

  -- Small: one behavior added to one file, its test folded in as also.
  -- The entry step's hinted line drifts by one; the anchor lands it.
  do
    local repo = new_repo()
    write_file(repo, "app.lua", {
      "local function greet(name)",
      '  return "hello " .. name',
      "end",
      "",
      "local function main()",
      '  return greet("world")',
      "end",
      "",
      "return main",
    })
    write_file(repo, "tests/test_app.lua", {
      "local main = dofile('app.lua')",
      "",
      "local function test_main()",
      "  return main() == 'hello world'",
      "end",
      "",
      "return test_main",
    })
    commit_all(repo, "initial")
    write_file(repo, "app.lua", {
      "local function greet(name)",
      '  return "hello " .. name',
      "end",
      "",
      "local function shout(name)",
      "  return greet(name):upper()",
      "end",
      "",
      "local function main()",
      '  return shout("world")',
      "end",
      "",
      "return main",
    })
    write_file(repo, "tests/test_app.lua", {
      "local main = dofile('app.lua')",
      "",
      "local function test_main()",
      "  return main() == 'HELLO WORLD'",
      "end",
      "",
      "local function test_shout()",
      "  return main():find('HELLO') ~= nil",
      "end",
      "",
      "return test_shout",
    })
    score_round("small", {
      title = "Shout through the entry point",
      summary = "main now routes through a new shout helper that uppercases the greeting.",
      steps = {
        {
          file = "app.lua",
          kind = "entry",
          anchor = "local function main()",
          line = 10,
          why = "Entry point: main now calls shout so the greeting is uppercased.",
        },
        {
          file = "app.lua",
          kind = "core",
          anchor = "local function shout(name)",
          line = 5,
          why = "Core logic: shout uppercases greet's result in one place; its tests are folded in as also entries.",
          also = {
            { file = "tests/test_app.lua", anchor = "local function test_shout()", line = 7 },
          },
        },
      },
    }, repo, { steps = 2, hits = 3 })
    vim.fn.delete(repo, "rf")
  end

  -- Refactor: logic moves calc -> engine, the caller follows, calc stays
  -- as a compat shim, tests move with the logic.
  do
    local repo = new_repo()
    write_file(repo, "src/main.lua", {
      'local calc = require("src.calc")',
      "",
      "local function main()",
      "  return calc.compute(2, 3)",
      "end",
      "",
      "return main",
    })
    write_file(repo, "src/calc.lua", {
      "local function compute(a, b)",
      "  local total = a + b",
      "  return total * 2",
      "end",
      "",
      "return { compute = compute }",
    })
    write_file(repo, "tests/test_calc.lua", {
      'local calc = require("src.calc")',
      "",
      "local function test_compute()",
      "  return calc.compute(2, 3) == 10",
      "end",
      "",
      "return test_compute",
    })
    commit_all(repo, "initial")
    write_file(repo, "src/engine.lua", {
      "local function evaluate(a, b)",
      "  local total = a + b",
      "  return total * 2",
      "end",
      "",
      "return { evaluate = evaluate }",
    })
    write_file(repo, "src/calc.lua", {
      'local engine = require("src.engine")',
      "",
      "return { compute = engine.evaluate }",
    })
    write_file(repo, "src/main.lua", {
      'local engine = require("src.engine")',
      "",
      "local function main()",
      "  return engine.evaluate(2, 3)",
      "end",
      "",
      "return main",
    })
    write_file(repo, "tests/test_calc.lua", {
      'local engine = require("src.engine")',
      "",
      "local function test_compute()",
      "  return engine.evaluate(2, 3) == 10",
      "end",
      "",
      "return test_compute",
    })
    score_round("refactor", {
      title = "Move compute into engine",
      summary = "The arithmetic moved from calc into engine; calc remains as a compat shim.",
      steps = {
        {
          file = "src/main.lua",
          kind = "entry",
          anchor = "local function main()",
          line = 4,
          why = "Entry point: main now calls engine directly instead of calc.",
        },
        {
          file = "src/engine.lua",
          kind = "core",
          anchor = "local function evaluate(a, b)",
          line = 1,
          why = "Core logic: evaluate is compute under its new name, moved so calc no longer owns the arithmetic; its tests are folded in as also entries.",
          also = {
            { file = "tests/test_calc.lua", anchor = "local function test_compute()", line = 3 },
          },
        },
        {
          file = "src/calc.lua",
          kind = "support",
          anchor = "return { compute = engine.evaluate }",
          line = 3,
          why = "Support: calc re-exports evaluate as compute so existing callers keep working.",
        },
      },
    }, repo, { steps = 3, hits = 4 })
    vim.fn.delete(repo, "rf")
  end

  -- Rename/delete: a staged rename pair plus a removed file. The deleted
  -- step attempts no anchor; the rename covers both paths.
  do
    local repo = new_repo()
    write_file(repo, "main.lua", {
      'local label = require("old_name")',
      "",
      "local function main()",
      "  return label()",
      "end",
      "",
      "return main",
    })
    write_file(repo, "old_name.lua", {
      "local function old_label()",
      '  return "old"',
      "end",
      "",
      "return old_label",
    })
    write_file(repo, "gone.lua", {
      "local function obsolete()",
      "  return true",
      "end",
      "",
      "return obsolete",
    })
    commit_all(repo, "initial")
    run_git({ "git", "-C", repo, "mv", "old_name.lua", "new_name.lua" })
    write_file(repo, "new_name.lua", {
      "local function new_label()",
      '  return "new"',
      "end",
      "",
      "return new_label",
    })
    run_git({ "git", "-C", repo, "add", "new_name.lua" })
    vim.fn.delete(repo .. "/gone.lua")
    write_file(repo, "main.lua", {
      'local label = require("new_name")',
      "",
      "local function main()",
      "  return label()",
      "end",
      "",
      "return main",
    })
    score_round("rename-delete", {
      title = "Rename label module, drop obsolete",
      summary = "old_name became new_name and the unused gone module was removed.",
      steps = {
        {
          file = "main.lua",
          kind = "entry",
          anchor = "local function main()",
          line = 3,
          why = "Entry point: main now requires the renamed module.",
        },
        {
          file = "new_name.lua",
          old_file = "old_name.lua",
          kind = "renamed",
          anchor = "local function new_label()",
          line = 1,
          why = "Renamed: old_name.lua moved to new_name.lua with a matching function rename.",
        },
        {
          file = "gone.lua",
          kind = "deleted",
          why = "Deleted: the obsolete module had no remaining callers.",
        },
      },
    }, repo, { steps = 3, hits = 2 })
    vim.fn.delete(repo, "rf")
  end

  -- Large: a generated-file round over 300 inserted lines. Ten section
  -- steps (each hinted three lines low, anchor lands it) plus util, with
  -- the test annexed to util. Still inside the 15-step prompt target.
  do
    local repo = new_repo()
    write_file(repo, "src/big.lua", {
      "-- big module: one generated section per feature flag",
      "local function section_0()",
      "  return 0",
      "end",
    })
    write_file(repo, "src/util.lua", {
      "local function trim(s)",
      "  return (s:gsub('^%s+', ''))",
      "end",
      "",
      "return { trim = trim }",
    })
    write_file(repo, "tests/test_big.lua", {
      "local function test_trim()",
      "  return true",
      "end",
      "",
      "return test_trim",
    })
    commit_all(repo, "initial")

    local big_lines = {
      "-- big module: one generated section per feature flag",
      "local function section_0()",
      "  return 0",
      "end",
    }
    for i = 1, 80 do
      big_lines[#big_lines + 1] = "local function section_" .. i .. "()"
      big_lines[#big_lines + 1] = "  return " .. i
      big_lines[#big_lines + 1] = "end"
      big_lines[#big_lines + 1] = ""
    end
    write_file(repo, "src/big.lua", big_lines)
    write_file(repo, "src/util.lua", {
      "local function trim(s)",
      "  return (s:gsub('^%s+', ''))",
      "end",
      "",
      "local function pad(s)",
      "  return ' ' .. trim(s)",
      "end",
      "",
      "return { trim = trim, pad = pad }",
    })
    write_file(repo, "tests/test_big.lua", {
      "local function test_trim()",
      "  return true",
      "end",
      "",
      "local function test_pad()",
      "  return true",
      "end",
      "",
      "return test_pad",
    })

    local stat = table.concat(vim.fn.systemlist({ "git", "-C", repo, "diff", "--shortstat", "HEAD" }), " ")
    eq(vim.v.shell_error, 0, "large: shortstat succeeds")
    local insertions = tonumber(stat:match("(%d+) insertion")) or 0
    local deletions = tonumber(stat:match("(%d+) deletion")) or 0
    eq(insertions + deletions > 300, true, "large: round diff exceeds 300 lines")

    local steps = {}
    for i = 1, 73, 8 do
      local first_line = 5 + (i - 1) * 4
      steps[#steps + 1] = {
        file = "src/big.lua",
        kind = "core",
        anchor = "local function section_" .. i .. "()",
        line = first_line + 3,
        why = string.format("Sections %d-%d: generated handlers added for the new feature flags.", i, i + 7),
      }
    end
    steps[#steps + 1] = {
      file = "src/util.lua",
      kind = "support",
      anchor = "local function pad(s)",
      line = 5,
      why = "Support: pad builds on trim for the section labels; its tests are folded in as also entries.",
      also = {
        { file = "tests/test_big.lua", anchor = "local function test_pad()", line = 5 },
      },
    }
    score_round("large", {
      title = "Generate eighty section handlers",
      summary = "Eighty generated section handlers landed in big.lua, with a small util helper beside them.",
      steps = steps,
    }, repo, { steps = 11, hits = 12 })
    vim.fn.delete(repo, "rf")
  end
end
