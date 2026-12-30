local M = {}

local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled
local tour_mod = require("debrief.tour")
local uv = vim.uv or vim.loop

---@class DebriefAgentAdapter
---@field cmd string[]
---@field stdin boolean
---@field model_flag string
---@field scope string permission scope, named in health
---@field auto_safe boolean explicit-only adapters have unverified or unscoped grants
---@field tour_dir_flag? string flag that also grants the tour file's directory
---@field permission_env? fun(tour_path: string?): table<string, string> env permission layer (opencode)
---@field settings? fun(tour_path: string?): string per-run permissions JSON for `--settings` (antigravity)
---@field settings_flag? string flag taking the settings JSON (antigravity)

---Read paths denied for opencode runs even though reads are allowed in
---general (last matching rule wins): credential dirs, key files, and .env
---files, mirroring opencode's own defaults.
local sensitive_reads = {
  "~/.ssh/**",
  "~/.gnupg/**",
  "~/.aws/**",
  "~/.azure/**",
  "~/.kube/**",
  "~/.docker/**",
  "~/.config/gcloud/**",
  "*.pem",
}

---OpenCode permission layer injected as env for one run: deny every tool,
---then allow only reading files, `git diff`/`git status`, and writing the
---tour file. Both config generations are fed: v2 reads the `permissions`
---array in `OPENCODE_CONFIG_CONTENT`, v1 the map in `OPENCODE_PERMISSION`
---(and ignores the other). No `--auto`: in `run` mode an ask is rejected,
---so unmatched rules fail closed. `shortcut: v1 map unverified against a
---1.x binary, upgrade when one is available to probe`.
---@param tour_path string?
---@return table<string, string>
local function opencode_env(tour_path)
  local tour_dir = tour_path and vim.fn.fnamemodify(tour_path, ":h") or nil
  ---@type table[]
  local rules = {
    { action = "*", resource = "*", effect = "deny" },
    { action = "read", resource = "*", effect = "allow" },
  }
  local permission = {
    ["*"] = "deny",
    bash = { ["*"] = "deny", ["git diff *"] = "allow", ["git status *"] = "allow" },
    read = { ["*"] = "allow" },
    task = "deny",
    webfetch = "deny",
    websearch = "deny",
  }
  local deny_read = { "*.env", "*.env.*" }
  for _, resource in ipairs(sensitive_reads) do
    table.insert(deny_read, resource)
  end
  for _, resource in ipairs(deny_read) do
    table.insert(rules, { action = "read", resource = resource, effect = "deny" })
    permission.read[resource] = "deny"
  end
  table.insert(rules, { action = "read", resource = "*.env.example", effect = "allow" })
  permission.read["*.env.example"] = "allow"
  table.insert(rules, { action = "shell", resource = "git diff *", effect = "allow" })
  table.insert(rules, { action = "shell", resource = "git status *", effect = "allow" })
  if tour_path and tour_dir then
    table.insert(rules, { action = "edit", resource = tour_path, effect = "allow" })
    table.insert(rules, { action = "external_directory", resource = tour_dir .. "/*", effect = "allow" })
    permission.edit = { ["*"] = "deny", [tour_path] = "allow" }
    permission.external_directory = { ["*"] = "deny", [tour_dir .. "/*"] = "allow" }
  end
  return {
    OPENCODE_CONFIG_CONTENT = vim.fn.json_encode({ permissions = rules }),
    OPENCODE_PERMISSION = vim.fn.json_encode(permission),
  }
end

---Per-run permission settings for one antigravity run, passed inline via
---`--settings`: allow only read-only git commands and the tour write.
---Headless runs auto-deny anything that would prompt, so unlisted
---commands fail closed. Writes stay at accept-edits workspace scope: a
---wildcard write deny would also block the tour allow (deny rules
---outrank allow rules wholesale), so exact-path-only writes are not
---expressible here (verified against agy 1.6.3).
---@param tour_path string?
---@return string
local function antigravity_settings(tour_path)
  local allow = { "command(git diff)", "command(git status)" }
  if tour_path then
    table.insert(allow, "write_file(" .. tour_path .. ")")
  end
  return vim.fn.json_encode({ permissions = { allow = allow } })
end

---Built-in direct adapters, keyed by the `agent.tool` name. Each runs a
---fresh headless session of that CLI in the repository root — no terminal,
---no pane, no shared conversation — and exits when done. Flags are each
---CLI's documented programmatic mode narrowed to what a tour needs:
---read-only git diff/status, reading the changed files, and writing the
---tour file. Grants that need the tour location (Write patterns, tour-dir
---flags, injected settings/env layers) are filled in per request.
---Verified against live CLIs: copilot (write-kind scoping), antigravity
---(settings rules), claude (rule syntax, pre-flight). grok, kiro, qwen,
---goose and muse are argv parse-probed only — their permission semantics
---are unverified until a signed-in run confirms them.
---@type table<string, DebriefAgentAdapter>
local adapters = {
  claude = {
    cmd = {
      "claude",
      "-p",
      "{prompt}",
      "{model}",
      "--allowedTools",
      "Bash(git diff *),Bash(git status *),Read({read_root}/**),Edit({tour_path})",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: git diff/status, Read(repository), Edit(tour file)",
    auto_safe = true,
  },
  codex = {
    cmd = { "codex", "exec", "{model}", "--sandbox", "workspace-write", "--skip-git-repo-check", "-" },
    stdin = true,
    model_flag = "--model",
    scope = "sandbox workspace-write + tour dir",
    tour_dir_flag = "--add-dir",
    auto_safe = true,
  },
  -- --disable-builtin-mcps: --available-tools already excludes every MCP
  -- tool, so builtin MCP startup is pure unused work before the first
  -- model call. User/plugin servers have no disable-all switch upstream
  -- (copilot-cli#5336) — per-name only.
  copilot = {
    cmd = {
      "copilot",
      "-p",
      "{prompt}",
      "{model}",
      "--no-ask-user",
      "--available-tools=apply_patch,bash,view",
      "--disable-builtin-mcps",
      "--allow-tool=read,write({tour_path}),shell(git diff:*),shell(git status:*)",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: git diff/status shell, read, write(tour file), no builtin MCPs",
    tour_dir_flag = "--add-dir",
    auto_safe = false,
  },
  antigravity = {
    cmd = { "agy", "-p", "{prompt}", "{model}", "--mode", "accept-edits" },
    stdin = false,
    model_flag = "--model",
    scope = "accept-edits (no sandbox): edits, git diff/status",
    tour_dir_flag = "--add-dir",
    settings = antigravity_settings,
    settings_flag = "--settings",
    auto_safe = false,
  },
  opencode = {
    cmd = { "opencode", "run", "{model}" },
    stdin = true,
    model_flag = "--model",
    scope = "permissions: git diff/status, read, write(tour file) only",
    permission_env = opencode_env,
    auto_safe = true,
  },
  grok = {
    cmd = {
      "grok",
      "-p",
      "{prompt}",
      "{model}",
      "--allowedTools",
      "Bash(git diff *),Bash(git status *),Read({read_root}/**),Edit({tour_path})",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: git diff/status, Read(repository), Edit(tour file); unverified",
    tour_dir_flag = "--add-dir",
    auto_safe = false,
  },
  kiro = {
    cmd = {
      "kiro-cli",
      "chat",
      "--no-interactive",
      "{model}",
      "--trust-tools=fs_read,fs_write",
      "{prompt}",
    },
    stdin = false,
    model_flag = "--model",
    scope = "trusted read/write tools, default git shell (no path scope)",
    auto_safe = false,
  },
  qwen = {
    cmd = {
      "qwen",
      "{prompt}",
      "--approval-mode",
      "default",
      "{model}",
      "--allowed-tools",
      "Bash(git diff *)",
      "--allowed-tools",
      "Bash(git status *)",
      "--allowed-tools",
      "Read({read_root}/**)",
      "--allowed-tools",
      "Edit(/{tour_path})",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: git diff/status, Read(repository), Edit(tour file); unverified",
    tour_dir_flag = "--include-directories",
    auto_safe = false,
  },
  goose = {
    cmd = {
      "goose",
      "run",
      "--no-session",
      "--no-profile",
      "--with-builtin",
      "developer",
      "{model}",
      "-t",
      "{prompt}",
    },
    stdin = false,
    model_flag = "--model",
    scope = "smart_approve: developer extension (shell+files, no sandbox)",
    permission_env = function()
      return { GOOSE_MODE = "smart_approve" }
    end,
    auto_safe = false,
  },
  muse = {
    cmd = { "muse", "exec", "{prompt}", "{model}", "--disable-approval" },
    stdin = false,
    model_flag = "--model",
    scope = "exec: approvals disabled, sandbox on (no path scope)",
    auto_safe = false,
  },
  pi = {
    cmd = {
      "pi",
      "--print",
      "--no-session",
      "--no-extensions",
      "--no-mcp",
      "{model}",
      "--tools",
      "read,bash,write",
      "{prompt}",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: read, bash, write (no sandbox)",
    auto_safe = false,
  },
}

---Fallback order when no tool is configured: the first installed CLI wins.
local adapter_order =
  { "opencode", "claude", "codex", "copilot", "antigravity", "grok", "kiro", "qwen", "goose", "muse", "pi" }

---@class DebriefAgentOpts
---@field agent? string adapter name (opencode, claude, codex, copilot, antigravity, grok, kiro, qwen, goose, muse, pi);
---  nil auto-detects the first installed adapter
---@field model? string model passed as the adapter's `--model` flag;
---  nil uses the CLI's configured default model
---@field timeout? number seconds a direct agent may run before it is timed
---  out and killed; nil uses the default
---@field sink? fun(text: string, done: fun(ok?: boolean, err?: string, completed?: boolean)): boolean|nil receives
---  the prompt instead of a direct agent; call `done` once it is delivered, with
---  `completed = true` as the third argument when the agent already wrote the
---  tour file by then (it loads at once instead of waiting for the watcher)

---@type DebriefAgentOpts
local opts = {}

local DEFAULT_TIMEOUT_SECONDS = 180

---Agent stdout/stderr echoed to `:messages` in debug mode: at most this
---many lines, each cut to this length, then one suppression line. The
---spawn/exit/timeout lines are never capped; a streaming CLI otherwise
---floods the message history (and can trip hit-enter prompts).
local MAX_DEBUG_OUTPUT_LINES = 100
local MAX_DEBUG_LINE_LENGTH = 200

---The in-flight direct agent, so cancel and timeout can kill it instead of
---merely ignoring its eventual exit.
---@type { name: string, job: number, timer: userdata|nil, finish: fun(ok?: boolean, err?: string, completed?: boolean, reason?: string) }|nil
local active_agent

---Configured agent timeout in seconds, falling back to the default when
---unset or not a positive number.
---@return number
local function timeout_seconds()
  if type(opts.timeout) == "number" and opts.timeout > 0 then
    return opts.timeout
  end
  return DEFAULT_TIMEOUT_SECONDS
end

---@param o? DebriefAgentOpts
function M.setup(o)
  opts = o or {}
end

---True when a custom sink replaced the direct agent; the health check uses
---it so a sink-only setup never claims a missing dependency.
---@return boolean
function M.has_sink()
  return opts.sink ~= nil
end

---The configured agent adapter, or the first installed auto-safe one (in
---`adapter_order`) when none is configured. Nil with an error string when
---the configured name is not a supported adapter; nil without one when no
---auto-safe CLI is installed at all (explicit-only adapters still run when
---named).
---@return string|nil name
---@return string|nil err
function M.resolve_agent()
  if opts.agent then
    if rawget(adapters, opts.agent) then
      return opts.agent
    end
    local err = string.format("unknown agent %q; supported agents: %s", opts.agent, table.concat(adapter_order, ", "))
    return nil, err
  end
  for _, name in ipairs(adapter_order) do
    local adapter = adapters[name]
    if adapter.auto_safe and vim.fn.executable(adapter.cmd[1]) == 1 then
      return name
    end
  end
  return nil
end

---Executable an adapter runs, for health reporting.
---@param name string
---@return string|nil
function M.agent_cmd(name)
  local adapter = M._adapter(name)
  if adapter then
    return adapter.cmd[1]
  end
  return nil
end

---Permission scope an adapter runs with, so a request never silently picks
---the widest-granting CLI: named in `:checkhealth`.
---@param name string
---@return string|nil
function M.agent_scope(name)
  local adapter = M._adapter(name)
  if adapter then
    return adapter.scope
  end
  return nil
end

---@param name string
---@return DebriefAgentAdapter|nil
function M._adapter(name)
  return rawget(adapters, name)
end

---Adapter names in auto-detection order, for health reporting.
---@return string[]
function M.adapter_names()
  local names = {}
  for _, name in ipairs(adapter_order) do
    table.insert(names, name)
  end
  return names
end

---One agent-output echo for `:messages`, in debug mode only: lines past
---`MAX_DEBUG_OUTPUT_LINES` collapse into a single suppression line, and
---long lines are cut to `MAX_DEBUG_LINE_LENGTH`. One logger per spawned
---session, so a superseded job's late output cannot spend the budget of
---the session that replaced it (the `stream`/`line` split mirrors the
---jobstart callbacks).
---@param name string adapter name, for the log prefix
---@return fun(stream: string, line: string)
local function agent_output_logger(name)
  local shown = 0
  local capped = false
  return function(stream, line)
    if not debug_enabled() then
      return
    end
    if shown >= MAX_DEBUG_OUTPUT_LINES then
      if not capped then
        capped = true
        debug_log(
          string.format("agent %s output exceeded %d lines; further output suppressed", name, MAX_DEBUG_OUTPUT_LINES)
        )
      end
      return
    end
    shown = shown + 1
    if #line > MAX_DEBUG_LINE_LENGTH then
      line = line:sub(1, MAX_DEBUG_LINE_LENGTH) .. " [truncated]"
    end
    debug_log("agent " .. name .. " " .. stream .. ": " .. line)
  end
end

---Fill `{tour_path}` in one cmd element from the tour file path `tour_path`:
---the exact path for a scoped tool pattern, or the bare tool name when no
---path is known (only the parenthesized group containing the placeholder
---is dropped, so `Edit(/{tour_path})` falls back to `Edit` while sibling
---groups like `Bash(git diff *)` in the same element stay intact). A path
---the pattern cannot express (tool-pattern syntax) is refused in
---`spawn_agent` before this runs, never widened to bare.
---@param part string
---@param tour_path string?
---@return string
local function subst_tour_path(part, tour_path)
  local placeholder_at = part:find("{tour_path}", 1, true)
  if not placeholder_at then
    return part
  end
  if tour_path and not tour_path:find("[,()]") then
    return (part:gsub("{tour_path}", function()
      return tour_path
    end))
  end
  ---@type integer?
  local open_at
  for i = placeholder_at - 1, 1, -1 do
    if part:sub(i, i) == "(" then
      open_at = i
      break
    end
  end
  ---@type integer?
  local close_at = part:find(")", placeholder_at, true)
  if open_at and close_at then
    return part:sub(1, open_at - 1) .. part:sub(close_at + 1)
  end
  return part
end

---Scope read-only CLI patterns to the repository root.
---@param part string
---@param read_root string
---@return string
local function subst_read_root(part, read_root)
  if not part:find("{read_root}", 1, true) then
    return part
  end
  return (part:gsub("{read_root}", function()
    return read_root
  end))
end

---@param tour_path string
---@return string|nil backup_path
---@return string|nil err
local function backup_tour(tour_path)
  local backup_path = tour_path .. ".debrief-backup"
  if vim.fn.filereadable(tour_path) ~= 1 then
    vim.fn.delete(backup_path)
    return nil, nil
  end
  vim.fn.delete(backup_path)
  if vim.fn.rename(tour_path, backup_path) ~= 0 then
    return nil, "could not preserve the existing debrief at " .. tour_path
  end
  return backup_path, nil
end

---@param tour_path string
---@return string|nil backup_path
---@return string|nil err
local function copy_tour(tour_path)
  if vim.fn.filereadable(tour_path) ~= 1 then
    return nil, nil
  end
  local handle = io.open(tour_path, "rb")
  if not handle then
    return nil, "could not read the existing debrief at " .. tour_path
  end
  local content = handle:read("*a")
  handle:close()
  local backup_path = tour_path .. ".debrief-backup"
  vim.fn.delete(backup_path)
  local output = io.open(backup_path, "wb")
  if not output then
    return nil, "could not preserve the existing debrief at " .. tour_path
  end
  output:write(content or "")
  output:close()
  return backup_path, nil
end

---@param tour_path string
---@return boolean restored
function M.restore_tour_backup(tour_path)
  local backup_path = tour_path .. ".debrief-backup"
  if vim.fn.filereadable(backup_path) ~= 1 then
    return false
  end
  vim.fn.delete(tour_path)
  local renamed = vim.fn.rename(backup_path, tour_path)
  return renamed == 0
end

---@param tour_path string
function M.clear_tour_backup(tour_path)
  vim.fn.delete(tour_path .. ".debrief-backup")
end

---@param tour_path string
---@param backup_path string|nil
local function restore_backup(tour_path, backup_path)
  if backup_path then
    M.restore_tour_backup(tour_path)
  end
end

---Whether the tour at `tour_path` actually loads (`tour.read`). Completion
---is reported only for a tour that parses: an agent exiting 0 after writing
---junk is a failed delivery, not a completed one. The written file stays
---in place on failure (the previous tour remains in its backup) so the
---caller can keep watching the path and a fix loads in place.
---Junk-tolerant tours (blank why, unmatched anchors) still read fine —
---local validation badges those, this gate only checks loadability. The
---read root mirrors the watcher's: `cwd` only for the configured/store
---tour path, otherwise nil (the tour's stored repo, else its own
---directory).
---@param tour_path string
---@param cwd string?
---@return boolean loadable
---@return string|nil err
local function tour_loadable(tour_path, cwd)
  local read_root
  local normalized_path = vim.fn.fnamemodify(tour_path, ":p")
  if cwd and (normalized_path == tour_mod.store_path(cwd) or normalized_path == tour_mod.default_path(cwd)) then
    read_root = cwd
  end
  local parsed, err = tour_mod.read(tour_path, read_root)
  if not parsed then
    return false, err
  end
  return true
end

---Run one headless agent session for `text` in `cwd` and report through
---`finish` when it exits: exit 0 is delivery (`completed`, the tour file is
---already written by then), anything else is a failure naming the code and
---carrying the tail of its stderr. Stdout is drained and discarded (in
---debug mode both streams echo to `:messages`, capped — see
---`agent_output_logger`); the file the agent writes is the reply. The
---session is registered as the active agent so `M.cancel` and the timeout
---can kill it for real.
---@param name string adapter name, for errors
---@param adapter DebriefAgentAdapter
---@param text string
---@param cwd string
---@param tour_path string? tour file the agent must write; scopes its grants
---@param finish fun(ok?: boolean, err?: string, completed?: boolean, reason?: string)
local function spawn_agent(name, adapter, text, cwd, tour_path, finish)
  if active_agent then
    M.cancel()
  end
  -- Scoped tool patterns and settings rules embed the tour path literally.
  -- A path carrying their syntax (`,` separates tool rules; `()`/`*`/`?`/`[`
  -- are glob syntax; `()`/`"`/newlines break parenthesized rule strings)
  -- cannot be expressed exactly — refuse the request rather than widen
  -- the grant.
  if tour_path and tour_path:find("[,()*?%[%]]") then
    for _, part in ipairs(adapter.cmd) do
      if part:find("{tour_path}", 1, true) then
        finish(false, string.format("%s tour path cannot be expressed in its tool pattern: %s", name, tour_path))
        return
      end
    end
  end
  if adapter.settings and tour_path and tour_path:find('[()*?%[%]"\n\r]') then
    finish(false, string.format("%s tour path cannot be expressed in its settings rules: %s", name, tour_path))
    return
  end
  if cwd and cwd:find("[,()*?%[%]]") then
    for _, part in ipairs(adapter.cmd) do
      if part:find("{read_root}", 1, true) then
        finish(false, string.format("%s repository path cannot be expressed in its read pattern: %s", name, cwd))
        return
      end
    end
  end
  local argv = {}
  -- The same argv for the debug log, with the (huge) prompt redacted.
  local display_argv = {}
  local has_placeholder = false
  for _, part in ipairs(adapter.cmd) do
    if part == "{prompt}" then
      has_placeholder = true
      table.insert(argv, text)
      table.insert(display_argv, "<prompt>")
    elseif part == "{model}" then
      if type(opts.model) == "string" then
        table.insert(argv, adapter.model_flag)
        table.insert(argv, opts.model)
        table.insert(display_argv, adapter.model_flag)
        table.insert(display_argv, opts.model)
      end
    else
      local substituted = subst_read_root(part, cwd)
      substituted = subst_tour_path(substituted, tour_path)
      table.insert(argv, substituted)
      table.insert(display_argv, part)
    end
  end
  if not adapter.stdin and not has_placeholder then
    table.insert(argv, text)
    table.insert(display_argv, "<prompt>")
  end
  -- Tour-location grants the static cmd cannot name: the tour file's
  -- directory (the default store sits outside the repo), per-run
  -- settings JSON, and an env permission layer. All keyed off
  -- `tour_path`.
  local tour_dir = tour_path and vim.fn.fnamemodify(tour_path, ":h") or nil
  if adapter.tour_dir_flag and tour_dir then
    table.insert(argv, adapter.tour_dir_flag)
    table.insert(argv, tour_dir)
    table.insert(display_argv, adapter.tour_dir_flag)
    table.insert(display_argv, "<tour-dir>")
  end
  if adapter.settings and adapter.settings_flag then
    table.insert(argv, adapter.settings_flag)
    table.insert(argv, adapter.settings(tour_path))
    table.insert(display_argv, adapter.settings_flag)
    table.insert(display_argv, "<settings>")
  end
  local job_env = vim.fn.environ()
  if adapter.permission_env then
    for key, value in pairs(adapter.permission_env(tour_path)) do
      job_env[key] = value
    end
  end
  local seconds = timeout_seconds()
  ---@type string[]
  local stderr_lines = {}
  ---@type { name: string, job: number, timer: userdata|nil, finish: fun(ok?: boolean, err?: string, completed?: boolean, reason?: string) }
  local state = { name = name, job = 0, timer = nil, finish = finish }
  local log_output = agent_output_logger(name)
  -- Every refusal above has passed and the agent is about to run: move
  -- any stale tour so create-only writers (copilot's apply_patch) can
  -- create it and existence afterwards means this run wrote it.
  -- Keep the previous tour intact until success is proved. Moving it aside
  -- lets create-only writers create the new tour while failures can restore
  -- the previous file.
  local backup_path
  local backup_err
  if tour_path then
    backup_path, backup_err = backup_tour(tour_path)
  end
  if backup_err then
    finish(false, backup_err)
    return
  end
  local settled_finish = finish
  if tour_path then
    settled_finish = function(ok, err, completed, reason)
      if not ok then
        restore_backup(tour_path, backup_path)
      elseif vim.fn.filereadable(tour_path) ~= 1 then
        restore_backup(tour_path, backup_path)
        finish(false, "agent finished but wrote no debrief at " .. tour_path)
        return
      elseif completed then
        local loadable, load_err = tour_loadable(tour_path, cwd)
        if not loadable then
          -- Keep the written file (previous tour stays in its backup):
          -- the caller watches this path, so fixing the file loads it.
          finish(
            false,
            string.format("agent finished but the tour at %s could not be loaded: %s", tour_path, tostring(load_err)),
            false,
            "tour_unloadable"
          )
          return
        end
      end
      finish(ok, err, completed, reason)
    end
  end
  state.finish = settled_finish
  local job = vim.fn.jobstart(argv, {
    cwd = cwd,
    env = job_env,
    on_stdout = function(_, data)
      if not debug_enabled() then
        return
      end
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          log_output("stdout", line)
        end
      end
    end,
    on_stderr = function(_, data)
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          log_output("stderr", line)
          table.insert(stderr_lines, line)
          while #stderr_lines > 20 do
            table.remove(stderr_lines, 1)
          end
        end
      end
    end,
    on_exit = function(_, code)
      debug_log(string.format("agent %s exited code=%d", name, code))
      if state.timer then
        state.timer:stop()
        state.timer:close()
        state.timer = nil
      end
      if active_agent == state then
        active_agent = nil
      end
      if code == 0 then
        settled_finish(true, nil, true)
      else
        local err = string.format("%s exited with code %d", name, code)
        if #stderr_lines > 0 then
          local tail = {}
          for i = math.max(1, #stderr_lines - 2), #stderr_lines do
            table.insert(tail, stderr_lines[i])
          end
          err = err .. ": " .. table.concat(tail, " | ")
        end
        settled_finish(false, err)
      end
    end,
  })
  if type(job) ~= "number" or job <= 0 then
    debug_log("agent " .. name .. ": failed to start (job=" .. tostring(job) .. ")")
    settled_finish(false, "failed to start agent CLI: " .. name)
    return
  end
  state.job = job
  active_agent = state
  if debug_enabled() then
    debug_log(
      string.format(
        "agent %s: started job=%d cwd=%s timeout=%ss prompt=%s argv=%s",
        name,
        job,
        cwd,
        tostring(seconds),
        adapter.stdin and "stdin" or "argv",
        table.concat(display_argv, " ")
      )
    )
  end
  local timer = uv.new_timer()
  if timer then
    state.timer = timer
    timer:start(math.floor(seconds * 1000), 0, function()
      vim.schedule(function()
        -- A cancel or exit already settled this session: stay out.
        if active_agent ~= state then
          return
        end
        -- Settle here rather than in `on_exit`: an agent ignoring SIGTERM
        -- must not keep the active slot (or this timer handle) alive.
        active_agent = nil
        if state.timer then
          state.timer:stop()
          state.timer:close()
          state.timer = nil
        end
        if debug_enabled() then
          debug_log(string.format("agent %s timed out after %ss; killing job %d", name, tostring(seconds), job))
        end
        settled_finish(false, string.format("%s timed out after %ss", name, tostring(seconds)))
        pcall(vim.fn.jobstop, job)
      end)
    end)
  end
  if adapter.stdin then
    local ok_send = pcall(vim.fn.chansend, job, text)
    pcall(vim.fn.chanclose, job, "stdin")
    if not ok_send then
      debug_log("agent " .. name .. ": failed to send the prompt on stdin")
      active_agent = nil
      if state.timer then
        state.timer:stop()
        state.timer:close()
        state.timer = nil
      end
      settled_finish(false, "failed to send the prompt to " .. name)
      pcall(vim.fn.jobstop, job)
    end
  else
    -- A job's stdin is an open pipe by default; close it so a CLI that
    -- reads piped stdin to EOF (pi) does not block on a pipe nobody writes.
    pcall(vim.fn.chanclose, job, "stdin")
  end
end

---Kill the in-flight direct agent, if any, reporting it as `cancelled` so
---callers can tell a user cancel from a failure. No-op when nothing is
---running (a sink in flight is the caller's to ignore, via its generation).
function M.cancel()
  local state = active_agent
  if not state then
    return
  end
  active_agent = nil
  if debug_enabled() then
    debug_log(string.format("agent %s cancelled; killing job %d", state.name, state.job))
  end
  if state.timer then
    state.timer:stop()
    state.timer:close()
    state.timer = nil
  end
  state.finish(false, "cancelled")
  pcall(vim.fn.jobstop, state.job)
end

---Deliver `text` to the agent: the custom sink when configured, else a
---direct headless agent session (see `adapters`), else the clipboard with
---instructions. `done(ok, err, completed, reason)` fires once the handoff
---is judged; `completed` is true when the tour file exists already by
---then — a direct agent ran to completion, or a sink passed it as
---`done`'s third argument — mirroring revoir's send sink contract.
---`reason` is `"tour_unloadable"` when a completed delivery wrote a tour
---that does not load, so callers can react without matching message text.
---@param text string
---@param done fun(ok?: boolean, err?: string, completed?: boolean, reason?: string)
---@param cwd? string directory the agent runs in (default: current)
---@param tour_path? string tour file to scope a direct agent's write grant
---  to; nil leaves grants at the adapter's unscoped defaults
function M.deliver(text, done, cwd, tour_path)
  local finished = false
  ---@param ok? boolean
  ---@param err? any
  ---@param completed? boolean
  ---@param reason? string
  local function finish(ok, err, completed, reason)
    if finished then
      debug_log("deliver: ignoring a late duplicate finish")
      return
    end
    finished = true
    done(ok ~= false, err and tostring(err) or nil, completed == true, reason)
  end

  if opts.sink then
    debug_log("deliver: custom request sink")
    local backup_path
    local baseline
    if tour_path then
      local copy_err
      backup_path, copy_err = copy_tour(tour_path)
      if copy_err then
        finish(false, copy_err)
        return
      end
      local handle = io.open(tour_path, "rb")
      if handle then
        baseline = handle:read("*a")
        handle:close()
      end
    end
    local sink_finish = finish
    if tour_path then
      sink_finish = function(ok, err, completed)
        if ok == false then
          restore_backup(tour_path, backup_path)
        elseif completed then
          local handle = io.open(tour_path, "rb")
          local content
          if handle then
            content = handle:read("*a")
            handle:close()
          end
          if content == nil or content == baseline then
            restore_backup(tour_path, backup_path)
            finish(false, "sink finished but wrote no debrief at " .. tour_path)
            return
          end
          local loadable, load_err = tour_loadable(tour_path, cwd)
          if not loadable then
            -- Keep the written file (previous tour stays in its backup):
            -- the caller watches this path, so fixing the file loads it.
            finish(
              false,
              string.format("sink finished but the tour at %s could not be loaded: %s", tour_path, tostring(load_err)),
              false,
              "tour_unloadable"
            )
            return
          end
        end
        finish(ok, err, completed)
      end
    end
    local ok, ret = pcall(opts.sink, text, sink_finish)
    if not ok then
      sink_finish(false, ret)
    elseif not finished and ret == false then
      sink_finish(false, "sink returned false without calling done")
    end
    return
  end

  local name, resolve_err = M.resolve_agent()
  if resolve_err then
    debug_log("deliver: agent resolve failed: " .. resolve_err)
    finish(false, resolve_err)
    return
  end
  if not name then
    -- No supported agent CLI in this Neovim: the prompt still reaches any
    -- external agent through the clipboard, which is the whole request.
    debug_log("deliver: no agent CLI found, copying prompt to the clipboard")
    vim.fn.setreg("+", text)
    notify("no supported agent CLI found; debrief prompt copied to the clipboard", vim.log.levels.WARN)
    finish(true)
    return
  end
  local adapter = adapters[name]
  if vim.fn.executable(adapter.cmd[1]) ~= 1 then
    local err = string.format("agent CLI %q (%s) not found in PATH", name, adapter.cmd[1])
    debug_log("deliver: " .. err)
    finish(false, err)
    return
  end
  spawn_agent(name, adapter, text, cwd or vim.fn.getcwd(), tour_path, finish)
end

return M
