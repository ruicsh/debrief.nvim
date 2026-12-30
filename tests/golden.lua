-- Standalone golden-rounds measurement: `just golden` (nvim --headless
-- -u NONE --noplugin -l tests/golden.lua). Runs only suite_golden, which
-- prints one score line per round (steps, anchor hit rate, uncovered
-- files, blank why, step duplicates). Run from the repo root.
vim.opt.rtp:append(vim.fn.getcwd())

local H = assert(dofile("tests/helpers.lua"))

local function main()
  H.suite("suite_golden")(H)
  print(string.format("golden rounds: OK (%d checks)", H.checks))
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  io.stderr:write("golden rounds failed: " .. tostring(err) .. "\n")
  os.exit(1)
end
os.exit(0)
