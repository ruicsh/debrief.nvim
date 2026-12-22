local M = {}

local notify = require("debrief.notify").notify
local debug_log = require("debrief.notify").debug
local debug_enabled = require("debrief.notify").debug_enabled
local tour_mod = require("debrief.tour")
local uv = vim.uv or vim.loop

---One supported agent CLI's headless invocation. `cmd` runs the request to
---completion and exits; the prompt reaches it on stdin when `stdin` is set,
---else through the `{prompt}` placeholder element of `cmd`. A `{model}`
---element expands to `model_flag` plus the configured model, or to nothing
---when no model is configured (the CLI's own default then applies).
---@class DebriefAgentAdapter
---@field cmd string[]
---@field stdin boolean
---@field model_flag string
---@field scope string permission scope, named in the pending HUD and health

---Built-in direct adapters, keyed by the `agent.tool` name. Each runs a
---fresh headless session of that CLI in the repository root — no terminal,
---no pane, no shared conversation — and exits when done. Flags are each
---CLI's documented programmatic mode with only the tools a tour needs
---approved: read the diff (git/files) and write the tour file.
---@type table<string, DebriefAgentAdapter>
local adapters = {
  claude = {
    cmd = { "claude", "-p", "{model}", "--allowedTools", "Bash(git *),Read,Write,Edit", "{prompt}" },
    stdin = false,
    model_flag = "--model",
    scope = "tools: git, Read, Write, Edit",
  },
  codex = {
    cmd = { "codex", "exec", "{model}", "--sandbox", "workspace-write", "--skip-git-repo-check", "-" },
    stdin = true,
    model_flag = "--model",
    scope = "sandbox workspace-write",
  },
  copilot = {
    cmd = { "copilot", "-p", "{prompt}", "{model}", "--allow-all-tools", "--no-ask-user" },
    stdin = false,
    model_flag = "--model",
    scope = "--allow-all-tools",
  },
  gemini = {
    cmd = { "gemini", "-p", "{prompt}", "{model}", "--approval-mode=yolo", "--skip-trust" },
    stdin = false,
    model_flag = "--model",
    scope = "--approval-mode=yolo",
  },
  opencode = {
    cmd = { "opencode", "run", "{model}", "--auto" },
    stdin = true,
    model_flag = "--model",
    scope = "--auto",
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
      "read,bash,edit,write",
      "{prompt}",
    },
    stdin = false,
    model_flag = "--model",
    scope = "tools: read, bash, edit, write (no sandbox)",
  },
}

---Fallback order when no tool is configured: the first installed CLI wins.
local adapter_order = { "opencode", "claude", "codex", "copilot", "gemini", "pi" }

---@class DebriefRequestOpts
---@field agent? string adapter name (opencode, claude, codex, copilot, gemini, pi);
---  nil auto-detects the first installed adapter
---@field model? string model passed as the adapter's `--model` flag;
---  nil uses the CLI's configured default model
---@field timeout? number seconds a direct agent may run before it is timed
---  out and killed; nil uses the default
---@field base? string ref the round is diffed against (explicit request arg
---  wins, then this, then the upstream); nil with none resolvable
---@field sink? fun(text: string, done: fun(ok?: boolean, err?: string, completed?: boolean)): boolean|nil receives
---  the prompt instead of a direct agent; call `done` once it is delivered, with
---  `completed = true` as the third argument when the agent already wrote the
---  tour file by then (it loads at once instead of waiting for the watcher)

---@type DebriefRequestOpts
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
---@type { name: string, job: number, timer: userdata|nil, finish: fun(ok?: boolean, err?: string, completed?: boolean) }|nil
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

---@param o? DebriefRequestOpts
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

---Whether `v` is shaped like a git ref usable as a diff base: ref
---characters only, no leading `-` (option injection into the git argv),
---no `..` (range syntax, and invalid in refnames anyway). Resolution
---additionally verifies the ref names a commit in the repository.
---@param v any
---@return boolean
function M.is_valid_base_shape(v)
  return type(v) == "string"
    and v ~= ""
    and v:sub(1, 1) ~= "-"
    and v:find("%.%.") == nil
    and v:match("^[%w%./_@~^%-{}]+$") ~= nil
end

---`git -C root` argv output lines, or nil on any failure (no git, not a
---repository, bad ref). Output is data for the prompt, never shell input.
---@param root string
---@param args string[]
---@return string[]|nil
local function git_lines(root, args)
  if vim.fn.executable("git") ~= 1 then
    return nil
  end
  local argv = { "git", "-C", root }
  vim.list_extend(argv, args)
  local out = vim.fn.systemlist(argv)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return out
end

---Lines capped at 50, with the overflow named, so a huge refactor does not
---make the prompt itself huge.
---@param out string[]
---@return string[]
local function cap_lines(out)
  local lines = {}
  for i, text_line in ipairs(out) do
    if i > 50 then
      table.insert(lines, string.format("... and %d more", #out - 50))
      break
    end
    table.insert(lines, text_line)
  end
  return lines
end

---Changed files in `root`, one `git status --porcelain` line each, capped.
---`--find-renames` keeps a staged rename paired (`R  old -> new`) even
---under a `diff.renames=false` config, where it would read as a separate
---delete plus add. Empty outside a repository or on a clean tree; the
---agent still runs its own git commands.
---@param root string
---@return string[]
local function changed_files(root)
  local out = git_lines(root, { "status", "--porcelain", "--find-renames" })
  return out and cap_lines(out) or {}
end

---Files changed vs `base` (`git diff --name-status --find-renames
---base...HEAD`), capped; this is what names a committed round, where
---status alone is clean. `--name-status` (not `--name-only`) plus explicit
---rename detection keeps both paths of a rename (`R100 old new`) instead
---of a bare new name — or, with renames off, an unrelated-looking add and
---delete.
---@param root string
---@param base string
---@return string[]
local function changed_vs_base(root, base)
  local out = git_lines(root, { "diff", "--name-status", "--find-renames", base .. "...HEAD" })
  return out and cap_lines(out) or {}
end

---Whether `ref` is shaped like a ref and names a commit in `root`.
---@param root string
---@param ref any
---@return boolean
local function verify_ref(root, ref)
  if not M.is_valid_base_shape(ref) then
    return false
  end
  return git_lines(root, { "rev-parse", "--verify", "--quiet", ref .. "^{commit}" }) ~= nil
end

---Effective diff base for a request in `root`: the explicit arg, else the
---configured `request.base`, else the upstream ref; nil when none resolves
---(an explicit but unverifiable base drops to nil rather than failing the
---whole request — the prompt still tells the agent to inspect status/diff).
---@param root string
---@param explicit? string
---@return string|nil
function M.resolve_base(root, explicit)
  local base = explicit or opts.base
  if base ~= nil then
    if verify_ref(root, base) then
      return base
    end
    return nil
  end
  local out = git_lines(root, { "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" })
  local upstream = out and out[1]
  if upstream and upstream ~= "" and verify_ref(root, upstream) then
    return upstream
  end
  return nil
end

---The prompt that asks the agent for a tour at `path`: where to write it, the
---JSON shape, and the ordering and accuracy rules that make it a walkthrough
---instead of another alphabetical diff listing. The changed-file list is
---baked in when git can name it, so the agent starts from the right set.
---@param path string absolute tour file path
---@param root string repository root the tour steps are relative to
---@param base? string explicit diff base (wins over the configured one)
---@return string
function M.build(path, root, base)
  local base_ref = M.resolve_base(root, base)
  local meta = tour_mod.meta(root, base_ref)
  local inspect_line = "Inspect the changes yourself (git status --find-renames, git diff, and the current "
    .. "files), then write this JSON:"
  if base_ref then
    inspect_line = "Inspect the changes yourself (git diff --name-status --find-renames "
      .. base_ref
      .. "...HEAD, git status --find-renames, and the current files), then write this JSON:"
  end
  local meta_rule = "- Copy the meta fields (timestamp, repo, branch, head"
    .. (base_ref and ", base" or "")
    .. ") into the tour exactly as shown above; they name the state the line numbers refer to."
  local lines = {
    "A coding round just finished. Write a guided walkthrough tour of it to "
      .. path
      .. " so a human can read the changes in logical order.",
    "",
    inspect_line,
    "",
    "{",
    '  "timestamp": ' .. vim.fn.json_encode(meta.timestamp) .. ",",
    '  "repo": ' .. vim.fn.json_encode(meta.repo) .. ",",
    '  "branch": ' .. vim.fn.json_encode(meta.branch) .. ",",
    '  "head": ' .. vim.fn.json_encode(meta.head) .. ",",
    '  "base": ' .. vim.fn.json_encode(meta.base) .. ",",
    '  "title": "short name for this round",',
    '  "summary": "one or two sentences on the whole round",',
    '  "steps": [',
    '    { "file": "path/relative/to/the/repository/root", "kind": "core", "line": 42, "end_line": 57, "why": "one sentence: what changed here and why", "also": [{ "file": "path/to/a/related/file", "line": 1, "end_line": 2 }] }',
    "  ]",
    "}",
    "",
    "Rules:",
    meta_rule,
    "- Step file paths resolve relative to the repository root ("
      .. root
      .. "); write them relative to that root, not the tour file's directory.",
    "- Order steps as a reader should meet them: entry point first, then the core logic, then supporting changes, then tests. Not alphabetical, not diff order.",
    "- One waypoint per logical change, not per file, function, or hunk. Aim for 15 steps or fewer; exceed that only for genuinely independent changes. Merge nearby or related hunks in a file into one step at the main hunk (mention the rest in why); add a second waypoint in the same file only for an unrelated change in a distant region.",
    "- Every line/end_line must point at the current code. Open each file at the lines you claim; never copy line numbers from a diff hunk header unchecked.",
    "- why is one sentence on the reason for the change, not a restatement of the code.",
    "- Cover every behavior-meaningful change. Fold mechanical companions into the step they support as also entries (each with its own verified file/line/end_line) and name the folded group in its why: tests for one behavior are also entries of the behavior's step, docs/config for one change likewise, and pure formatting, generated files, and lockfiles get no entry unless they change behavior. also entries are annex stops the reader visits on request; the step's file is where the walk lands. Deleted and renamed files always get their own step. No waypoints for unchanged code.",
    '- kind labels the step role ("entry", "core", "support", "test", "config", "docs"); for a file you deleted use "kind": "deleted" with its old path instead of skipping it.',
    '- for a renamed file use one step with "kind": "renamed", the new path in "file" and the old path in "old_file", lines pointing at the new file (no separate deleted step for the old path); an unstaged plain mv shows as a deletion plus an untracked file, so match those by content when they are the same file.',
    "- Write only the JSON to the file, then reply with a one-line summary of the round.",
  }
  local changed = changed_files(root)
  if #changed > 0 then
    table.insert(lines, "")
    table.insert(lines, "Changed files right now (git status --porcelain --find-renames):")
    vim.list_extend(lines, changed)
  end
  if base_ref then
    local vs_base = changed_vs_base(root, base_ref)
    if #vs_base > 0 then
      table.insert(lines, "")
      table.insert(
        lines,
        "Changed files vs " .. base_ref .. " (git diff --name-status --find-renames " .. base_ref .. "...HEAD):"
      )
      vim.list_extend(lines, vs_base)
    end
  end
  if debug_enabled() then
    debug_log(
      string.format("prompt built: path=%s root=%s base=%s changed_files=%d", path, root, tostring(base_ref), #changed)
    )
  end
  return table.concat(lines, "\n")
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
---@param finish fun(ok?: boolean, err?: string, completed?: boolean)
local function spawn_agent(name, adapter, text, cwd, finish)
  if active_agent then
    M.cancel()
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
      table.insert(argv, part)
      table.insert(display_argv, part)
    end
  end
  if not adapter.stdin and not has_placeholder then
    table.insert(argv, text)
    table.insert(display_argv, "<prompt>")
  end
  local seconds = timeout_seconds()
  ---@type string[]
  local stderr_lines = {}
  ---@type { name: string, job: number, timer: userdata|nil, finish: fun(ok?: boolean, err?: string, completed?: boolean) }
  local state = { name = name, job = 0, timer = nil, finish = finish }
  local log_output = agent_output_logger(name)
  local job = vim.fn.jobstart(argv, {
    cwd = cwd,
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
function M.deliver(text, done, cwd)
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
  spawn_agent(name, adapter, text, cwd or vim.fn.getcwd(), finish)
end

---Configured tour path and current repository root.
---@return string path
---@return string root
function M.context()
  local root = tour_mod.git_root(vim.fn.getcwd()) or vim.fn.getcwd()
  local path = tour_mod.default_path()
  -- A stored tour lives outside the repo; make its directory before the
  -- agent is told to write there, since not every writer creates parents.
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  return path, root
end

---Ask an agent for a tour at `path` (from `M.context`, computed once by the
---caller): build the prompt for `root` and deliver it (failures still
---report). Watching for the file the agent writes is the caller's job
---(`on_requested` fires on delivery; its third argument, `completed`,
---marks a delivery that already ran to completion and wrote the file).
---@param path string absolute tour file path
---@param root string repository root the tour steps are relative to
---@param on_requested fun(path: string, root: string, completed: boolean)
---@param on_failed? fun(err: string)
---@param base? string explicit diff base for this request
function M.request(path, root, on_requested, on_failed, base)
  local text = M.build(path, root, base)
  M.deliver(text, function(ok, err, completed)
    if not ok then
      -- A cancel is the user taking the request back, not a failure.
      if err ~= "cancelled" then
        notify("Failed to send debrief request: " .. tostring(err or "sink reported failure"), vim.log.levels.ERROR)
      end
      if on_failed then
        on_failed(err or "sink reported failure")
      end
      return
    end
    on_requested(path, root, completed == true)
  end, root)
end

return M
