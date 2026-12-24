---`:checkhealth debrief` — report the versions and pieces debrief
---reads. Everything past Neovim itself is optional: a tour file works with
---no git and no agent CLI, and the request prompt falls back to the clipboard.
local M = {}

local MIN_NVIM = "0.9"

---Health API used to be `report_*`; keep working on both shapes.
---@return table
local function reporter()
  local h = vim.health or require("health")
  return {
    start = h.start or h.report_start,
    ok = h.ok or h.report_ok,
    warn = h.warn or h.report_warn,
    error = h.error or h.report_error,
    info = h.info or h.report_info,
  }
end

---@param out table
local function nvim_check(out)
  out.start("Neovim")
  if vim.fn.has("nvim-" .. MIN_NVIM) == 1 then
    out.ok("Neovim >= " .. MIN_NVIM)
  else
    out.error("Neovim >= " .. MIN_NVIM .. " is required", {
      "debrief.nvim uses APIs added in " .. MIN_NVIM .. "; upgrade Neovim.",
    })
  end
end

---@param out table
local function git_check(out)
  out.start("git")
  if vim.fn.executable("git") ~= 1 then
    out.warn("git not found in PATH (optional)", {
      "Without git, the default debrief store keys off the current directory instead of the repository and branch.",
    })
    return
  end
  local version = vim.fn.systemlist({ "git", "--version" })
  if vim.v.shell_error ~= 0 or not version[1] then
    out.warn("git found but `git --version` failed")
    return
  end
  out.ok(version[1])
end

---@param out table
local function agent_check(out)
  out.start("agent (debrief request)")
  local agent_mod = require("debrief.agent")
  if agent_mod.has_sink() then
    out.ok("a custom request sink is configured; no agent CLI is required")
    return
  end
  local name, err = agent_mod.resolve_agent()
  if err then
    out.error(err)
    return
  end
  if name then
    local cmd = agent_mod.agent_cmd(name)
    local scope = agent_mod.agent_scope(name)
    if cmd and vim.fn.executable(cmd) == 1 then
      local adapter = agent_mod._adapter(name)
      if adapter and adapter.auto_safe then
        out.ok(string.format("direct agent adapter: %s (%s)%s", name, cmd, scope and (" — " .. scope) or ""))
      else
        out.warn(
          string.format(
            "explicit agent adapter (permission scope unverified): %s (%s)%s",
            name,
            cmd,
            scope and (" — " .. scope) or ""
          )
        )
      end
    else
      out.warn(string.format("agent CLI %q (%s) not found in PATH", name, cmd or "?"))
    end
  else
    local installed = {}
    for _, candidate in ipairs(agent_mod.adapter_names()) do
      local adapter = agent_mod._adapter(candidate)
      if adapter and not adapter.auto_safe and vim.fn.executable(adapter.cmd[1]) == 1 then
        table.insert(installed, candidate)
      end
    end
    if #installed > 0 then
      out.warn(
        "no auto-safe agent CLI found; explicit-only adapter(s) installed ("
          .. table.concat(installed, ", ")
          .. ") — pin one with agent.tool; :Debrief request copies the prompt to the clipboard until then"
      )
    else
      out.info(
        "no supported agent CLI found (opencode, claude, codex, copilot, antigravity, grok, kiro, qwen, goose, muse, pi); :Debrief request copies the prompt to the clipboard"
      )
    end
  end
end

---@param out table
local function devicons_check(out)
  out.start("nvim-web-devicons (optional)")
  local ok, devicons = pcall(require, "nvim-web-devicons")
  if ok and type(devicons) == "table" then
    out.ok("nvim-web-devicons found; HUD file icons shown when hud.devicons = true")
  else
    out.info("nvim-web-devicons not found; HUD shows filenames without file icons")
  end
end

---Entry point for `:checkhealth debrief`.
---@param out? table health reporter; tests pass a stub
function M.check(out)
  out = out or reporter()
  nvim_check(out)
  git_check(out)
  agent_check(out)
  devicons_check(out)
end

return M
