-- Run with `just test` (nvim --headless -u NONE --noplugin -l tests/test_debrief.lua).
-- Suites live in tests/suite_*.lua and run in this process, in this
-- order: they share Neovim state (setup, PATH, HUD, watched tour) by
-- design. Run from the repo root, as justfile/CI do.
vim.opt.rtp:append(vim.fn.getcwd())

local H = assert(dofile("tests/helpers.lua"))

local function main()
  H.setup_clipboard()
  H.suite("suite_parse")(H)
  H.suite("suite_render")(H)
  H.suite("suite_store")(H)
  H.suite("suite_prompt")(H)
  H.suite("suite_golden")(H)
  H.suite("suite_agent")(H)
  local ar = H.suite("suite_setup")(H)
  local hud_ctx = H.suite("suite_hud_walk")(H, ar)
  H.suite("suite_hud_request")(H, hud_ctx)
  H.suite("suite_hud_status")(H, hud_ctx)
  H.suite("suite_read")(H)
  H.suite("suite_health")(H)
  print(string.format("debrief tests: OK (%d checks)", H.checks))
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  io.stderr:write("debrief tests failed: " .. tostring(err) .. "\n")
  os.exit(1)
end
os.exit(0)
