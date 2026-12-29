-- Setup suite: option validation, debug logging, highlight groups.
-- Returns the debrief module for suite_hud.
local tour_mod = require("debrief.tour")
local agent_mod = require("debrief.agent")

return function(H)
  local eq, contains = H.eq, H.contains
  -- opts.agent.tool names the direct adapter: accepted without a warning.
  local warnings = {}
  local orig_notify = vim.notify
  vim.notify = function(msg)
    table.insert(warnings, msg)
  end
  require("debrief").setup({ agent = { tool = "opencode", model = "test-model-1" } })
  eq(#warnings, 0, "agent option accepted without unknown-option warning")
  eq(agent_mod.resolve_agent(), "opencode", "agent option names the adapter")
  warnings = {}
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ agent = { timeout = "soon" } })
  contains(table.concat(warnings, "\n"), "agent.timeout", "non-number agent timeout warns by name")
  warnings = {}
  require("debrief").setup({ agent = { timeout = 30 } })
  eq(#warnings, 0, "numeric agent timeout accepted without warning")
  warnings = {}
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ request = { diff_lines = "many" } })
  contains(table.concat(warnings, "\n"), "request.diff_lines", "non-number diff_lines warns by name")
  warnings = {}
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ request = { diff_lines = 0 } })
  contains(table.concat(warnings, "\n"), "request.diff_lines", "zero diff_lines warns by name")
  warnings = {}
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ request = { diff_lines = 2.5 } })
  contains(table.concat(warnings, "\n"), "request.diff_lines", "fractional diff_lines warns by name")
  warnings = {}
  require("debrief").setup({ request = { diff_lines = 250 } })
  eq(#warnings, 0, "numeric diff_lines accepted without warning")
  warnings = {}
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ agent = { tool = "opencode" }, sidekick = { tool = "claude" } })
  contains(table.concat(warnings, "\n"), "Unknown debrief option(s): sidekick", "sidekick option warns as unknown")
  eq(agent_mod.resolve_agent(), "opencode", "sidekick option does not override agent")
  vim.notify = orig_notify
  eq(agent_mod.agent_scope("nosuchagent"), nil, "unknown agent has no permission scope")
  contains(agent_mod.agent_scope("copilot") or "", "write(tour file)", "copilot scope names the narrowed grant")
  eq((agent_mod.agent_scope("opencode") or ""):find("--auto", 1, true), nil, "opencode scope names no auto grant")
  contains(agent_mod.agent_scope("claude") or "", "git diff/status", "claude scope names the git grant")
  contains(agent_mod.agent_scope("claude") or "", "Edit(tour file)", "claude scope names the tour edit grant")
  contains(agent_mod.agent_scope("grok") or "", "Edit(tour file)", "grok scope names the tour edit grant")
  contains(agent_mod.agent_scope("kiro") or "", "no path scope", "kiro scope names the unscoped trust grant")
  contains(agent_mod.agent_scope("qwen") or "", "Edit(tour file)", "qwen scope names the tour edit grant")
  contains(agent_mod.agent_scope("goose") or "", "smart_approve", "goose scope names the smart_approve mode")
  contains(agent_mod.agent_scope("muse") or "", "sandbox on", "muse scope names the sandbox-on grant")
  contains(agent_mod.agent_scope("pi") or "", "no sandbox", "pi scope names the missing sandbox")

  -- a non-string path warns and keeps the previously configured path.
  local before_path = tour_mod.default_path()
  warnings = {}
  vim.notify = function(msg)
    table.insert(warnings, msg)
  end
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ path = 42 })
  vim.notify = orig_notify
  contains(warnings[1] or "", "path must be a string", "non-string path warns by name")
  eq(tour_mod.default_path(), before_path, "non-string path keeps previous path")

  -- malformed option shapes warn by name instead of throwing or being ignored.
  warnings = {}
  vim.notify = function(msg)
    table.insert(warnings, msg)
  end
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ hud = "top_right" })
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ agent = "claude" })
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ hud = { width = 2, position = "middle" } })
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ hud = { devicons = "yes" } })
  vim.notify = orig_notify
  eq(#warnings >= 3, true, "malformed hud/agent options warn instead of throwing")
  local all_warnings = table.concat(warnings, "\n")
  contains(all_warnings, "hud must be a table", "string hud warns as a table")
  contains(all_warnings, "agent must be a table", "string agent warns as a table")
  contains(all_warnings, "hud.position", "bad hud position warns by name")
  contains(all_warnings, "hud.width", "bad hud width warns by name")
  contains(all_warnings, "hud.devicons", "non-boolean hud.devicons warns by name")

  -- setup validates a copy: the caller's opts table is never mutated.
  local caller_opts = { hud = { width = 2 }, agent = { tool = 123 }, request = { base = "--evil" } }
  warnings = {}
  vim.notify = function(msg)
    table.insert(warnings, msg)
  end
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup(caller_opts)
  vim.notify = orig_notify
  eq(caller_opts.hud.width, 2, "setup does not mutate caller hud opts")
  eq(caller_opts.agent.tool, 123, "setup does not mutate caller agent opts")
  eq(caller_opts.request.base, "--evil", "setup does not mutate caller request opts")
  contains(table.concat(warnings, "\n"), "request.base", "option-shaped request.base warns by name")

  -- opts.debug: a boolean switch for diagnostic lines in :messages.
  -- Debug lines bypass vim.notify (here: a captured stub) and `silent`;
  -- a non-boolean debug warns by name and stays off.
  warnings = {}
  vim.notify = function(msg)
    table.insert(warnings, msg)
  end
  require("debrief").setup({ debug = true, silent = true })
  vim.notify = orig_notify
  eq(#warnings, 0, "debug option accepted without unknown-option warning")
  eq(require("debrief.notify").debug_enabled(), true, "debug option switches logging on")
  require("debrief.notify").debug("debug-marker-on")
  local messages = vim.api.nvim_exec2("messages", { output = true }).output
  contains(messages, "[debrief] debug-marker-on", "debug line lands in :messages even when silent")
  eq(
    messages:find("%[%d%d:%d%d:%d%d%.%d%d%d%] %[debrief%] debug%-marker%-on") ~= nil,
    true,
    "debug line carries an HH:MM:SS.mmm timestamp"
  )
  require("debrief")._command({ "path" })
  messages = vim.api.nvim_exec2("messages", { output = true }).output
  contains(messages, "command: path", "commands log to :messages when debug is on")
  warnings = {}
  vim.notify = function(msg)
    table.insert(warnings, msg)
  end
  ---@diagnostic disable-next-line: param-type-mismatch
  require("debrief").setup({ debug = "yes" })
  vim.notify = orig_notify
  contains(warnings[1] or "", "debug must be a boolean", "non-boolean debug warns by name")
  eq(require("debrief.notify").debug_enabled(), false, "non-boolean debug stays off")
  require("debrief.notify").debug("debug-marker-off")
  messages = vim.api.nvim_exec2("messages", { output = true }).output
  eq(messages:find("debug-marker-off", 1, true), nil, "no debug lines in :messages while debug is off")

  local sent
  require("debrief").setup({
    request = {
      sink = function(text_in, done)
        sent = text_in
        done(true)
      end,
    },
  })
  require("debrief").request()
  contains(sent, ".debrief.json", "request sink receives the prompt")

  local ar = require("debrief")

  -- highlights: DebriefLine is background-only, so a Visual foreground
  -- cannot flatten syntax colors on the step's lines (see init.lua).
  local line_hl = vim.api.nvim_get_hl(0, { name = "DebriefLine", link = false })
  eq(line_hl.fg, nil, "DebriefLine has no foreground by default")
  eq(line_hl.ctermfg, nil, "DebriefLine has no cterm foreground by default")
  eq(type(line_hl.bg), "number", "DebriefLine has a background by default")

  local current_hl = vim.api.nvim_get_hl(0, { name = "DebriefCurrent", link = false })
  eq(current_hl.fg, nil, "DebriefCurrent has no foreground by default")
  eq(type(current_hl.bg), "number", "DebriefCurrent has a background by default")
  eq(current_hl.bg, line_hl.bg, "DebriefCurrent shares the DebriefLine background")

  local title_link = vim.api.nvim_get_hl(0, { name = "DebriefTitle", link = true })
  eq(title_link.link, "Function", "DebriefTitle links to Function by default")
  local title_hl = vim.api.nvim_get_hl(0, { name = "DebriefTitle", link = false })
  local function_hl = vim.api.nvim_get_hl(0, { name = "Function", link = false })
  eq(title_hl.fg, function_hl.fg, "DebriefTitle takes the Function foreground")
  local dim_title_link = vim.api.nvim_get_hl(0, { name = "DebriefTitleDim", link = true })
  eq(dim_title_link.link, "Comment", "DebriefTitleDim links to Comment by default")
  local visited_link = vim.api.nvim_get_hl(0, { name = "DebriefVisited", link = true })
  eq(visited_link.link, "Comment", "DebriefVisited links to Comment by default")
  local why_link = vim.api.nvim_get_hl(0, { name = "DebriefWhy", link = true })
  eq(why_link.link, "Comment", "DebriefWhy links to Comment by default")
  local file_link = vim.api.nvim_get_hl(0, { name = "DebriefFile", link = true })
  eq(file_link.link, "Directory", "DebriefFile links to Directory by default")
  local file_hl = vim.api.nvim_get_hl(0, { name = "DebriefFile", link = false })
  local directory_hl = vim.api.nvim_get_hl(0, { name = "Directory", link = false })
  eq(file_hl.fg, directory_hl.fg, "DebriefFile takes the Directory foreground")
  do
    local line_range_link = vim.api.nvim_get_hl(0, { name = "DebriefLineRange", link = true })
    eq(line_range_link.link, "Comment", "DebriefLineRange links to Comment by default")
    local line_range_hl = vim.api.nvim_get_hl(0, { name = "DebriefLineRange", link = false })
    local comment_hl = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
    eq(line_range_hl.fg, comment_hl.fg, "DebriefLineRange takes the Comment foreground")
    eq(
      vim.api.nvim_get_hl(0, { name = "DebriefAlsoFile", link = true }).link,
      "Comment",
      "DebriefAlsoFile links to Comment by default"
    )
    eq(
      vim.api.nvim_get_hl(0, { name = "DebriefStatus", link = true }).link,
      "Comment",
      "DebriefStatus links to Comment by default (dim like DebriefLineRange)"
    )
  end

  vim.api.nvim_set_hl(0, "Visual", { fg = 0xff0000, bg = 0x646464 })
  vim.cmd("highlight clear DebriefLine")
  vim.cmd("highlight clear DebriefCurrent")
  vim.cmd("highlight clear DebriefTitle")
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  local custom_line_hl = vim.api.nvim_get_hl(0, { name = "DebriefLine", link = false })
  eq(custom_line_hl.fg, nil, "DebriefLine gains no foreground from a Visual fg")
  eq(custom_line_hl.ctermfg, nil, "DebriefLine gains no cterm foreground from a Visual fg")
  eq(type(custom_line_hl.bg), "number", "ColorScheme redefines DebriefLine background")
  local custom_current_hl = vim.api.nvim_get_hl(0, { name = "DebriefCurrent", link = false })
  eq(custom_current_hl.fg, nil, "DebriefCurrent gains no foreground from a Visual fg")
  eq(custom_line_hl.bg, 0x646464, "ColorScheme redefines DebriefLine with the raw Visual background")
  eq(custom_current_hl.bg, custom_line_hl.bg, "ColorScheme redefines DebriefCurrent with the DebriefLine background")

  -- a Visual with no background falls back to its foreground.
  vim.api.nvim_set_hl(0, "Visual", { fg = 0x112233 })
  vim.cmd("highlight clear DebriefLine")
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  local fg_only_hl = vim.api.nvim_get_hl(0, { name = "DebriefLine", link = false })
  eq(fg_only_hl.bg, 0x112233, "Visual without bg falls back to fg as bg")

  local custom_title_link = vim.api.nvim_get_hl(0, { name = "DebriefTitle", link = true })
  eq(custom_title_link.link, "Function", "ColorScheme redefines DebriefTitle as a Function link")
  vim.cmd("colorscheme default")
  return ar
end
