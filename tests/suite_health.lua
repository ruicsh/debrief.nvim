-- Health suite: git-optional degradation, health-check reporting.
local tour_mod = require("debrief.tour")
local prompt_mod = require("debrief.prompt")
local agent_mod = require("debrief.agent")

return function(H)
  local eq, contains = H.eq, H.contains
  -- git is optional: with no git in PATH, lookups degrade instead of throwing.
  local orig_path = vim.env.PATH
  vim.env.PATH = "/nonexistent"
  eq(tour_mod.git_root(vim.fn.getcwd()), nil, "git_root is nil without git")
  local ok_build = pcall(prompt_mod.build, "/tmp/x.json", vim.fn.getcwd())
  eq(ok_build, true, "prompt build tolerates missing git")
  vim.env.PATH = orig_path

  -- health: no error entries with nothing installed but Neovim itself.
  local sections, errors, ok_msgs = {}, 0, {}
  local stub = {
    start = function(name)
      table.insert(sections, name)
    end,
    ok = function(msg)
      table.insert(ok_msgs, msg)
    end,
    warn = function() end,
    info = function() end,
    error = function()
      errors = errors + 1
    end,
  }
  require("debrief.health").check(stub)
  eq(#sections, 4, "health reports four sections")
  eq(errors, 0, "health has no errors in a bare setup")

  -- health: a configured agent CLI missing from PATH warns instead of OK.
  sections, errors, ok_msgs = {}, 0, {}
  agent_mod.setup({ agent = "antigravity" })
  local health_path = vim.env.PATH
  vim.env.PATH = "/nonexistent"
  require("debrief.health").check(stub)
  vim.env.PATH = health_path
  agent_mod.setup({})
  prompt_mod.setup({})
  eq(errors, 0, "missing agent CLI is not a health error")
  local antigravity_ok = false
  for _, msg in ipairs(ok_msgs) do
    if msg:find("antigravity", 1, true) then
      antigravity_ok = true
    end
  end
  eq(antigravity_ok, false, "missing configured agent CLI is not reported OK")

  -- health: an installed explicit-only adapter (no agent.tool pinned)
  -- warns to pin it instead of claiming no supported CLI exists.
  do
    local only_bin = vim.fn.tempname()
    vim.fn.mkdir(only_bin, "p")
    -- Windows finds executables through PATHEXT, so the shim needs a
    -- recognized extension there; POSIX uses the extensionless name.
    local copilot_name = vim.fn.has("win32") == 1 and "copilot.cmd" or "copilot"
    vim.fn.writefile({ "#!/bin/sh", "exit 0" }, only_bin .. "/" .. copilot_name)
    vim.fn.setfperm(only_bin .. "/" .. copilot_name, "rwxr-xr-x")
    local explicit_warns, explicit_errors = {}, 0
    local explicit_stub = {
      start = function() end,
      ok = function() end,
      warn = function(msg)
        table.insert(explicit_warns, msg)
      end,
      info = function() end,
      error = function()
        explicit_errors = explicit_errors + 1
      end,
    }
    agent_mod.setup({})
    local explicit_path = vim.env.PATH
    vim.env.PATH = only_bin
    require("debrief.health").check(explicit_stub)
    vim.env.PATH = explicit_path
    eq(explicit_errors, 0, "explicit-only agent CLI is not a health error")
    contains(table.concat(explicit_warns, "\n"), "copilot", "health names the installed explicit-only adapter")
    contains(table.concat(explicit_warns, "\n"), "explicit-only", "health warns the adapter is explicit-only")
  end

  -- health: an installed nvim-web-devicons reports OK (optional), and
  -- removing it is info, never an error.
  sections, errors, ok_msgs = {}, 0, {}
  package.loaded["nvim-web-devicons"] = {}
  require("debrief.health").check(stub)
  package.loaded["nvim-web-devicons"] = nil
  local devicons_ok = false
  for _, msg in ipairs(ok_msgs) do
    if msg:find("nvim-web-devicons", 1, true) then
      devicons_ok = true
    end
  end
  eq(devicons_ok, true, "installed devicons is reported OK")
  eq(errors, 0, "devicons health is never an error")
end
