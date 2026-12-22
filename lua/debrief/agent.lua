local M = {}

local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled
local uv = vim.uv or vim.loop

---@class DebriefAgentAdapter
---@field cmd string[]
---@field stdin boolean
---@field model_flag string
---@field scope string permission scope, named in the pending HUD and health
---@field tour_dir_flag? string flag that also grants the tour file's directory
---@field permission_env? fun(tour_path: string?): table<string, string> env permission layer (opencode)
---@field policy? fun(tour_path: string?): string supplemental policy file body (gemini)
---@field policy_flag? string flag taking the policy file path (gemini)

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

---Supplemental (admin-tier, so it beats built-in and user policies)
---gemini policy for one run, passed per invocation via `--admin-policy`:
---deny every tool, then allow only `read_file`, read-only git shell
---commands, and `write_file` at the exact tour path. Headless `ask_user`
---acts as deny, so the allow rules are what let the run proceed at all.
---Sensitive read paths (credential dirs, key files, `.env`) stay denied
---above the bare `read_file` allow, mirroring the opencode layer.
---@param tour_path string?
---@return string
local function gemini_policy(tour_path)
  local write_lines = { 'toolName = "write_file"' }
  if tour_path and not tour_path:find("['\"]") then
    local escaped = tour_path:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?|{}])", "\\%1")
    table.insert(write_lines, 'argsPattern = \'\\x00"file_path":"' .. escaped .. "\"'")
  end
  table.insert(write_lines, 'decision = "allow"')
  table.insert(write_lines, "priority = 500")
  local lines = {
    "[[rule]]",
    'toolName = "*"',
    'decision = "deny"',
    "priority = 100",
    'denyMessage = "debrief tour: tool not needed for this run"',
    "",
    "[[rule]]",
    'toolName = "read_file"',
    'decision = "allow"',
    "priority = 500",
    "",
    "[[rule]]",
    'toolName = "read_file"',
    [[argsPattern = '\x00"file_path":"[^"]*(?:\.ssh/|\.gnupg/|\.aws/|\.azure/|\.kube/|\.docker/|/\.config/gcloud/|\.env(?:\.|")|\.pem")']],
    'decision = "deny"',
    "priority = 600",
    'denyMessage = "debrief tour: sensitive path"',
    "",
    "[[rule]]",
    'toolName = "read_file"',
    [[argsPattern = '\x00"file_path":"[^"]*\.env\.example"']],
    'decision = "allow"',
    "priority = 700",
    "",
    "[[rule]]",
    'toolName = "run_shell_command"',
    'commandPrefix = ["git diff", "git status"]',
    'decision = "allow"',
    "priority = 500",
    "",
    "[[rule]]",
  }
  vim.list_extend(lines, write_lines)
  return table.concat(lines, "\n") .. "\n"
end

---Built-in direct adapters, keyed by the `agent.tool` name. Each runs a
---fresh headless session of that CLI in the repository root — no terminal,
---no pane, no shared conversation — and exits when done. Flags are each
---CLI's documented programmatic mode narrowed to what a tour needs:
---read-only git diff/status, reading the changed files, and writing the
---tour file. Grants that need the tour location (Write patterns, tour-dir
---flags, injected policy/env layers) are filled in per request.
---@type table<string, DebriefAgentAdapter>
local adapters = {
  claude = {
    cmd = {
      "claude",
      "-p",
      "{model}",
      "--allowedTools",
      "Bash(git diff *),Bash(git status *),Read,Write({tour_path})",
      "{prompt}",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: git diff/status, Read, Write(tour file)",
  },
  codex = {
    cmd = { "codex", "exec", "{model}", "--sandbox", "workspace-write", "--skip-git-repo-check", "-" },
    stdin = true,
    model_flag = "--model",
    scope = "sandbox workspace-write + tour dir",
    tour_dir_flag = "--add-dir",
  },
  copilot = {
    cmd = {
      "copilot",
      "-p",
      "{prompt}",
      "{model}",
      "--no-ask-user",
      "--available-tools=bash,edit,view",
      "--allow-tool=read,write({tour_path}),shell(git diff:*),shell(git status:*)",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: git diff/status shell, read, write(tour file)",
    tour_dir_flag = "--add-dir",
  },
  gemini = {
    cmd = { "gemini", "-p", "{prompt}", "{model}", "--skip-trust" },
    stdin = false,
    model_flag = "--model",
    scope = "policy: git diff/status, read_file, write_file(tour file)",
    tour_dir_flag = "--include-directories",
    policy = gemini_policy,
    policy_flag = "--admin-policy",
  },
  opencode = {
    cmd = { "opencode", "run", "{model}" },
    stdin = true,
    model_flag = "--model",
    scope = "permissions: git diff/status, read, write(tour file) only",
    permission_env = opencode_env,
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
  },
}

---Fallback order when no tool is configured: the first installed CLI wins.
local adapter_order = { "opencode", "claude", "codex", "copilot", "gemini", "pi" }

---@class DebriefAgentOpts
---@field agent? string adapter name (opencode, claude, codex, copilot, gemini, pi);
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
---@type { name: string, job: number, timer: userdata|nil, cleanup?: fun(), finish: fun(ok?: boolean, err?: string, completed?: boolean) }|nil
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

---The configured agent adapter, or the first installed one (in
---`adapter_order`) when none is configured. Nil with an error string when
---the configured name is not a supported adapter; nil without one when no
---supported CLI is installed at all.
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
    if vim.fn.executable(adapter.cmd[1]) == 1 then
      return name
    end
  end
  return nil
end

---Executable an adapter runs, for health reporting.
---@param name string
---@return string|nil
function M.agent_cmd(name)
  local adapter = rawget(adapters, name)
  if adapter then
    return adapter.cmd[1]
  end
  return nil
end

---Permission scope an adapter runs with, so a request never silently picks
---the widest-granting CLI: named in the pending HUD and `:checkhealth`.
---@param name string
---@return string|nil
function M.agent_scope(name)
  local adapter = rawget(adapters, name)
  if adapter then
    return adapter.scope
  end
  return nil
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
---path is known. A path the pattern cannot express (tool-pattern syntax)
---is refused in `spawn_agent` before this runs, never widened to bare.
---@param part string
---@param tour_path string?
---@return string
local function subst_tour_path(part, tour_path)
  if not part:find("{tour_path}", 1, true) then
    return part
  end
  if tour_path and not tour_path:find("[,()]") then
    return (part:gsub("{tour_path}", function()
      return tour_path
    end))
  end
  return (part:gsub("%(%{tour_path}%)", ""))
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
---@param finish fun(ok?: boolean, err?: string, completed?: boolean)
local function spawn_agent(name, adapter, text, cwd, tour_path, finish)
  if active_agent then
    M.cancel()
  end
  -- Scoped tool patterns and policy files embed the tour path literally. A
  -- path carrying their syntax (`,` separates tool rules; `()`/`*`/`?`/`[`
  -- are glob syntax; quotes/newlines break TOML strings) cannot be
  -- expressed exactly — refuse the request rather than widen the grant.
  if tour_path and tour_path:find("[,()*?%[%]]") then
    for _, part in ipairs(adapter.cmd) do
      if part:find("{tour_path}", 1, true) then
        finish(false, string.format("%s tour path cannot be expressed in its tool pattern: %s", name, tour_path))
        return
      end
    end
  end
  if adapter.policy and tour_path and tour_path:find("['\"\n\r]") then
    finish(false, string.format("%s tour path cannot be expressed in its policy file: %s", name, tour_path))
    return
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
      table.insert(argv, subst_tour_path(part, tour_path))
      table.insert(display_argv, part)
    end
  end
  if not adapter.stdin and not has_placeholder then
    table.insert(argv, text)
    table.insert(display_argv, "<prompt>")
  end
  -- Tour-location grants the static cmd cannot name: the tour file's
  -- directory (the default store sits outside the repo), a per-run policy
  -- file, and an env permission layer. All keyed off `tour_path`.
  local tour_dir = tour_path and vim.fn.fnamemodify(tour_path, ":h") or nil
  if adapter.tour_dir_flag and tour_dir then
    table.insert(argv, adapter.tour_dir_flag)
    table.insert(argv, tour_dir)
    table.insert(display_argv, adapter.tour_dir_flag)
    table.insert(display_argv, "<tour-dir>")
  end
  ---@type string|nil
  local policy_file
  if adapter.policy and adapter.policy_flag then
    local content = adapter.policy(tour_path)
    policy_file = vim.fn.tempname() .. ".toml"
    if vim.fn.writefile(vim.split(content, "\n"), policy_file) ~= 0 then
      finish(false, "failed to write " .. name .. " policy file")
      return
    end
    table.insert(argv, adapter.policy_flag)
    table.insert(argv, policy_file)
    table.insert(display_argv, adapter.policy_flag)
    table.insert(display_argv, "<policy>")
  end
  local function cleanup_policy()
    if policy_file then
      vim.fn.delete(policy_file)
      policy_file = nil
    end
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
  ---@type { name: string, job: number, timer: userdata|nil, cleanup: fun(), finish: fun(ok?: boolean, err?: string, completed?: boolean) }
  local state = { name = name, job = 0, timer = nil, cleanup = cleanup_policy, finish = finish }
  local log_output = agent_output_logger(name)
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
      cleanup_policy()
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
        finish(true, nil, true)
      else
        local err = string.format("%s exited with code %d", name, code)
        if #stderr_lines > 0 then
          local tail = {}
          for i = math.max(1, #stderr_lines - 2), #stderr_lines do
            table.insert(tail, stderr_lines[i])
          end
          err = err .. ": " .. table.concat(tail, " | ")
        end
        finish(false, err)
      end
    end,
  })
  if type(job) ~= "number" or job <= 0 then
    debug_log("agent " .. name .. ": failed to start (job=" .. tostring(job) .. ")")
    cleanup_policy()
    finish(false, "failed to start agent CLI: " .. name)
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
        finish(false, string.format("%s timed out after %ss", name, tostring(seconds)))
        cleanup_policy()
        pcall(vim.fn.jobstop, job)
      end)
    end)
  end
  if adapter.stdin then
    local ok_send = pcall(vim.fn.chansend, job, text)
    pcall(vim.fn.chanclose, job, "stdin")
    if not ok_send then
      debug_log("agent " .. name .. ": failed to send the prompt on stdin")
      finish(false, "failed to send the prompt to " .. name)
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
  if state.cleanup then
    state.cleanup()
  end
  pcall(vim.fn.jobstop, state.job)
end

---Deliver `text` to the agent: the custom sink when configured, else a
---direct headless agent session (see `adapters`), else the clipboard with
---instructions. `done(ok, err, completed)` fires once the handoff is
---judged; `completed` is true when the tour file exists already by then
---— a direct agent ran to completion, or a sink passed it as `done`'s
---third argument — mirroring revoir's send sink contract.
---@param text string
---@param done fun(ok?: boolean, err?: string, completed?: boolean)
---@param cwd? string directory the agent runs in (default: current)
---@param tour_path? string tour file to scope a direct agent's write grant
---  to; nil leaves grants at the adapter's unscoped defaults
function M.deliver(text, done, cwd, tour_path)
  local finished = false
  ---@param ok? boolean
  ---@param err? any
  ---@param completed? boolean
  local function finish(ok, err, completed)
    if finished then
      debug_log("deliver: ignoring a late duplicate finish")
      return
    end
    finished = true
    done(ok ~= false, err and tostring(err) or nil, completed == true)
  end

  if opts.sink then
    debug_log("deliver: custom request sink")
    local ok, ret = pcall(opts.sink, text, finish)
    if not ok then
      finish(false, ret)
    elseif not finished and ret == false then
      finish(false, "sink returned false without calling done")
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
