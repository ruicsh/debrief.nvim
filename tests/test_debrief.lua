-- Run with `just test` (nvim --headless -u NONE --noplugin -l tests/test_debrief.lua).
vim.opt.rtp:append(vim.fn.getcwd())

local tour_mod = require("debrief.tour")
local hud = require("debrief.hud")
local render_mod = require("debrief.render")
local icons_mod = require("debrief.icons")
local prompt_mod = require("debrief.prompt")
local agent_mod = require("debrief.agent")
-- vim.uv arrived in 0.10; 0.9 exposes the same libuv binding as vim.loop.
local uv = vim.uv or vim.loop

local checks = 0
local function eq(actual, expected, msg)
  checks = checks + 1
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", msg, vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function contains(haystack, needle, msg)
  checks = checks + 1
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error(string.format("%s: %q not found in %s", msg, needle, vim.inspect(haystack)), 2)
  end
end

-- Dummy clipboard provider (tee/cat verbs, POSIX only) for the suite:
-- headless CI may have no xclip/wl-copy/pbcopy, and provider detection
-- caches on first use, so this must land before any setreg("+") below.
local clip_capture_path = vim.fn.tempname()
if vim.fn.has("win32") == 0 then
  vim.fn.writefile({}, clip_capture_path)
  vim.g.clipboard = {
    name = "debrief-test",
    copy = { ["+"] = "tee " .. clip_capture_path, ["*"] = "tee " .. clip_capture_path },
    paste = { ["+"] = "cat " .. clip_capture_path, ["*"] = "cat " .. clip_capture_path },
  }
end

-- Bare 0.9 sets no Normal colours, which cursor.define() needs for its
-- foreground fallback (DebriefCurrent is background-only); give Normal
-- explicit colours so the HUD cursor recolour path runs on every
-- supported version. A helper, not a main() local: main is at Lua's
-- 200-local limit.
local function ensure_normal_colors()
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  if normal.fg == nil or normal.bg == nil then
    vim.api.nvim_set_hl(0, "Normal", { fg = 0xFFFFFF, bg = 0x000000 })
  end
end

---Per-adapter permission grants, driven through fake CLIs: each adapter
---must run with only read-only git, file reads, and the tour write.
---A top-level function (not nested in main) for the 200-local limit.
---@param fakebin string
---@param fake_agent fun(name: string, body: string)
local function permission_agent_tests(fakebin, fake_agent)
  -- Permission fakes write a replacement tour before exiting 0, so a
  -- successful run's tour lands at perm_tour (in fakebin, the deliver cwd).
  ---@type table<string, boolean|nil>
  local permission_names = {
    opencode = true,
    claude = true,
    copilot = true,
    codex = true,
    agy = true,
    grok = true,
    ["kiro-cli"] = true,
    qwen = true,
    goose = true,
    muse = true,
  }
  local function permission_fake_agent(name, body)
    if permission_names[name] then
      body =
        body:gsub("exit 0", 'printf \'%%s\\n\' \'{"title":"ok","steps":[]}\' > "' .. fakebin .. '/tour.json"\nexit 0')
    end
    fake_agent(name, body)
  end

  -- permissions: claude gets git diff/status only and its file edits
  -- scoped to the exact tour path handed to deliver. The prompt must
  -- precede --allowedTools (a following prompt is read as a flag value
  -- on claude-code 2.1.x), and the scoping rule is Edit(path): a
  -- Write(path) rule matches no file permission check there.
  permission_fake_agent("claude", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/claude_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "claude" })
  local perm_tour, perm_delivered, perm_args
  perm_tour = fakebin .. "/tour.json"
  vim.fn.writefile({ "stale" }, perm_tour)
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "claude permissions delivery reports back"
  )
  eq(perm_delivered, true, "claude permissions delivery succeeds")
  eq(vim.fn.filereadable(perm_tour), 1, "successful claude run writes a replacement tour")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/claude_args_seen.txt"), "\n")
  contains(
    perm_args,
    "Bash(git diff *),Bash(git status *),Read(" .. fakebin .. "/**),Edit(" .. perm_tour .. ")",
    "claude tools allow read-only git and Edit at the tour path only"
  )
  eq(perm_args:find(",Edit,", 1, true), nil, "claude gets no unscoped Edit tool")
  contains(perm_args, "-p\nx\n--allowedTools", "claude prompt precedes --allowedTools")
  eq(perm_args:find("Bash(git *)", 1, true), nil, "claude git grant names diff/status only")

  -- permissions: copilot runs a restricted tool set (no allow-all) with
  -- shell limited to git diff/status and the tour dir added. Its edit
  -- tool is apply_patch, but the permission kind that governs it is
  -- write(path) — an apply_patch rule matches nothing (verified against
  -- copilot 1.0.129) — so the tour write stays scoped by exact path.
  permission_fake_agent("copilot", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/copilot_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "copilot" })
  perm_tour = fakebin .. "/tour.json"
  vim.fn.writefile({ "stale" }, perm_tour)
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "copilot permissions delivery reports back"
  )
  eq(perm_delivered, true, "copilot permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/copilot_args_seen.txt"), "\n")
  contains(perm_args, "--available-tools=apply_patch,bash,view", "copilot exposes apply_patch/bash/view")
  contains(perm_args, "--disable-builtin-mcps", "copilot disables builtin MCP servers")
  contains(
    perm_args,
    "--allow-tool=read,write(" .. perm_tour .. "),shell(git diff:*),shell(git status:*)",
    "copilot allows read, tour write, and git diff/status shell only"
  )
  contains(perm_args, "--add-dir\n" .. fakebin, "copilot gets the tour directory added")
  eq(perm_args:find("--allow-all-tools", 1, true), nil, "copilot runs no allow-all grant")
  eq(vim.fn.filereadable(perm_tour), 1, "successful copilot run writes a replacement tour")

  -- permissions: codex keeps its workspace sandbox and gains the tour
  -- directory as an added writable root.
  permission_fake_agent(
    "codex",
    "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/codex_args_seen.txt\nexit 0"
  )
  agent_mod.setup({ agent = "codex" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "codex permissions delivery reports back"
  )
  eq(perm_delivered, true, "codex permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/codex_args_seen.txt"), "\n")
  contains(perm_args, "--sandbox\nworkspace-write", "codex keeps the workspace-write sandbox")
  contains(perm_args, "--add-dir\n" .. fakebin, "codex gets the tour directory added")

  -- permissions: antigravity runs accept-edits (no skip-permissions);
  -- per-run --settings allow only git diff/status commands and the tour
  -- write, and the tour directory joins the workspace via --add-dir.
  -- A wildcard write deny would also block the tour allow (deny rules
  -- outrank allow rules wholesale on agy; verified empirically).
  permission_fake_agent("agy", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/agy_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "antigravity" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "antigravity permissions delivery reports back"
  )
  eq(perm_delivered, true, "antigravity permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/agy_args_seen.txt"), "\n")
  contains(perm_args, "--mode\naccept-edits", "antigravity runs accept-edits mode")
  contains(perm_args, "--add-dir\n" .. fakebin, "antigravity adds the tour directory to the workspace")
  contains(perm_args, "--settings\n", "antigravity gets per-run settings JSON")
  contains(perm_args, '"command(git diff)"', "antigravity settings allow git diff only")
  contains(perm_args, '"command(git status)"', "antigravity settings allow git status only")
  contains(perm_args, "write_file(" .. perm_tour .. ")", "antigravity settings allow the tour write")
  eq(perm_args:find("dangerously", 1, true), nil, "antigravity runs no skip-permissions grant")

  -- permissions: a tour path with rule-breaking syntax (a closing paren)
  -- refuses the antigravity request instead of emitting broken settings:
  -- the path is embedded in a write_file(...) rule, not a cmd placeholder.
  agent_mod.setup({ agent = "antigravity" })
  perm_tour = fakebin .. "/to)ur.json"
  vim.fn.writefile({ "stale" }, perm_tour)
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok, sent_err)
    perm_delivered, perm_args = sent_ok, sent_err
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "antigravity unexpressible-path delivery reports back"
  )
  eq(perm_delivered, false, "antigravity refuses a tour path its settings rules cannot express")
  contains(perm_args or "", "settings rules", "antigravity refusal names the cause")
  eq(vim.fn.filereadable(perm_tour), 1, "refused delivery keeps the stale tour")

  -- permissions: grok runs single-turn (-p) with claude-style allow rules:
  -- read-only git shell, reads, and Edit scoped to the exact tour path;
  -- the tour directory joins the workspace via --add-dir. The prompt
  -- precedes the rules so it cannot be swallowed as a flag value.
  permission_fake_agent("grok", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/grok_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "grok" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "grok permissions delivery reports back"
  )
  eq(perm_delivered, true, "grok permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/grok_args_seen.txt"), "\n")
  contains(perm_args, "-p\nx\n--allowedTools", "grok prompt precedes --allowedTools")
  contains(
    perm_args,
    "Bash(git diff *),Bash(git status *),Read(" .. fakebin .. "/**),Edit(" .. perm_tour .. ")",
    "grok tools allow read-only git and Edit at the tour path only"
  )
  contains(perm_args, "--add-dir\n" .. fakebin, "grok adds the tour directory to the workspace")
  eq(perm_args:find("always-approve", 1, true), nil, "grok runs no always-approve grant")
  eq(perm_args:find("bypassPermissions", 1, true), nil, "grok runs no bypass-permissions grant")

  -- permissions: kiro runs chat --no-interactive with only the read/write
  -- tools trusted (no trust-all-tools); git shell rides kiro's default
  -- read-only allowances, since --trust-tools is tool-scoped, not
  -- path-scoped (verified from kiro-cli help; no login to test runs).
  permission_fake_agent("kiro-cli", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/kiro_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "kiro" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "kiro permissions delivery reports back"
  )
  eq(perm_delivered, true, "kiro permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/kiro_args_seen.txt"), "\n")
  contains(perm_args, "chat\n--no-interactive", "kiro runs chat no-interactive")
  contains(perm_args, "--trust-tools=fs_read,fs_write", "kiro trusts only read/write tools")
  contains(perm_args, "\nx", "kiro receives the prompt as the chat input")
  eq(perm_args:find("trust-all-tools", 1, true), nil, "kiro runs no trust-all-tools grant")

  -- permissions: qwen runs Ask Permissions (default) headless, where
  -- shell/edit/write tools are excluded unless an allow rule keeps them
  -- available: git-only Bash rules plus Read plus a path-scoped Edit
  -- rule (Edit covers write_file; // is qwen's absolute-path prefix).
  permission_fake_agent("qwen", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/qwen_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "qwen" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "qwen permissions delivery reports back"
  )
  eq(perm_delivered, true, "qwen permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/qwen_args_seen.txt"), "\n")
  contains(perm_args, "--approval-mode\ndefault", "qwen runs Ask Permissions mode")
  contains(perm_args, "Bash(git diff *)", "qwen allows git diff shell only")
  contains(perm_args, "Bash(git status *)", "qwen allows git status shell only")
  contains(perm_args, "Edit(/" .. perm_tour .. ")", "qwen Edit rule scopes writes to the tour path")
  contains(perm_args, "--include-directories\n" .. fakebin, "qwen includes the tour directory")
  contains(perm_args, "x\n--approval-mode", "qwen prompt precedes the array-valued --allowed-tools flags")
  eq(perm_args:find("yolo", 1, true), nil, "qwen runs no yolo approval mode")

  -- permissions: goose runs one-shot (`run -t`) with only the developer
  -- extension (no profile extensions) and GOOSE_MODE pinned to
  -- smart_approve via the env layer, overriding goose's approve-everything
  -- auto default; shell/file tools stay unscoped (no sandbox).
  permission_fake_agent(
    "goose",
    "#!/bin/sh\nprintf '%s\\n' \"$@\" > "
      .. fakebin
      .. "/goose_args_seen.txt\nprintf '%s' \"$GOOSE_MODE\" > "
      .. fakebin
      .. "/goose_env_seen.txt\nexit 0"
  )
  agent_mod.setup({ agent = "goose" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "goose permissions delivery reports back"
  )
  eq(perm_delivered, true, "goose permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/goose_args_seen.txt"), "\n")
  contains(perm_args, "run\n--no-session", "goose runs one-shot with no session file")
  contains(perm_args, "--no-profile", "goose loads no profile extensions")
  contains(perm_args, "--with-builtin\ndeveloper", "goose enables only the developer extension")
  contains(perm_args, "-t\nx", "goose receives the prompt via -t")
  eq(
    table.concat(vim.fn.readfile(fakebin .. "/goose_env_seen.txt"), "\n"),
    "smart_approve",
    "goose runs with GOOSE_MODE pinned to smart_approve"
  )

  -- permissions: muse runs one headless prompt (`exec`) with tool
  --approval prompts disabled but the OS sandbox left on (no --yolo,
  -- which would disable both); writes stay unscoped by path.
  permission_fake_agent("muse", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/muse_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "muse" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "muse permissions delivery reports back"
  )
  eq(perm_delivered, true, "muse permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/muse_args_seen.txt"), "\n")
  contains(perm_args, "exec\nx\n--disable-approval", "muse runs exec with approval prompts disabled")
  eq(perm_args:find("yolo", 1, true), nil, "muse runs no yolo grant")
  eq(perm_args:find("disable-sandbox", 1, true), nil, "muse keeps the sandbox on")

  -- permissions: a tour path carrying tool-pattern syntax (a comma)
  -- refuses the claude request instead of widening Write to every path.
  agent_mod.setup({ agent = "claude" })
  perm_tour = fakebin .. "/to,ur.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok, sent_err)
    perm_delivered, perm_args = sent_ok, sent_err
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "claude unexpressible-path delivery reports back"
  )
  eq(perm_delivered, false, "claude refuses a tour path its Write pattern cannot express")
  contains(perm_args or "", "cannot be expressed", "claude refusal names the cause")

  -- data-loss: a direct agent failure restores the previous tour instead
  -- of deleting it, while a success with no written tour also restores it.
  permission_fake_agent("claude", "#!/bin/sh\nexit 1")
  agent_mod.setup({ agent = "claude" })
  perm_tour = fakebin .. "/failure-tour.json"
  vim.fn.writefile({ "previous" }, perm_tour)
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "failed agent delivery reports back"
  )
  eq(perm_delivered, false, "failed agent delivery is unsuccessful")
  eq(vim.fn.filereadable(perm_tour), 1, "failed agent restores the previous tour")
  eq(vim.fn.readfile(perm_tour)[1], "previous", "failed agent restores the previous tour content")

  -- data-loss, success half: an agent exiting 0 without writing the tour
  -- at perm_tour also restores the previous tour (and reports failure).
  permission_fake_agent("claude", "#!/bin/sh\nexit 0")
  agent_mod.setup({ agent = "claude" })
  perm_tour = fakebin .. "/nowrite-tour.json"
  vim.fn.writefile({ "previous" }, perm_tour)
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "no-write agent delivery reports back"
  )
  eq(perm_delivered, false, "agent that wrote no tour is unsuccessful")
  eq(vim.fn.filereadable(perm_tour), 1, "no-write agent restores the previous tour")
  eq(vim.fn.readfile(perm_tour)[1], "previous", "no-write agent restores the previous tour content")

  -- permissions: with no tour path, the scoped pattern falls back to the
  -- bare tool name for the tour rule only; sibling Bash(git ...) groups
  -- in the same element stay intact (never collapse to a bare Bash grant).
  permission_fake_agent("claude", "#!/bin/sh\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/claude_args_seen.txt\nexit 0")
  agent_mod.setup({ agent = "claude" })
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "claude nil-tour delivery reports back"
  )
  eq(perm_delivered, true, "claude nil-tour delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/claude_args_seen.txt"), "\n")
  contains(
    perm_args,
    "Bash(git diff *),Bash(git status *),Read(" .. fakebin .. "/**)",
    "claude nil tour path drops only the tour group"
  )
  eq(perm_args:find("Edit(", 1, true), nil, "claude nil tour path leaves no scoped Edit rule")
  eq(perm_args:find("Bash,", 1, true), nil, "claude nil tour path grants no bare Bash")

  -- permissions: opencode runs no --auto; an injected env permission
  -- layer allows git diff/status, reads, and the tour write only.
  permission_fake_agent(
    "opencode",
    "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' \"$@\" > "
      .. fakebin
      .. "/opencode_args_seen.txt\nprintf '%s\\n' \"$OPENCODE_CONFIG_CONTENT\" > "
      .. fakebin
      .. "/perm_args.txt\nprintf '%s\\n' \"$OPENCODE_PERMISSION\" >> "
      .. fakebin
      .. "/perm_args.txt\nexit 0"
  )
  agent_mod.setup({ agent = "opencode" })
  perm_tour = fakebin .. "/tour.json"
  perm_delivered = nil
  agent_mod.deliver("x", function(sent_ok)
    perm_delivered = sent_ok
  end, fakebin, perm_tour)
  eq(
    vim.wait(3000, function()
      return perm_delivered ~= nil
    end, 50),
    true,
    "opencode permissions delivery reports back"
  )
  eq(perm_delivered, true, "opencode permissions delivery succeeds")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/opencode_args_seen.txt"), "\n")
  eq(perm_args:find("--auto", 1, true), nil, "opencode runs no auto-approve grant")
  perm_args = table.concat(vim.fn.readfile(fakebin .. "/perm_args.txt"), "\n")
  contains(perm_args, "git diff *", "opencode env layer allows git diff")
  contains(perm_args, "git status *", "opencode env layer allows git status")
  contains(perm_args, perm_tour, "opencode env layer allows the tour write")
end

---Prompt lockfile exclusion: lockfiles stay out of the baked diff
---(neither spending the numbered cap nor tripping the oversized skip)
---and out of the main changed-files lists, for both the worktree and a
---committed round vs a base; they are named in their own excluded
---section, and the prompt exempts them from the deleted/renamed step
---rules. A top-level function (not nested in main) for the 200-local
---limit; `run_git` is main's local fixture runner.
---@param run_git fun(args: string[])
local function lockfile_prompt_tests(run_git)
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

  local lock_repo = vim.fn.tempname()
  vim.fn.mkdir(lock_repo, "p")
  run_git({ "git", "init", "-q", "-b", "main", lock_repo })
  vim.fn.writefile({ "local a = 1" }, lock_repo .. "/src.lua")
  vim.fn.writefile({ '"lockfileVersion": 3' }, lock_repo .. "/package-lock.json")
  vim.fn.mkdir(lock_repo .. "/sub", "p")
  vim.fn.writefile({ "nested lock" }, lock_repo .. "/sub/yarn.lock")
  commit_all(lock_repo, "initial")
  vim.fn.writefile({ "local a = 1", "local function compute()", "end" }, lock_repo .. "/src.lua")
  local lock_lines = { '"lockfileVersion": 3' }
  for i = 2, 10002 do
    lock_lines[i] = '"sentinel' .. i .. '": 1,'
  end
  vim.fn.writefile(lock_lines, lock_repo .. "/package-lock.json")
  vim.fn.writefile({ "nested lock changed sentinel" }, lock_repo .. "/sub/yarn.lock")
  local lock_text = prompt_mod.build(lock_repo .. "/.debrief.json", lock_repo)
  contains(lock_text, "+2:local function compute()", "lockfile churn does not crowd out the baked diff")
  eq(lock_text:find("sentinel10000", 1, true), nil, "baked diff carries no lockfile lines")
  eq(lock_text:find("diff too large to bake", 1, true), nil, "lockfile churn does not trip the oversized skip")
  contains(lock_text, "excluding lockfiles", "prompt tells the agent to exclude lockfiles from its own inspection")
  contains(
    lock_text,
    "exclude those exact paths from any git diff you run yourself",
    "prompt tells the agent to keep lockfiles out of its own diff runs"
  )
  contains(lock_text, "Lockfiles changed (excluded from the diff", "lockfiles get their own excluded section")
  local lock_heading_at = lock_text:find("Lockfiles changed (excluded from the diff", 1, true)
  local lock_name_at = lock_text:find("package-lock.json", 1, true)
  eq(
    lock_name_at ~= nil and lock_name_at > lock_heading_at,
    true,
    "root lockfile is named only under the excluded heading"
  )
  contains(lock_text:sub(assert(lock_heading_at)), "sub/yarn.lock", "nested lockfile is named in the excluded section")
  contains(
    lock_text,
    "except lockfiles, which get none even when deleted or renamed",
    "prompt exempts lockfiles from the deleted/renamed step rule"
  )
  contains(
    lock_text,
    "never skip a deleted or renamed non-lockfile file",
    "prompt scopes the never-skip rule to non-lockfiles"
  )

  -- The same exclusion holds for a committed round vs a base: the
  -- vs-base list splits lockfiles out and the committed numbered diff
  -- carries no lockfile lines.
  run_git({ "git", "-C", lock_repo, "checkout", "-qb", "feature" })
  commit_all(lock_repo, "round")
  local based_text = prompt_mod.build(lock_repo .. "/.debrief.json", lock_repo, "main")
  contains(based_text, "+2:local function compute()", "based prompt bakes the committed diff without lockfiles")
  eq(based_text:find("sentinel10000", 1, true), nil, "based prompt bakes no committed lockfile lines")
  local vs_base_at = based_text:find("Changed files vs main", 1, true)
  local based_lock_heading_at = based_text:find("Lockfiles changed (excluded from the diff", vs_base_at, true)
  local based_lock_at = based_text:find("package-lock.json", vs_base_at, true)
  eq(
    based_lock_at ~= nil and based_lock_heading_at ~= nil and based_lock_at > based_lock_heading_at,
    true,
    "committed lockfile is named only under the excluded heading after the vs-base list"
  )
  vim.fn.delete(lock_repo, "rf")

  -- Classification is by the new path: renaming a file onto a lockfile
  -- name counts as a lockfile (pinned behavior).
  local rename_lock_repo = vim.fn.tempname()
  vim.fn.mkdir(rename_lock_repo, "p")
  run_git({ "git", "init", "-q", "-b", "main", rename_lock_repo })
  vim.fn.writefile({ "notes" }, rename_lock_repo .. "/notes.txt")
  commit_all(rename_lock_repo, "initial")
  run_git({ "git", "-C", rename_lock_repo, "mv", "notes.txt", "yarn.lock" })
  local rename_lock_text = prompt_mod.build(rename_lock_repo .. "/.debrief.json", rename_lock_repo)
  local rename_heading_at = rename_lock_text:find("Lockfiles changed (excluded from the diff", 1, true)
  contains(
    rename_lock_text:sub(assert(rename_heading_at)),
    "notes.txt -> yarn.lock",
    "renaming onto a lockfile name counts as a lockfile"
  )
  eq(
    rename_lock_text:find("notes", 1, true) > rename_heading_at,
    true,
    "rename onto a lockfile name stays out of the main list"
  )
  vim.fn.delete(rename_lock_repo, "rf")
end

local function main()
  -- parse: the documented schema, with line numbers as numbers.
  local root = "/repo"
  local parsed, err = tour_mod.parse({
    title = "Auth refactor",
    summary = "Session handling moved",
    steps = {
      { file = "src/api.ts", line = 10, end_line = 20, why = "Entry point validates the session." },
      { file = "src/auth.ts", line = 3, why = "Core session logic lives here." },
    },
  }, root, root .. "/.debrief.json")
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
  local bare = assert(tour_mod.parse({
    steps = {
      { file = "a.lua", line = 7, why = "First step." },
      { file = "b.lua", line = 9, end_line = 4, why = "End before start clamps." },
    },
  }, root, root .. "/.debrief.json"))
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
    local junk = anchor_tour({ file = "main.lua", line = 3, anchor = 42, why = "Junk anchor." })
    eq(assert(junk.steps[1]).anchor, nil, "non-string anchor drops instead of failing the load")
    eq(assert(junk.steps[1]).line, 3, "junk anchor keeps the hinted line")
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

  -- parse: stored meta (timestamp/repo/branch/head) is kept; junk meta
  -- drops to nil instead of failing a load whose steps are fine.
  local meta_tour = assert(tour_mod.parse({
    timestamp = 1730000000,
    repo = "/repo",
    branch = "feat/test",
    head = "abc1234",
    steps = { { file = "a.lua", line = 1, why = "Meta step." } },
  }, root, "/store/tour.json"))
  eq(meta_tour.timestamp, 1730000000, "parse keeps timestamp")
  eq(meta_tour.repo, "/repo", "parse keeps repo")
  eq(meta_tour.branch, "feat/test", "parse keeps branch")
  eq(meta_tour.head, "abc1234", "parse keeps head")
  local junk_meta = assert(tour_mod.parse({
    timestamp = "1730000000",
    HEAD = "abc1234",
    steps = { { file = "a.lua", line = 1, why = "Junk meta step." } },
  }, root, "/t.json"))
  eq(junk_meta.timestamp, nil, "parse drops a string timestamp")
  eq(junk_meta.head, nil, "parse ignores the HEAD alias")
  eq(junk_meta.repo, root, "parse repo defaults to the resolution root")

  -- parse: a deleted step keeps its kind, is never missing, and a literal
  -- % in a path is not expanded. Only `kind` names the role.
  local deleted_tour = assert(tour_mod.parse({
    steps = {
      { file = "gone.ts", line = 1, why = "Removed.", kind = "deleted" },
      { file = "alsogone.ts", line = 1, why = "Also removed.", status = "removed" },
    },
  }, root, root .. "/.debrief.json"))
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

  -- hud lines: 1-row/1-col padding, location first, why wrapped and
  -- indented, ranges per step (offset by the top padding row).
  local lines, ranges, files = render_mod.lines(parsed, 40)
  eq(lines[1], "", "hud top padding row")
  eq(lines[2], "  Session handling moved", "hud renders the summary under the top padding")
  eq(lines[3], "", "hud separates the summary from the steps")
  eq(lines[4], " 1. src/api.ts:10-20", "hud location line padded left")
  local why_line = assert(lines[5])
  contains(why_line, "Entry point validates", "hud why line")
  eq(why_line:sub(1, 4), "    ", "hud why line padded and indented")
  eq(lines[#lines], "", "hud bottom padding row")
  local first_range = assert(ranges[1])
  local second_range = assert(ranges[2])
  eq(first_range.first, 4, "hud first step starts after summary and separator")
  eq(second_range.first > first_range.last, true, "hud second step follows the first")
  do
    -- blank why: no indented blank row under the location line.
    bad = assert(tour_mod.parse({ steps = { { file = "a.lua", line = 1 } } }, root, "/t.json"))
    eq(#render_mod.lines(bad, 40), 3, "hud blank why renders no why row")
  end
  -- filename spans: byte offsets into the location line, filename only.
  local first_file = assert(files[1])
  eq(
    assert(lines[first_file.row]):sub(first_file.col_start + 1, first_file.col_end),
    "src/api.ts",
    "hud filename span covers the first step file"
  )
  eq(first_file.row, first_range.first, "hud filename span sits on the location row")
  do
    -- select: a fourth destructure local would breach the 200-local limit.
    local first_line_range = assert(select(4, render_mod.lines(parsed, 40))[1])
    eq(
      assert(lines[first_line_range.row]):sub(first_line_range.col_start + 1, first_line_range.col_end),
      ":10-20",
      "hud line range span covers the first step range"
    )
    eq(first_line_range.col_start, first_file.col_end, "hud line range starts where the filename ends")
  end

  -- hud lines: a location longer than the width truncates instead of wrapping.
  local long_tour = assert(tour_mod.parse({
    steps = { { file = "very/long/path/to/some/file.lua", line = 12, why = "Why." } },
  }, "/repo", "/repo/.debrief.json"))
  local long_lines, _, long_files = render_mod.lines(long_tour, 20)
  local long_loc = assert(long_lines[2])
  eq(#long_loc <= 20, true, "hud long location truncated to width")
  contains(long_loc, "...", "hud long location ends with ellipsis")
  local long_file = assert(long_files[1])
  eq(
    long_loc:sub(long_file.col_start + 1, long_file.col_end),
    "ve...file.lua",
    "hud filename span covers the truncated filename, not the line suffix"
  )
  do
    local long_line_range = assert(select(4, render_mod.lines(long_tour, 20))[1])
    eq(
      long_loc:sub(long_line_range.col_start + 1, long_line_range.col_end),
      ":12",
      "hud line range span covers the suffix after a truncated filename"
    )
  end

  -- hud lines: a tour without a summary starts straight at step 1, and a
  -- long summary is capped instead of pushing every step off the HUD.
  local bare_lines = render_mod.lines(bare, 40)
  eq(bare_lines[2], " 1. a.lua:7", "hud without summary starts at first step")
  local long_summary = assert(tour_mod.parse({
    summary = string.rep("word ", 40),
    steps = { { file = "a.lua", line = 1, why = "Why." } },
  }, root, "/t.json"))
  local capped = render_mod.lines(long_summary, 20)
  local capped_step_row
  for i, line in ipairs(capped) do
    if line:find("1. a.lua:1", 1, true) then
      capped_step_row = i
      break
    end
  end
  eq(capped_step_row ~= nil and capped_step_row <= 6, true, "hud caps rendered summary lines")
  contains(table.concat(capped, "\n"), "...", "hud capped summary ends with ellipsis")

  -- hud lines: a multibyte summary word is cut by display columns, not
  -- bytes, so no line exceeds the HUD width or splits a character.
  local wide_summary = assert(tour_mod.parse({
    summary = string.rep("é", 30),
    steps = { { file = "a.lua", line = 1, why = "Why." } },
  }, root, "/t.json"))
  local wide_lines = render_mod.lines(wide_summary, 20)
  local wide_ok = false
  for _, line in ipairs(wide_lines) do
    if line:find("...", 1, true) or line:find("é", 1, true) then
      wide_ok = vim.fn.strdisplaywidth(line) <= 20
    end
  end
  eq(wide_ok, true, "hud truncates multibyte summary by display width")

  -- why box: rounded border, padded content, every line the same width.
  local box = render_mod.why_box("one two three four five six seven", 20)
  local box_top = assert(box[1])
  eq(box_top[1][2], "DebriefWhy", "why box borders use DebriefWhy")
  eq(box_top[1][1]:find("^╭") ~= nil, true, "why box opens with a rounded corner")
  eq(box[#box][1][1]:find("^╰") ~= nil, true, "why box closes with a rounded corner")
  local box_width = vim.fn.strdisplaywidth(box_top[1][1])
  local box_even = true
  for _, vline in ipairs(box) do
    if vim.fn.strdisplaywidth(vline[1][1]) ~= box_width then
      box_even = false
    end
  end
  eq(box_even, true, "why box lines are padded to one width")
  local capped_box = render_mod.why_box(string.rep("word ", 30), 200)
  local capped_ok = true
  for _, vline in ipairs(capped_box) do
    if vim.fn.strdisplaywidth(vline[1][1]) > 84 then
      capped_ok = false
    end
  end
  eq(capped_ok, true, "why box wraps at 80 columns regardless of requested width")

  -- hud lines + missing check: a missing step file is marked in the HUD
  -- and reported by index, without failing the load.
  local missing_lines = render_mod.lines(parsed, 40, { [2] = true })
  local span_status = assert(select(5, render_mod.lines(parsed, 40, { [2] = true }))[2])
  eq(
    assert(missing_lines[span_status.row]):sub(span_status.col_start + 1, span_status.col_end),
    "!",
    "hud marks a missing step with ! just before its filename"
  )
  span_status = assert(select(5, render_mod.lines(parsed, 40, { [2] = true }))[1])
  eq(span_status.col_start, span_status.col_end, "hud gives an unmarked step no status icon")
  local deleted_lines = render_mod.lines(deleted_tour, 40)
  local tagged_deleted = false
  for _, line in ipairs(deleted_lines) do
    if line:find("1. D gone.ts:1", 1, true) then
      tagged_deleted = line:find("[deleted]", 1, true) ~= nil
    end
  end
  eq(tagged_deleted, false, "hud puts no [deleted] tag on a deleted step")
  span_status = assert(select(5, render_mod.lines(deleted_tour, 40))[1])
  eq(
    assert(deleted_lines[span_status.row]):sub(span_status.col_start + 1, span_status.col_end),
    "D",
    "hud puts D just before the filename of a deleted step"
  )
  eq(span_status.group, "DebriefStatus", "render names the deleted status group")
  do
    -- hud lines: on a narrow HUD the D status survives truncation.
    local narrow_tour = assert(tour_mod.parse({
      steps = {
        { file = "very/long/path/to/some/file.lua", line = 12, why = "Removed.", kind = "deleted" },
      },
    }, "/repo", "/repo/.debrief.json"))
    local narrow_lines = render_mod.lines(narrow_tour, 20)
    local narrow_loc = assert(narrow_lines[2])
    eq(narrow_loc:find(" D ", 1, true) ~= nil, true, "hud keeps the D status at a narrow width")
    eq(vim.fn.strdisplaywidth(narrow_loc) <= 20, true, "hud narrow deleted location fits the width")
  end
  do
    -- parse + hud lines: a renamed step names the new path in `file` and
    -- the old one in `old_file` (canonical spellings only; alias spellings
    -- and the arrow form are plain values, junk drops). The HUD shows
    -- old -> new with M just before the filename (D for deleted); a
    -- missing mark wins over M, and no tag trails.
    local renamed_tour = assert(tour_mod.parse({
      steps = {
        { file = "new.lua", old_file = "old.lua", line = 2, why = "Moved.", kind = "renamed" },
        { file = "c.lua", renamed_from = "b.lua", line = 1, why = "Also moved.", kind = "rename" },
        { file = "e.lua -> d.lua", line = 1, why = "Arrow form.", kind = "renamed" },
        { file = "f.lua", old_file = 42, line = 1, why = "Junk old path drops.", kind = "renamed" },
        { file = "h.lua", from = "g.lua", line = 1, why = "Boolean flag.", renamed = true },
        { file = "j.lua", old_file = "i.lua", line = 1, why = "Moved spelling.", kind = "moved" },
        { file = "l.lua", old_file = "k.lua", line = 1, why = "Core kind, moved file.", kind = "core" },
        { file = "o.lua -> n.lua", old_file = "n.lua", line = 1, why = "Arrow with stale old.", kind = "renamed" },
        { file = "p.lua", old_file = "p.lua", line = 1, why = "Same old and new.", kind = "renamed" },
      },
    }, root, root .. "/.debrief.json"))
    local renamed_step = assert(renamed_tour.steps[1])
    eq(renamed_step.kind, "renamed", "parse keeps renamed kind")
    eq(renamed_step.file, "new.lua", "parse keeps the new path as file")
    eq(renamed_step.old_file, "old.lua", "parse keeps old_file")
    eq(renamed_step.abs_path, "/repo/new.lua", "parse resolves a renamed step to the new path")
    eq(assert(renamed_tour.steps[2]).kind, "rename", "parse keeps a non-canonical kind as a plain label")
    eq(assert(renamed_tour.steps[2]).old_file, nil, "parse ignores the renamed_from alias")
    local arrow_step = assert(renamed_tour.steps[3])
    eq(arrow_step.file, "e.lua -> d.lua", "parse keeps the arrow form as a plain path")
    eq(arrow_step.old_file, nil, "parse arrow form gives no old_file")
    eq(assert(renamed_tour.steps[4]).old_file, nil, "parse drops a non-string old_file")
    eq(assert(renamed_tour.steps[5]).kind, nil, "parse ignores a boolean renamed flag")
    eq(assert(renamed_tour.steps[5]).old_file, nil, "parse ignores the from alias")
    eq(assert(renamed_tour.steps[6]).kind, "moved", "parse keeps moved as a plain label")
    eq(assert(renamed_tour.steps[7]).kind, "core", "parse keeps a core kind beside old_file")
    eq(assert(renamed_tour.steps[7]).old_file, "k.lua", "parse keeps old_file beside a core kind")
    local arrow_stale_step = assert(renamed_tour.steps[8])
    eq(arrow_stale_step.file, "o.lua -> n.lua", "parse keeps an arrow path beside an explicit old_file")
    eq(arrow_stale_step.old_file, "n.lua", "parse keeps old_file beside a literal arrow path")
    eq(assert(renamed_tour.steps[9]).old_file, nil, "parse drops an old_file equal to file")
    local _, renamed_missing = tour_mod.missing_steps(renamed_tour)
    eq(renamed_missing, 9, "renamed steps are missing when the new path is gone")
    local renamed_lines, _, renamed_files, _, renamed_statuses = render_mod.lines(renamed_tour, 60)
    local arrow_loc, status_arrow, status_bare, tagged_renamed, status_core = nil, false, false, false, false
    for _, line in ipairs(renamed_lines) do
      if line:find("1. M old.lua -> new.lua:2", 1, true) then
        arrow_loc = line
        status_arrow = line:find(" M old.lua", 1, true) ~= nil
      end
      if line:find("4. M f.lua:1", 1, true) then
        status_bare = line:find(" M f.lua", 1, true) ~= nil
        tagged_renamed = line:find("[renamed]", 1, true) ~= nil
      end
      if line:find("7. M k.lua -> l.lua:1", 1, true) then
        status_core = line:find(" M k.lua", 1, true) ~= nil
      end
    end
    eq(arrow_loc ~= nil, true, "hud shows old -> new for a renamed step")
    eq(status_arrow, true, "hud puts M just before the filename of a renamed step")
    eq(status_bare, true, "hud puts M just before the filename without an old path")
    eq(status_core, true, "hud puts M just before the filename for an old_file beside a core kind")
    eq(tagged_renamed, false, "hud puts no [renamed] tag on a renamed step")
    local moved_status = assert(renamed_statuses[1])
    eq(
      assert(renamed_lines[moved_status.row]):sub(moved_status.col_start + 1, moved_status.col_end),
      "M",
      "render spans the M icon before the filename"
    )
    eq(moved_status.group, "DebriefStatus", "render names the moved status group")
    moved_status = assert(renamed_statuses[4])
    eq(
      assert(renamed_lines[moved_status.row]):sub(moved_status.col_start + 1, moved_status.col_end),
      "M",
      "render spans the M icon sans path"
    )
    local renamed_missing_lines, _, _, _, renamed_missing_statuses = render_mod.lines(renamed_tour, 60, { [1] = true })
    moved_status = assert(renamed_missing_statuses[1])
    eq(
      assert(renamed_missing_lines[moved_status.row]):sub(moved_status.col_start + 1, moved_status.col_end),
      "!",
      "hud missing mark wins over M just before the filename"
    )
    eq(moved_status.group, "DebriefStatus", "render names the missing status group when it wins")
    local arrow_file = assert(renamed_files[1])
    eq(
      assert(renamed_lines[arrow_file.row]):sub(arrow_file.col_start + 1, arrow_file.col_end),
      "old.lua -> new.lua",
      "hud filename span covers the whole old -> new display"
    )
    local narrow_renamed = assert(tour_mod.parse({
      steps = {
        {
          file = "very/long/path/to/some/newfile.lua",
          old_file = "very/long/path/to/some/oldfile.lua",
          line = 12,
          why = "Moved.",
          kind = "renamed",
        },
      },
    }, "/repo", "/repo/.debrief.json"))
    local narrow_renamed_lines = render_mod.lines(narrow_renamed, 20)
    eq(
      vim.fn.strdisplaywidth(assert(narrow_renamed_lines[2])) <= 20,
      true,
      "hud narrow renamed location fits the width"
    )
    eq(assert(narrow_renamed_lines[2]):find(" M ", 1, true) ~= nil, true, "hud keeps the M status at a narrow width")
  end
  local missing_set, missing_count = tour_mod.missing_steps(parsed)
  eq(missing_count, 2, "missing check counts files that do not exist")
  eq(missing_set[1], true, "missing check names the missing step index")

  -- hud lines: a long location ellipsizes the middle so the basename
  -- survives, and the pure mouse/ref helpers agree with the ranges.
  contains(long_loc, "file.lua:12", "hud long location keeps basename and line number")
  local tiny_loc_tour = assert(tour_mod.parse({
    steps = { { file = "very/long/path/to/some/file.lua", line = 123456, end_line = 1234567, why = "Why." } },
  }, root, "/t.json"))
  local tiny_lines = render_mod.lines(tiny_loc_tour, 20)
  eq(
    vim.fn.strdisplaywidth(assert(tiny_lines[2])) <= 20,
    true,
    "hud location stays within width even with a tiny budget"
  )
  local _, bare_ranges = render_mod.lines(bare, 40)
  eq(render_mod.step_at_row(assert(bare_ranges[1]).first, bare_ranges), 1, "step lookup hits the step rows")
  eq(render_mod.step_at_row(1, bare_ranges), nil, "step lookup misses padding rows")
  eq(render_mod.step_ref(assert(parsed.steps[1])), "src/api.ts:10", "step ref is file:line")

  do
    -- hud lines: also entries render as dash annex rows inside the
    -- step range, with their own spans and missing status.
    local annex_tour = assert(tour_mod.parse({
      steps = {
        {
          file = "src/main.ts",
          line = 10,
          end_line = 12,
          why = "Main why.",
          also = {
            { file = "test/main.test.ts", line = 2, end_line = 3 },
            { file = "docs/main.md", line = 1 },
          },
        },
      },
    }, root, "/t.json"))
    local annex_lines, annex_ranges, _, _, _, annex_rows =
      render_mod.lines(annex_tour, 60, nil, { [1] = { [2] = true } })
    eq(annex_lines[2], " 1. src/main.ts:10-12", "hud annex main location line")
    eq(annex_lines[4], "    - test/main.test.ts:2-3", "hud annex first row is a dash item under the why")
    eq(annex_lines[5], "    - ! docs/main.md:1", "hud annex missing row carries the ! status")
    eq(assert(annex_ranges[1]).first, 2, "hud annex step range starts at the main line")
    eq(assert(annex_ranges[1]).last, 5, "hud annex step range covers the annex rows")
    eq(render_mod.step_at_row(4, annex_ranges), 1, "step lookup hits an annex row")
    local annex_row1 = assert(annex_rows[1])
    eq(annex_row1.step, 1, "hud annex row names its step")
    eq(annex_row1.sub, 1, "hud annex row names its subindex")
    eq(annex_row1.row, 4, "hud annex row names its display row")
    eq(annex_row1.file_col_start, 6, "hud annex file span starts after the dash indent")
    local annex_row2 = assert(annex_rows[2])
    eq(annex_row2.status_group, "DebriefStatus", "hud annex missing row paints its status")
    eq(annex_row2.status_col_start, 6, "hud annex status span starts after the dash")
    eq(annex_row2.file_col_start, 8, "hud annex file span starts after dash indent and status")
  end

  do
    local annex_mod = require("debrief.annex")
    local fake_step = assert(assert(tour_mod.parse({
      steps = {
        {
          file = "a.ts",
          line = 1,
          why = "x",
          also = { { file = "b.ts" }, { file = "c.ts", kind = "deleted" }, { file = "d.ts" } },
        },
      },
    }, root, "/t.json")).steps[1])
    eq(annex_mod.count(fake_step), 4, "annex count includes the main file")
    eq(annex_mod.clamp(fake_step, 99), 3, "annex clamp caps at the last entry")
    eq(annex_mod.clamp(fake_step, -2), 0, "annex clamp floors at the main file")
    eq(annex_mod.at(fake_step, 0), fake_step, "annex at 0 is the main step")
    eq(assert(annex_mod.at(fake_step, 2)).file, "c.ts", "annex at subindex is the entry")
    eq(#annex_mod.live(fake_step, false, nil), 3, "annex live skips the deleted entry")
    eq(annex_mod.cycle(fake_step, 0, 1, 1, false, { [3] = true }), 1, "annex cycle next live entry")
    eq(annex_mod.cycle(fake_step, 0, 1, 1000001, false, { [3] = true }), 1, "annex cycle huge count by modulo")
    eq(annex_mod.cycle(fake_step, 1, -1, 1, false, nil), 0, "annex cycle prev to the main file")
    eq(annex_mod.cycle(fake_step, 2, 1, 1, false, nil), 3, "annex cycle from a deleted origin goes next live")
    eq(annex_mod.cycle(fake_step, 2, -1, 1, false, nil), 1, "annex cycle from a deleted origin goes prev live")
    eq(
      annex_mod.cycle(fake_step, 0, 1, 1, true, { [1] = true, [3] = true }),
      nil,
      "annex cycle with nothing live is nil"
    )
  end

  do
    -- hud lines: a caller-supplied icon resolver (devicons in the HUD)
    -- prefixes main and annex location lines after the status icon, with
    -- its own span + group; filenames keep their span, narrow widths
    -- keep the icon slot while the path ellipsizes.
    local seen = {}
    local function fake_icon_for(path)
      table.insert(seen, path)
      if path:match("%.ts$") then
        return "T", "DevIconTs"
      end
      if path:match("%.md$") then
        return "m", "DevIconMd"
      end
      if path == "new.py" then
        return "N", "DevIconPy"
      end
      return "", nil
    end
    local icon_tour = assert(tour_mod.parse({
      steps = {
        { file = "src/api.ts", line = 10, why = "Main.", also = { { file = "docs/api.md", line = 1 } } },
        { file = "new.py", old_file = "old.lua", line = 2, why = "Moved.", kind = "renamed" },
        { file = "plain.txt", line = 1, why = "No icon." },
      },
    }, root, "/t.json"))
    local icon_lines, _, icon_files, _, icon_statuses, icon_also, icon_spans = render_mod.lines(
      icon_tour,
      60,
      { [1] = true },
      { [1] = { [1] = true } },
      fake_icon_for
    )
    eq(icon_lines[2], " 1. ! T src/api.ts:10", "hud icon sits after the status, before the filename")
    eq(icon_lines[4], "    - ! m docs/api.md:1", "hud annex row carries its status and file icon")
    local main_icon = assert(icon_spans[1])
    eq(
      assert(icon_lines[main_icon.row]):sub(main_icon.col_start + 1, main_icon.col_end),
      "T",
      "render spans the file icon"
    )
    eq(main_icon.group, "DevIconTs", "render names the file icon group")
    local main_file = assert(icon_files[1])
    eq(
      assert(icon_lines[main_file.row]):sub(main_file.col_start + 1, main_file.col_end),
      "src/api.ts",
      "hud filename span excludes the file icon"
    )
    local main_status = assert(icon_statuses[1])
    eq(
      assert(icon_lines[main_status.row]):sub(main_status.col_start + 1, main_status.col_end),
      "!",
      "render status span survives beside the file icon"
    )
    local annex_icon = assert(icon_also[1])
    eq(
      icon_lines[annex_icon.row]:sub(annex_icon.icon_col_start + 1, annex_icon.icon_col_end),
      "m",
      "render spans the annex file icon"
    )
    eq(annex_icon.icon_group, "DevIconMd", "render names the annex file icon group")
    eq(annex_icon.status_group, "DebriefStatus", "render names the annex status beside its icon")
    eq(annex_icon.status_col_start, 6, "render annex status span starts after the dash")
    eq(
      icon_lines[annex_icon.row]:sub(annex_icon.status_col_start + 1, annex_icon.status_col_end),
      "!",
      "render spans the annex status beside its icon"
    )
    eq(annex_icon.icon_col_start, 8, "render annex icon span starts after dash and status")
    eq(annex_icon.file_col_start, 10, "render annex file span starts after dash, status, and icon")
    local renamed_icon_line = false
    for _, line in ipairs(icon_lines) do
      if line:find(" 2. M N old.lua -> new.py:2", 1, true) then
        renamed_icon_line = true
      end
    end
    eq(renamed_icon_line, true, "hud renamed icon comes from the new path")
    eq(vim.tbl_contains(seen, "new.py"), true, "icon resolver sees the new path")
    eq(vim.tbl_contains(seen, "old.lua -> new.py"), false, "icon resolver never sees the old path display")
    local plain_icon = assert(icon_spans[3])
    eq(plain_icon.group, nil, "render gives an iconless step no icon group")
    eq(plain_icon.col_end > plain_icon.col_start, false, "render gives an iconless step an empty icon span")
    local narrow_icon_lines = render_mod.lines(icon_tour, 20, nil, nil, fake_icon_for)
    eq(vim.fn.strdisplaywidth(assert(narrow_icon_lines[2])) <= 20, true, "hud narrow icon location fits the width")
    eq(assert(narrow_icon_lines[2]):find("^ 1%. T ") ~= nil, true, "hud keeps the file icon at a narrow width")
    eq(render_mod.lines(icon_tour, 60)[2], " 1. src/api.ts:10", "without a resolver the location layout is unchanged")
  end

  do
    -- devicon resolver: basename + extension into get_icon (default icon
    -- on), group passed through; a broken or absent plugin yields "".
    local seen_opts
    package.loaded["nvim-web-devicons"] = {
      get_icon = function(name, ext, opts)
        seen_opts = opts
        return "[" .. name .. "|" .. (ext or "") .. "]", "DevIconStub"
      end,
    }
    local glyph, group = icons_mod.for_path("src/deep/api.ts")
    eq(glyph, "[api.ts|ts]", "devicon resolver passes basename and extension")
    eq(group, "DevIconStub", "devicon resolver passes the group through")
    eq(seen_opts and seen_opts.default, true, "devicon resolver asks for the default icon")
    glyph = icons_mod.for_path("Makefile")
    eq(glyph, "[Makefile|]", "devicon resolver passes extensionless names whole")
    glyph = icons_mod.for_path("Src/Foo.TS")
    eq(glyph, "[Foo.TS|ts]", "devicon resolver lowercases the extension")
    package.loaded["nvim-web-devicons"] = {
      get_icon = function()
        error("boom")
      end,
    }
    glyph, group = icons_mod.for_path("a.ts")
    eq(glyph, "", "devicon resolver swallows a broken devicons")
    eq(group, nil, "broken devicons gives no group")
    package.loaded["nvim-web-devicons"] = {}
    glyph, group = icons_mod.for_path("a.ts")
    eq(glyph, "", "devicon resolver is empty without a get_icon")
    eq(group, nil, "malformed devicons gives no group")
    package.loaded["nvim-web-devicons"] = nil
    glyph, group = icons_mod.for_path("a.ts")
    eq(glyph, "", "devicon resolver is empty without the plugin")
    eq(group, nil, "absent devicons gives no group")
  end

  -- pending lines: the spinner glyph advances with the frame.
  local pending_first = table.concat(render_mod.pending_lines(60, 1), "\n")
  local pending_second = table.concat(render_mod.pending_lines(60, 2), "\n")
  contains(pending_first, "waiting for the agent", "pending lines name the wait")
  eq(pending_first == pending_second, false, "pending spinner frame changes the glyph")
  local labelled_pending = table.concat(render_mod.pending_lines(60, 1, "opencode"), "\n")
  contains(labelled_pending, "via opencode — waiting", "pending lines name the delivery label")

  -- store path (no path option set yet): one file per (repository, branch)
  -- in the data dir, revoir-style: <hash>-<sanitized branch>.json, detached
  -- keyed to the commit, and meta naming repo/branch/head/timestamp.
  local store_repo = vim.fn.tempname()
  vim.fn.mkdir(store_repo, "p")
  local function run_git(args)
    vim.fn.system(args)
    eq(vim.v.shell_error, 0, "store fixture git succeeds")
  end
  run_git({ "git", "init", "-q", "-b", "feat/test", store_repo })
  local store_root = assert(tour_mod.git_root(store_repo))
  local feat_path = tour_mod.default_path(store_repo)
  local data_prefix = vim.fn.stdpath("data") .. "/debrief/"
  eq(feat_path:sub(1, #data_prefix), data_prefix, "store tour lives in the data dir")
  eq(feat_path:sub(-#"feat_test.json"), "feat_test.json", "store tour sanitizes the branch name")
  run_git({ "git", "-C", store_root, "symbolic-ref", "HEAD", "refs/heads/other" })
  local other_path = tour_mod.default_path(store_repo)
  eq(other_path:sub(-#"-other.json"), "-other.json", "store tour follows the branch")
  eq(other_path ~= feat_path, true, "different branches get different tour files")
  run_git({
    "git",
    "-C",
    store_root,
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
  local short_head = assert(tour_mod.head_of(store_root))
  local function stamped_tour(branch, head)
    return assert(tour_mod.parse({
      branch = branch,
      head = head,
      steps = { { file = "a.lua", line = 1, why = "Stamped step." } },
    }, store_root, store_root .. "/t.json"))
  end
  local live_branch = assert(tour_mod.branch_of(store_root))
  eq(
    tour_mod.stale_reason(stamped_tour(live_branch, short_head)),
    nil,
    "stale check passes a tour naming this branch and head"
  )
  contains(
    tour_mod.stale_reason(stamped_tour(live_branch, "0000000")) or "",
    "head changed",
    "stale check names a moved head"
  )
  contains(
    tour_mod.stale_reason(stamped_tour("other-branch", short_head)) or "",
    "branch changed",
    "stale check names a changed branch"
  )
  run_git({ "git", "-C", store_root, "checkout", "-q", "--detach", "HEAD" })
  local detached_path = tour_mod.default_path(store_repo)
  local detached_suffix = "-detached-" .. short_head .. ".json"
  eq(detached_path:sub(-#detached_suffix), detached_suffix, "detached HEAD keys the store to the commit")
  eq(tour_mod.branch_of(store_root), nil, "detached HEAD has no branch")
  local store_meta = tour_mod.meta(store_root)
  eq(store_meta.repo, store_root, "meta names the repo")
  eq(store_meta.head, short_head, "meta names the short HEAD")
  eq(store_meta.branch, nil, "meta has no branch when detached")
  eq(type(store_meta.timestamp), "number", "meta carries a timestamp")
  do
    -- default load reads only the store path: a root `.debrief.json` is
    -- not a fallback, so the missing store file is reported by its path.
    vim.fn.writefile({
      vim.fn.json_encode({ title = "Legacy", steps = { { file = "a.lua", line = 1, why = "Legacy step." } } }),
    }, store_root .. "/.debrief.json")
    eq(vim.fn.filereadable(detached_path), 0, "store tour absent beside a legacy root tour")
    local prev_cwd = vim.fn.getcwd()
    local load_warnings = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(load_warnings, msg)
    end
    vim.fn.chdir(store_repo)
    local loaded = require("debrief").load()
    vim.fn.chdir(prev_cwd)
    vim.notify = orig_notify
    eq(loaded, false, "default load ignores a legacy root tour")
    contains(table.concat(load_warnings, "\n"), detached_path, "default load reports the store path missing")
  end
  vim.fn.delete(store_repo, "rf")
  local plain_dir = vim.fn.tempname()
  vim.fn.mkdir(plain_dir, "p")
  eq(
    tour_mod.default_path(plain_dir):sub(-#"-detached.json"),
    "-detached.json",
    "no-git store falls back to a detached segment"
  )
  vim.fn.delete(plain_dir, "rf")

  -- configured path: non-normalized absolute and ~ paths stay absolute.
  tour_mod.setup("/abs/../debrief.json")
  eq(tour_mod.default_path(), "/debrief.json", "default_path keeps non-normalized absolute path")
  tour_mod.setup("~/debrief.json")
  eq(tour_mod.default_path(), vim.fs.normalize(vim.fn.expand("~")) .. "/debrief.json", "default_path expands ~")
  tour_mod.setup(".debrief.json")

  -- prompt: names the file, the schema, and the logical ordering rule.
  local text = prompt_mod.build("/repo/.debrief.json", "/repo")
  contains(text, "/repo/.debrief.json", "prompt names the tour path")
  contains(text, '"steps"', "prompt shows the schema")
  contains(text, "entry point first", "prompt demands logical order")
  contains(text, "One waypoint per logical change", "prompt asks for logical-change steps, not per-file steps")
  contains(text, "Do not read whole changed files", "prompt limits reads to hunk context")
  contains(text, "read an untracked file only as far as needed to quote its anchors", "prompt limits untracked reads")
  contains(text, "15 steps or fewer", "prompt gives a soft step target")
  contains(text, "Fold mechanical companions", "prompt folds tests/docs/config into supporting steps")
  contains(text, '"also"', "prompt schema carries also annex entries")
  contains(text, '"anchor"', "prompt schema carries anchor")
  contains(text, "1-3 sentences on the overall change", "prompt schema asks for a 1-3 sentence summary")
  contains(
    text,
    '"anchor": "exact single line of code starting the block"',
    "prompt schema carries a single-line anchor"
  )
  contains(text, "verbatim, trimmed single line", "prompt asks for a verbatim trimmed anchor")
  contains(text, "approximate line and end_line values", "prompt takes approximate lines from the diff")
  contains(
    text,
    "Do not run extra file reads just to count or verify line numbers",
    "prompt forbids verification reads"
  )
  contains(text, "viewer resolves anchor dynamically", "prompt says the viewer resolves anchors")
  contains(text, "omit anchor and line/end_line", "prompt says deleted steps omit anchor and lines")
  eq(text:find("nl -ba", 1, true), nil, "prompt no longer asks for nl verification")
  eq(text:find("grep -n", 1, true), nil, "prompt no longer asks for grep verification")
  eq(text:find("Verify every claimed line", 1, true), nil, "prompt no longer requires line verification")
  contains(text, "annex stops", "prompt names also as opt-in annex stops")
  contains(text, "as also entries", "prompt folds companions into also entries")
  eq(text:find("One waypoint per changed file", 1, true), nil, "prompt no longer mandates a step per file")
  eq(text:find("Cover every file you changed", 1, true), nil, "prompt no longer mandates covering every file")
  contains(text, "relative to the repository root (/repo)", "prompt states step paths resolve against the repo root")
  contains(text, '"timestamp":', "prompt schema carries timestamp")
  contains(text, '"repo": "/repo"', "prompt stamps the repo")
  contains(text, '"branch": null', "prompt renders a missing branch as null")
  contains(text, '"head": null', "prompt renders a missing head as null")
  contains(text, "parallel blocks", "prompt batches independent tool calls")
  contains(text, "don't re-run", "prompt skips git listings already baked in")

  -- prompt: an explicit base stamps the schema and names the diff range;
  -- an option-injection-shaped base drops to null and never reaches the text.
  local base_repo = vim.fn.tempname()
  vim.fn.mkdir(base_repo, "p")
  run_git({ "git", "init", "-q", "-b", "main", base_repo })
  run_git({
    "git",
    "-C",
    base_repo,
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
  local based_text = prompt_mod.build(base_repo .. "/.debrief.json", base_repo, "main")
  contains(based_text, '"base": "main"', "prompt stamps the explicit base")
  contains(based_text, "git diff --find-renames main...HEAD", "prompt inspects against the base")
  eq(based_text:find("Line-numbered diff", 1, true), nil, "clean tree prompt carries no numbered diff section")
  local invalid_base_text = prompt_mod.build(base_repo .. "/.debrief.json", base_repo, "--upload-pack=touch")
  contains(invalid_base_text, '"base": null', "option-shaped base is dropped")
  eq(invalid_base_text:find("--upload-pack", 1, true), nil, "invalid base never reaches the prompt")
  vim.fn.delete(base_repo, "rf")

  -- prompt: renames surface as R lines with both paths (staged in status,
  -- committed in the base diff), never as a bare new name hiding the old.
  do
    local rename_repo = vim.fn.tempname()
    vim.fn.mkdir(rename_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", rename_repo })
    vim.fn.writefile({ "one", "two", "three" }, rename_repo .. "/old.lua")
    run_git({ "git", "-C", rename_repo, "add", "." })
    run_git({
      "git",
      "-C",
      rename_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "init",
    })
    run_git({ "git", "-C", rename_repo, "checkout", "-qb", "feature" })
    run_git({ "git", "-C", rename_repo, "mv", "old.lua", "new.lua" })
    local staged_text = prompt_mod.build(rename_repo .. "/.debrief.json", rename_repo)
    contains(staged_text, "R  old.lua -> new.lua", "prompt lists a staged rename with both paths")
    run_git({
      "git",
      "-C",
      rename_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "rename",
    })
    local committed_text = prompt_mod.build(rename_repo .. "/.debrief.json", rename_repo, "main")
    contains(committed_text, "R100\told.lua\tnew.lua", "prompt lists a committed rename with both paths")
    contains(committed_text, "old_file", "prompt tells the agent the renamed step shape")
    vim.fn.delete(rename_repo, "rf")
  end

  -- prompt: the baked diff is line-numbered for the new file (added/context
  -- at their own numbers, deleted at old numbers, no @@ headers to count
  -- from), for the worktree diff, the committed base diff, and any
  -- uncommitted diff layered on a based round.
  do
    local diff_repo = vim.fn.tempname()
    vim.fn.mkdir(diff_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", diff_repo })
    vim.fn.writefile({
      "local function loaded() -- current step (1 when no debrief loaded)",
      "local b = 2",
      "local c = 3",
      "local d = 4",
      "local e = 5",
    }, diff_repo .. "/src.lua")
    run_git({ "git", "-C", diff_repo, "add", "." })
    run_git({
      "git",
      "-C",
      diff_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    vim.fn.writefile({
      "local function loaded() -- current step (1 when no debrief loaded)",
      "local function compute()",
      "  return 2",
      "end",
      "local c = 3",
      "local d = 4",
      "local e = 5",
    }, diff_repo .. "/src.lua")
    -- Forced color output must not break the numbered-diff parse.
    run_git({ "git", "-C", diff_repo, "config", "color.diff", "always" })
    local worktree_text = prompt_mod.build(diff_repo .. "/.debrief.json", diff_repo)
    run_git({ "git", "-C", diff_repo, "config", "--unset", "color.diff" })
    contains(worktree_text, "Line-numbered diff vs HEAD (worktree numbers", "prompt bakes a numbered worktree diff")
    contains(worktree_text, " 1:local function loaded()", "numbered diff numbers context lines")
    contains(worktree_text, "+2:local function compute()", "numbered diff numbers added lines")
    contains(worktree_text, "+3:  return 2", "numbered diff keeps added line text verbatim")
    contains(worktree_text, "-2:local b = 2", "numbered diff numbers deleted lines at old numbers")
    eq(worktree_text:find("@@ -1,", 1, true), nil, "numbered diff carries no raw hunk headers")
    run_git({ "git", "-C", diff_repo, "checkout", "-qb", "feature" })
    run_git({ "git", "-C", diff_repo, "add", "." })
    run_git({
      "git",
      "-C",
      diff_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "change",
    })
    local committed_text = prompt_mod.build(diff_repo .. "/.debrief.json", diff_repo, "main")
    contains(
      committed_text,
      "Line-numbered diff main...HEAD (HEAD-tree numbers",
      "based prompt labels its committed diff by tree"
    )
    contains(committed_text, "+2:local function compute()", "based prompt bakes a numbered committed diff")
    eq(
      committed_text:find("Line-numbered uncommitted diff", 1, true),
      nil,
      "clean worktree adds no uncommitted numbered diff"
    )
    vim.fn.writefile({
      "local function loaded() -- current step (1 when no debrief loaded)",
      "local function compute()",
      "  return 2",
      "end",
      "local c = 3",
      "local d = 4",
      "local e = 5",
      "local f = 6",
    }, diff_repo .. "/src.lua")
    local uncommitted_text = prompt_mod.build(diff_repo .. "/.debrief.json", diff_repo, "main")
    contains(uncommitted_text, "Line-numbered uncommitted diff", "based prompt bakes a numbered uncommitted diff")
    contains(uncommitted_text, "+8:local f = 6", "uncommitted numbered diff numbers the appended line")
    vim.fn.delete(diff_repo, "rf")

    -- An oversized diff is skipped by name instead of being baked: the
    -- prompt keeps the range to inspect and carries no numbered lines.
    local huge_repo = vim.fn.tempname()
    vim.fn.mkdir(huge_repo, "p")
    run_git({ "git", "init", "-q", "-b", "main", huge_repo })
    vim.fn.writefile({ "one" }, huge_repo .. "/big.lua")
    run_git({ "git", "-C", huge_repo, "add", "." })
    run_git({
      "git",
      "-C",
      huge_repo,
      "-c",
      "user.email=t@example.com",
      "-c",
      "user.name=t",
      "commit",
      "-q",
      "-m",
      "initial",
    })
    local huge_lines = { "one" }
    for i = 2, 10002 do
      huge_lines[i] = "local x" .. i .. " = 1"
    end
    vim.fn.writefile(huge_lines, huge_repo .. "/big.lua")
    local huge_text = prompt_mod.build(huge_repo .. "/.debrief.json", huge_repo)
    contains(huge_text, "diff too large to bake", "oversized diff prompt names the skipped bake")
    eq(huge_text:find("+10000:", 1, true), nil, "oversized diff prompt bakes no numbered lines")
    vim.fn.delete(huge_repo, "rf")
  end

  -- prompt: lockfiles stay out of the baked diff and the main lists.
  lockfile_prompt_tests(run_git)

  -- deliver: a direct agent session is a plain subprocess — a fake
  -- `opencode` on PATH stands in for the real CLI (stdin prompt, then exit).
  local fakebin = vim.fn.tempname()
  vim.fn.mkdir(fakebin, "p")
  local fake_seen = fakebin .. "/prompt_seen.txt"
  local function fake_agent(name, body)
    local path = fakebin .. "/" .. name
    vim.fn.writefile(vim.split(body, "\n"), path)
    vim.fn.setfperm(path, "rwxr-xr-x")
  end
  local fake_orig_path = vim.env.PATH
  -- The fake agents below are POSIX shell scripts spawned directly; Windows
  -- cannot spawn them, so the subprocess delivery tests run off Windows only.
  local function fake_agent_tests()
    vim.env.PATH = fakebin .. ":" .. fake_orig_path

    -- deliver: a nonzero agent exit is a failure carrying its code.
    fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\nexit 3")
    agent_mod.setup({ agent = "opencode" })
    local delivered, deliver_err
    agent_mod.deliver("x", function(sent_ok, sent_err)
      delivered, deliver_err = sent_ok, sent_err
    end, fakebin)
    local failed_done = vim.wait(3000, function()
      return delivered ~= nil
    end, 50)
    eq(failed_done, true, "agent exit reports back")
    eq(delivered, false, "nonzero agent exit reported as failure")
    contains(deliver_err or "", "code 3", "agent failure keeps exit code")

    -- deliver: stderr rides along on a nonzero exit, so a failed agent is
    -- debuggable instead of just a number.
    fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\necho 'boom details' >&2\nexit 3")
    agent_mod.setup({ agent = "opencode" })
    local tail_delivered, tail_err
    agent_mod.deliver("x", function(sent_ok, sent_err)
      tail_delivered, tail_err = sent_ok, sent_err
    end, fakebin)
    eq(
      vim.wait(3000, function()
        return tail_delivered ~= nil
      end, 50),
      true,
      "stderr agent reports back"
    )
    eq(tail_delivered, false, "stderr agent exit reported as failure")
    contains(tail_err or "", "boom details", "agent failure carries the stderr tail")

    -- deliver: exit 0 is not delivery if the agent wrote no tour, even
    -- when no previous tour was present to trigger the backup wrapper.
    local missing_tour = fakebin .. "/missing-tour.json"
    fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\nexit 0")
    agent_mod.setup({ agent = "opencode" })
    local missing_delivered, missing_err
    agent_mod.deliver("x", function(sent_ok, sent_err)
      missing_delivered, missing_err = sent_ok, sent_err
    end, fakebin, missing_tour)
    eq(
      vim.wait(3000, function()
        return missing_delivered ~= nil
      end, 50),
      true,
      "missing-tour delivery reports back"
    )
    eq(missing_delivered, false, "successful exit without a tour is reported as failure")
    contains(missing_err or "", "wrote no debrief", "missing-tour failure names the missing output")

    -- deliver: a tour that cannot be preserved aside fails before the
    -- agent starts, naming the existing debrief it could not preserve.
    do
      local preserved_tour = fakebin .. "/preserved-tour.json"
      local preserved_backup = preserved_tour .. ".debrief-backup"
      vim.fn.writefile({ "previous" }, preserved_tour)
      vim.fn.mkdir(preserved_backup, "p")
      vim.fn.writefile({ "blocker" }, preserved_backup .. "/blocker.txt")
      local preserved_marker = fakebin .. "/preserved_started.txt"
      fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\ntouch " .. preserved_marker .. "\nexit 0")
      agent_mod.setup({ agent = "opencode" })
      local preserved_delivered, preserved_err
      agent_mod.deliver("x", function(sent_ok, sent_err)
        preserved_delivered, preserved_err = sent_ok, sent_err
      end, fakebin, preserved_tour)
      eq(preserved_delivered, false, "unpreservable tour reported as failure")
      contains(
        preserved_err or "",
        "could not preserve the existing debrief at " .. preserved_tour,
        "unpreservable tour failure names the existing debrief"
      )
      eq(vim.fn.filereadable(preserved_marker), 0, "agent does not start when the tour cannot be preserved")
      vim.fn.delete(preserved_backup, "rf")
      vim.fn.delete(preserved_tour)
    end

    -- deliver: an agent outliving its timeout is timed out and killed,
    -- not left running to finish (and touch its marker) in the background.
    local slow_marker = fakebin .. "/slow_done.txt"
    fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\nsleep 5\ntouch " .. slow_marker)
    agent_mod.setup({ agent = "opencode", timeout = 1 })
    local slow_delivered, slow_err
    agent_mod.deliver("x", function(sent_ok, sent_err)
      slow_delivered, slow_err = sent_ok, sent_err
    end, fakebin)
    eq(
      vim.wait(3000, function()
        return slow_delivered ~= nil
      end, 50),
      true,
      "slow agent reports back at its timeout"
    )
    agent_mod.setup({ agent = "opencode" })
    eq(slow_delivered, false, "timed-out agent reported as failure")
    contains(slow_err or "", "timed out", "timeout error says why")
    eq(vim.fn.filereadable(slow_marker), 0, "timed-out agent was killed before finishing")

    -- an agent ignoring SIGTERM must not wedge the next delivery: the
    -- timeout settles the session before stopping the process.
    fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\ntrap '' TERM\nsleep 5\nexit 0")
    agent_mod.setup({ agent = "opencode", timeout = 1 })
    local stubborn_delivered, stubborn_err
    agent_mod.deliver("x", function(sent_ok, sent_err)
      stubborn_delivered, stubborn_err = sent_ok, sent_err
    end, fakebin)
    eq(
      vim.wait(3000, function()
        return stubborn_delivered ~= nil
      end, 50),
      true,
      "SIGTERM-ignoring agent reports at its timeout"
    )
    contains(stubborn_err or "", "timed out", "SIGTERM-ignoring agent reported as timed out")
    fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\nexit 0")
    agent_mod.setup({ agent = "opencode" })
    local after_delivered
    agent_mod.deliver("x", function(sent_ok)
      after_delivered = sent_ok
    end, fakebin)
    eq(
      vim.wait(3000, function()
        return after_delivered ~= nil
      end, 50),
      true,
      "delivery after stubborn timeout reports back"
    )
    eq(after_delivered, true, "delivery after stubborn timeout succeeds")

    -- deliver: with no agent CLI the prompt falls back to the clipboard and
    -- no writer runs, so the stale tour stays for the external agent to replace.
    do
      local clip_tour = fakebin .. "/clip-tour.json"
      vim.fn.writefile({ "stale" }, clip_tour)
      local clip_bin = fakebin .. "/clipbin"
      vim.fn.mkdir(clip_bin, "p")
      uv.fs_symlink(assert(vim.fn.exepath("tee")), clip_bin .. "/tee")
      uv.fs_symlink(assert(vim.fn.exepath("cat")), clip_bin .. "/cat")
      vim.env.PATH = clip_bin
      agent_mod.setup({})
      local clip_delivered
      agent_mod.deliver("x", function(sent_ok)
        clip_delivered = sent_ok
      end, fakebin, clip_tour)
      vim.env.PATH = fakebin .. ":" .. fake_orig_path
      eq(clip_delivered, true, "clipboard fallback reports success")
      eq(vim.fn.filereadable(clip_tour), 1, "clipboard fallback keeps the stale tour")
    end

    -- resolve: auto-detection skips explicit-only adapters even when
    -- installed, and picks an installed auto-safe one instead.
    do
      local only_bin = vim.fn.tempname()
      vim.fn.mkdir(only_bin, "p")
      vim.fn.writefile({ "#!/bin/sh", "exit 0" }, only_bin .. "/copilot")
      vim.fn.setfperm(only_bin .. "/copilot", "rwxr-xr-x")
      vim.env.PATH = only_bin
      agent_mod.setup({})
      eq(agent_mod.resolve_agent(), nil, "auto-detection skips an installed explicit-only adapter")
      vim.fn.writefile({ "#!/bin/sh", "exit 0" }, only_bin .. "/claude")
      vim.fn.setfperm(only_bin .. "/claude", "rwxr-xr-x")
      eq(agent_mod.resolve_agent(), "claude", "auto-detection picks the installed auto-safe adapter")
      vim.env.PATH = fakebin .. ":" .. fake_orig_path
      agent_mod.setup({})
    end

    -- deliver/request: a successful run is silent, reports completion (the
    -- tour file exists by then), and still hands off to watch. The tour
    -- lives in fakebin, never the configured repo-root path, so a failed
    -- check cannot overwrite or delete a real tour.
    local request_tour = fakebin .. "/.debrief.json"
    tour_mod.setup(request_tour)
    local request_path, request_root = prompt_mod.context()
    fake_agent(
      "opencode",
      "#!/bin/sh\ncat > "
        .. fake_seen
        .. "\nprintf 'tour\\n' > \""
        .. request_path
        .. "\"\nprintf 'agent output\\n'\nexit 0"
    )
    local notified = {}
    local prev_notify = vim.notify
    local requested_path, requested_completed
    local request_ok, request_err = pcall(function()
      vim.notify = function(msg)
        table.insert(notified, msg)
      end
      prompt_mod.request(request_path, request_root, function(path, _, completed)
        requested_path, requested_completed = path, completed
      end)
      local requested_done = vim.wait(3000, function()
        return requested_path ~= nil
      end, 50)
      vim.notify = prev_notify
      eq(requested_done, true, "request reports back")
      eq(#notified, 0, "successful request notifies nothing")
      contains(requested_path or "", ".debrief.json", "successful request still hands off to watch")
      eq(requested_completed, true, "direct agent request reports completion")
      contains(
        table.concat(vim.fn.readfile(fake_seen), "\n"),
        ".debrief.json",
        "agent received the tour prompt on stdin"
      )
    end)
    vim.notify = prev_notify
    vim.fn.delete(request_path)
    vim.fn.delete(request_path .. ".debrief-backup")
    tour_mod.setup(".debrief.json")
    fake_agent("opencode", "#!/bin/sh\ncat > " .. fake_seen .. "\nprintf 'agent output\\n'\nexit 0")
    if not request_ok then
      error(request_err, 0)
    end

    -- deliver: stdin adapters (opencode) get the prompt on stdin in the cwd.
    local stdin_delivered, stdin_completed
    agent_mod.deliver("STDIN_MARKER", function(sent_ok, _, completed)
      stdin_delivered, stdin_completed = sent_ok, completed
    end, fakebin)
    local stdin_done = vim.wait(3000, function()
      return stdin_delivered ~= nil
    end, 50)
    eq(stdin_done, true, "stdin delivery reports back")
    eq(stdin_delivered, true, "stdin delivery reports success")
    eq(stdin_completed, true, "stdin delivery reports completion")
    contains(table.concat(vim.fn.readfile(fake_seen), "\n"), "STDIN_MARKER", "stdin adapter receives the prompt")

    -- deliver: argv adapters (claude) get the prompt through {prompt}.
    fake_agent("claude", "#!/bin/sh\nprintf '%s' \"$2\" > " .. fakebin .. "/argv_seen.txt\nexit 0")
    agent_mod.setup({ agent = "claude" })
    local argv_delivered
    agent_mod.deliver("ARGV_MARKER", function(sent_ok)
      argv_delivered = sent_ok
    end, fakebin)
    local argv_done = vim.wait(3000, function()
      return argv_delivered ~= nil
    end, 50)
    eq(argv_done, true, "argv delivery reports back")
    eq(argv_delivered, true, "argv delivery reports success")
    eq(
      table.concat(vim.fn.readfile(fakebin .. "/argv_seen.txt"), "\n"),
      "ARGV_MARKER",
      "argv adapter receives the prompt"
    )

    -- debug: the spawned-argv log redacts the prompt, so its text never
    -- reaches :messages even though argv adapters carry it in argv itself.
    require("debrief.notify").setup({ debug = true })
    agent_mod.setup({ agent = "claude" })
    local secret_delivered
    agent_mod.deliver("PROMPT_SECRET_SENTINEL", function(sent_ok)
      secret_delivered = sent_ok
    end, fakebin)
    eq(
      vim.wait(3000, function()
        return secret_delivered ~= nil
      end, 50),
      true,
      "debug argv agent reports back"
    )
    eq(secret_delivered, true, "debug argv delivery succeeds")
    local debug_messages = vim.api.nvim_exec2("messages", { output = true }).output
    contains(debug_messages, "<prompt>", "debug argv log shows the redacted prompt placeholder")
    eq(debug_messages:find("PROMPT_SECRET_SENTINEL", 1, true), nil, "prompt text never reaches :messages")

    -- debug: a streaming agent's output is capped, collapsing past the
    -- cap into one suppression line instead of flooding :messages.
    fake_agent("claude", "#!/bin/sh\nfor i in $(seq 1 150); do echo spam-$i; done\nexit 0")
    agent_mod.setup({ agent = "claude" })
    local spam_delivered
    agent_mod.deliver("x", function(sent_ok)
      spam_delivered = sent_ok
    end, fakebin)
    eq(
      vim.wait(3000, function()
        return spam_delivered ~= nil
      end, 50),
      true,
      "spammy debug agent reports back"
    )
    eq(spam_delivered, true, "spammy debug delivery succeeds")
    debug_messages = vim.api.nvim_exec2("messages", { output = true }).output
    contains(debug_messages, "further output suppressed", "agent output past the cap collapses to one line")
    eq(debug_messages:find("spam%-150", 1, false), nil, "agent output past the cap is not echoed")
    require("debrief.notify").setup({})

    -- deliver: the pi adapter runs --print with no session and the
    -- read/bash/write tool allowlist, prompt last through {prompt}.
    -- The fake reads stdin to EOF first, like real pi with piped stdin:
    -- delivery only completes if debrief closes the job's stdin pipe.
    fake_agent("pi", "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/pi_args_seen.txt\nexit 0")
    agent_mod.setup({ agent = "pi" })
    local pi_delivered
    agent_mod.deliver("PI_MARKER", function(sent_ok)
      pi_delivered = sent_ok
    end, fakebin)
    local pi_done = vim.wait(3000, function()
      return pi_delivered ~= nil
    end, 50)
    eq(pi_done, true, "pi delivery reports back")
    eq(pi_delivered, true, "pi delivery reports success")
    local pi_args = table.concat(vim.fn.readfile(fakebin .. "/pi_args_seen.txt"), "\n")
    contains(pi_args, "--print\n--no-session", "pi runs print mode with no session")
    contains(pi_args, "--no-extensions\n--no-mcp", "pi loads no extensions or MCP servers")
    contains(pi_args, "--tools\nread,bash,write", "pi allowlists read/bash/write")
    eq(pi_args:find("edit", 1, true), nil, "pi gets no edit tool: Write covers the tour file")
    contains(pi_args, "bash,write\nPI_MARKER", "pi receives the prompt as the last argument")

    permission_agent_tests(fakebin, fake_agent)

    -- deliver: agent.model expands to the adapter's --model flag pair.
    fake_agent("opencode", "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' \"$@\" > " .. fakebin .. "/args_seen.txt\nexit 0")
    agent_mod.setup({ agent = "opencode", model = "test-model-1" })
    local model_delivered
    agent_mod.deliver("MODEL_MARKER", function(sent_ok)
      model_delivered = sent_ok
    end, fakebin)
    local model_done = vim.wait(3000, function()
      return model_delivered ~= nil
    end, 50)
    eq(model_done, true, "model delivery reports back")
    eq(model_delivered, true, "model delivery reports success")
    contains(
      table.concat(vim.fn.readfile(fakebin .. "/args_seen.txt"), "\n"),
      "--model\ntest-model-1",
      "model expands to flag plus value"
    )
    agent_mod.setup({ agent = "opencode" })
  end
  if vim.fn.has("win32") == 0 then
    fake_agent_tests()
  end

  -- deliver: an unknown configured agent fails by name, listing the
  -- supported adapters, and spawns nothing.
  agent_mod.setup({ agent = "nosuchagent" })
  local unknown_delivered, unknown_err
  agent_mod.deliver("x", function(sent_ok, sent_err)
    unknown_delivered, unknown_err = sent_ok, sent_err
  end, fakebin)
  eq(unknown_delivered, false, "unknown agent reported as failure")
  contains(unknown_err or "", "unknown agent", "unknown agent error says why")
  contains(unknown_err or "", "nosuchagent", "unknown agent error names the tool")
  contains(unknown_err or "", "opencode", "unknown agent error lists supported adapters")

  -- deliver: a configured adapter whose CLI is not in PATH fails by name
  -- and spawns nothing (PATH here is an empty dir: every adapter has a
  -- fake in fakebin by now).
  agent_mod.setup({ agent = "antigravity" })
  vim.env.PATH = vim.fn.tempname()
  local ghost_delivered, ghost_err
  agent_mod.deliver("x", function(sent_ok, sent_err)
    ghost_delivered, ghost_err = sent_ok, sent_err
  end, fakebin)
  vim.env.PATH = fake_orig_path
  agent_mod.setup({})
  prompt_mod.setup({})
  eq(ghost_delivered, false, "missing CLI reported as failure")
  contains(ghost_err or "", "antigravity", "missing CLI error names the agent")
  contains(ghost_err or "", "not found in PATH", "missing CLI error says why")

  -- deliver: a sink can report completion (done's third argument) when its
  -- agent already wrote the tour file, not only direct agents.
  agent_mod.setup({
    sink = function(_, done)
      done(true, nil, true)
    end,
  })
  local sink_completed
  agent_mod.deliver("x", function(sent_ok, _, completed)
    eq(sent_ok, true, "completed sink reported as delivered")
    sink_completed = completed
  end, fakebin)
  agent_mod.setup({})
  prompt_mod.setup({})
  eq(sink_completed, true, "sink completion reaches the deliver callback")

  -- deliver: a completed sink that wrote no tour is a failure, even
  -- when no stale tour exists for the backup wrapper to preserve.
  do
    local missing_sink_tour = fakebin .. "/missing-sink-tour.json"
    agent_mod.setup({
      sink = function(_, done)
        done(true, nil, true)
      end,
    })
    local missing_sink_delivered, missing_sink_err
    agent_mod.deliver("x", function(sent_ok, sent_err)
      missing_sink_delivered, missing_sink_err = sent_ok, sent_err
    end, fakebin, missing_sink_tour)
    agent_mod.setup({})
    prompt_mod.setup({})
    eq(missing_sink_delivered, false, "completed sink without a tour is reported as failure")
    contains(missing_sink_err or "", "wrote no debrief", "missing sink tour failure names the missing output")
  end

  -- deliver: a tour that cannot be copied aside fails before the sink
  -- runs, naming the existing debrief it could not preserve.
  do
    local preserved_sink_tour = fakebin .. "/preserved-sink-tour.json"
    local preserved_sink_backup = preserved_sink_tour .. ".debrief-backup"
    vim.fn.writefile({ "previous" }, preserved_sink_tour)
    vim.fn.mkdir(preserved_sink_backup, "p")
    vim.fn.writefile({ "blocker" }, preserved_sink_backup .. "/blocker.txt")
    local sink_ran = false
    agent_mod.setup({
      sink = function(_, done)
        sink_ran = true
        done(true, nil, true)
      end,
    })
    local preserved_sink_delivered, preserved_sink_err
    agent_mod.deliver("x", function(sent_ok, sent_err)
      preserved_sink_delivered, preserved_sink_err = sent_ok, sent_err
    end, fakebin, preserved_sink_tour)
    agent_mod.setup({})
    prompt_mod.setup({})
    eq(preserved_sink_delivered, false, "unpreservable sink tour reported as failure")
    contains(
      preserved_sink_err or "",
      "could not preserve the existing debrief at " .. preserved_sink_tour,
      "unpreservable sink tour failure names the existing debrief"
    )
    eq(sink_ran, false, "sink does not run when the tour cannot be preserved")
    vim.fn.delete(preserved_sink_backup, "rf")
    vim.fn.delete(preserved_sink_tour)
  end

  -- deliver: a sink signalling plain done() (no ok argument) after writing
  -- the tour is a success and must not restore over the tour it wrote.
  do
    local sink_tour = fakebin .. "/sink-tour.json"
    vim.fn.writefile({ "previous" }, sink_tour)
    agent_mod.setup({
      sink = function(_, done)
        vim.fn.writefile({ "new" }, sink_tour)
        done()
      end,
    })
    local sink_done_plain
    agent_mod.deliver("x", function(sent_ok)
      sink_done_plain = sent_ok
    end, fakebin, sink_tour)
    eq(sink_done_plain, true, "plain done() sink reported as delivered")
    eq(vim.fn.readfile(sink_tour)[1], "new", "plain done() sink keeps the tour it wrote")

    -- deliver: a plain done(true) sink that has not written yet is still a
    -- successful asynchronous delivery: the watcher loads the tour when the
    -- external agent writes it, so an unchanged file is not a failure.
    agent_mod.setup({
      sink = function(_, done)
        done(true)
      end,
    })
    local sink_deferred
    agent_mod.deliver("x", function(sent_ok)
      sink_deferred = sent_ok
    end, fakebin, sink_tour)
    eq(sink_deferred, true, "deferred done(true) sink reported as delivered")
    eq(vim.fn.readfile(sink_tour)[1], "new", "deferred sink leaves the previous tour for the watcher")
    agent_mod.setup({})
  end
  vim.fn.delete(fakebin, "rf")

  -- integration: load a tour from disk, walk it, wrap at both ends.
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "one", "two", "three", "four", "five" }, dir .. "/a.ts")
  vim.fn.writefile({ "x", "y", "z" }, dir .. "/b.ts")
  local function write_tour(title)
    local body = vim.fn.json_encode({
      title = title,
      steps = {
        { file = "a.ts", line = 3, why = "Start in a." },
        { file = "b.ts", line = 2, end_line = 3, why = "Then b." },
      },
    })
    vim.fn.writefile(vim.split(body, "\n"), dir .. "/.debrief.json")
  end
  write_tour("Round one")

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

  -- the HUD recolours its cursor from the saved `guicursor` (global-only)
  -- only while focused, and turns off cursorline/column in its window.
  local original_guicursor = vim.o.guicursor
  vim.o.cursorline = true
  eq(ar.load(dir .. "/.debrief.json"), true, "load succeeds")
  eq(assert(ar.tour()).title, "Round one", "load sets the tour")
  eq(vim.fn.expand("%:t"), "a.ts", "load jumps to the first step file")
  eq(vim.api.nvim_win_get_cursor(0)[1], 3, "load lands on the first step line")
  eq(vim.o.guicursor, original_guicursor, "unfocused HUD leaves guicursor alone")
  ---@type number|nil
  local hud_win
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      hud_win = win
    end
  end
  eq(vim.wo[assert(hud_win)].cursorline, false, "HUD window disables cursorline")
  eq(vim.wo[assert(hud_win)].cursorcolumn, false, "HUD window disables cursorcolumn")

  -- Step highlights only (the why box lives in its own namespace now).
  local function line_marks()
    local ns_id = vim.api.nvim_get_namespaces()["debrief.line"]
    local all = vim.api.nvim_buf_get_extmarks(0, ns_id, 0, -1, { details = true })
    local highlights = {}
    for _, mark in ipairs(all) do
      if mark[4].line_hl_group then
        table.insert(highlights, mark)
      end
    end
    return highlights
  end
  local marks = line_marks()
  eq(#marks, 1, "load places one step highlight")
  eq(marks[1][2], 2, "single-line step highlight starts on its row")
  eq(marks[1][4].end_row, 2, "single-line step highlight ends on its row")
  eq(marks[1][4].line_hl_group, "DebriefLine", "step highlight uses DebriefLine")

  local floats = 0
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      floats = floats + 1
    end
  end
  eq(floats, 1, "load opens one HUD float")
  ---@type string[]|nil
  local hud_lines
  ---@type table[]|nil
  local hud_title
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      hud_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
      ---@cast hud_title table[]
      hud_title = vim.api.nvim_win_get_config(win).title
    end
  end
  hud_title = assert(hud_title)
  hud_lines = assert(hud_lines)
  local title_chunk = assert(hud_title[1])
  eq(title_chunk[1], " Round one (1/2) ", "hud title shows the tour title and step count")
  eq(title_chunk[2], "DebriefTitleDim", "unfocused hud title uses the dimmed group")
  eq(hud_lines[1], "", "hud buffer starts with the padding row")
  eq(hud_lines[#hud_lines], "", "hud buffer ends with the padding row")
  eq(assert(hud_lines[2]):sub(1, 3), " 1.", "hud buffer first step is padded left")

  ar.next()
  eq(vim.fn.expand("%:t"), "b.ts", "next jumps to the second step file")
  eq(vim.api.nvim_win_get_cursor(0)[1], 2, "next lands on the second step line")
  marks = line_marks()
  eq(#marks, 1, "next places one step highlight")
  eq(marks[1][2], 1, "multi-line step highlight starts on its row")
  eq(marks[1][4].end_row, 2, "multi-line step highlight ends on its last row, not one past it")
  eq(ar.current(), 2, "next advances the index")
  local a_buf = assert(vim.fn.bufnr(dir .. "/a.ts"))
  local a_marks = vim.api.nvim_buf_get_extmarks(a_buf, vim.api.nvim_get_namespaces()["debrief.line"], 0, -1, {})
  eq(#a_marks, 0, "jump clears the previous file highlight")

  ar.next()
  eq(ar.current(), 1, "next wraps to the first step")

  ar.prev()
  eq(ar.current(), 2, "prev wraps to the last step")

  ar.next(2)
  eq(ar.current(), 2, "next(2) wraps a full two-step tour back to itself")
  hud.goto_index(1)
  ar._command({ "next", "2" })
  eq(ar.current(), 1, ":Debrief next 2 walks two steps")
  ar._command({ "prev", "2" })
  eq(ar.current(), 1, ":Debrief prev 2 walks back two steps")
  ar._command({ "next", "-2" })
  eq(ar.current(), 2, ":Debrief next rejects a negative count")
  ar._command({ "next", "1.5" })
  eq(ar.current(), 1, ":Debrief next rejects a fractional count")

  -- out-of-range agent line numbers clamp instead of throwing on the extmark.
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Out of range",
      steps = { { file = "a.ts", line = 99, end_line = 120, why = "Past the end." } },
    }),
  }, dir .. "/oor.json")
  eq(ar.load(dir .. "/oor.json"), true, "load tolerates out-of-range step lines")
  eq(vim.api.nvim_win_get_cursor(0)[1], 5, "out-of-range step clamps cursor to the last line")
  marks = line_marks()
  eq(#marks, 1, "out-of-range step still highlights")
  eq(marks[1][2], 4, "out-of-range highlight starts on the last row")
  eq(marks[1][4].end_row, 4, "out-of-range highlight ends on the last row")
  -- anchor resolution on load: a drifted hint line lands on the quoted code.
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Anchored",
      steps = { { file = "a.ts", line = 1, anchor = "four", why = "Drifted hint." } },
    }),
  }, dir .. "/anchor.json")
  eq(ar.load(dir .. "/anchor.json"), true, "load tolerates a drifted hint with an anchor")
  eq(vim.api.nvim_win_get_cursor(0)[1], 4, "anchor tour lands on the quoted line despite the hint")
  eq(ar.load(dir .. "/.debrief.json"), true, "reload the two-step tour after out-of-range check")
  ar.next()
  eq(ar.current(), 2, "restored to step 2 after out-of-range check")

  -- a jump lands in the current tab, not the tab the HUD was opened from.
  vim.cmd("tabnew")
  local new_tab = vim.api.nvim_get_current_tabpage()
  ar.next()
  eq(vim.api.nvim_get_current_tabpage(), new_tab, "jump stays in the current tab")
  eq(vim.fn.expand("%:t"), "a.ts", "jump in new tab opens the step file")
  vim.cmd("tabclose")
  ar.next()
  eq(ar.current(), 2, "restored to step 2 after tab check")

  -- watcher: an agent rewrite reloads in place and keeps the current step.
  write_tour("Round two")
  local reloaded = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Round two"
  end, 50)
  eq(reloaded, true, "watcher reloads a rewritten tour")
  eq(ar.current(), 2, "reload keeps the current step")

  -- toggle: hides the HUD without forgetting the tour; showing again resumes
  -- the current step. With no tour in hand it loads the configured tour.
  local function hud_visible()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        return true
      end
    end
    return false
  end
  local function focused_float()
    return vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative ~= ""
  end
  local function pending_visible()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        -- Wrapped lines join back together: the label can push the phrase
        -- across a wrap boundary.
        local pending_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
        local joined = table.concat(pending_lines, " "):gsub("%s+", " ")
        if joined:find("waiting for the agent", 1, true) then
          return true
        end
      end
    end
    return false
  end
  local function code_state()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative == "" then
        local code_buf = vim.api.nvim_win_get_buf(win)
        local all_marks = vim.api.nvim_buf_get_extmarks(
          code_buf,
          vim.api.nvim_get_namespaces()["debrief.line"],
          0,
          -1,
          { details = true }
        )
        ---@type table[]
        local code_marks = {}
        for _, mark in ipairs(all_marks) do
          if mark[4].line_hl_group then
            table.insert(code_marks, mark)
          end
        end
        return code_buf, vim.api.nvim_win_get_cursor(win), code_marks
      end
    end
    return nil, nil, {}
  end
  ar.setup({ path = dir .. "/.debrief.json" })
  eq(hud_visible(), true, "toggle block starts with the HUD visible")
  eq(ar.toggle(), false, "toggle hides a visible HUD")
  eq(hud_visible(), false, "toggle hide closes the HUD window")
  eq(assert(ar.tour()).title, "Round two", "toggle hide keeps the tour loaded")
  eq(ar.current(), 2, "toggle hide keeps the current step")
  vim.cmd("Debrief toggle")
  eq(hud_visible(), true, "toggle command shows a hidden HUD")
  eq(ar.current(), 2, "toggle show resumes the current step")
  eq(focused_float(), true, "toggle show focuses the HUD")
  eq(ar.toggle(), false, "toggle hides again")
  ar._command({ "close" })
  eq(ar.tour(), nil, "close forgets the tour")
  eq(ar.toggle(), true, "toggle with no tour loads and shows")
  eq(ar.current(), 1, "toggle load starts at the first step")
  eq(hud_visible(), true, "toggle load opens the HUD")
  eq(focused_float(), true, "toggle load focuses the HUD")
  ar._command({ "close" })
  eq(ar.tour(), nil, "close after toggle load forgets the tour")

  -- toggle while a request is pending (watching, no tour yet) cancels the wait:
  -- a later agent rewrite must not pop the HUD back up.
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, _done) end,
    },
  })
  ar.request()
  eq(pending_visible(), true, "pending request shows the waiting modal")
  local function spinner_line()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local hud_text =
          table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), " "):gsub("%s+", " ")
        if hud_text:find("waiting for the agent", 1, true) then
          return hud_text
        end
      end
    end
    return ""
  end
  local spinner_before = spinner_line()
  eq(spinner_before ~= "", true, "pending spinner shows while waiting")
  local animated = vim.wait(3000, function()
    return spinner_line() ~= spinner_before
  end, 20)
  eq(animated, true, "pending spinner animates while waiting")

  -- a spinner tick rewrites only the spinner line: replacing every line
  -- (and resizing) each frame repaints the whole popup, cursor flashing.
  local function pending_hud_buf()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        return vim.api.nvim_win_get_buf(win)
      end
    end
    return nil
  end
  local hud_buf = assert(pending_hud_buf())
  local tick_ranges = {}
  -- returning true from on_lines detaches after the first tick
  vim.api.nvim_buf_attach(hud_buf, false, {
    on_lines = function(_, _, _, firstline, lastline)
      table.insert(tick_ranges, { firstline, lastline })
      return true
    end,
  })
  local ticked = vim.wait(3000, function()
    return #tick_ranges > 0
  end, 20)
  eq(ticked, true, "spinner tick updates the HUD buffer while waiting")
  for _, range in ipairs(tick_ranges) do
    eq(range[1], 1, "spinner tick starts at the spinner line")
    eq(range[2], 2, "spinner tick ends at the spinner line")
  end
  hud.focus()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
  eq(pending_visible(), true, "<CR> while pending does not hide the waiting HUD")
  eq(ar.toggle(), false, "toggle cancels a pending request")
  eq(pending_visible(), false, "toggle cancel hides the waiting modal")
  write_tour("Round three")
  local appeared = vim.wait(800, function()
    return ar.tour() ~= nil
  end, 50)
  eq(appeared, false, "cancelled request does not load the rewritten tour")
  write_tour("Round two")

  ensure_normal_colors()

  -- a tour arriving in response to a transparent request opens the HUD
  -- on arrival and takes focus.
  ar.request()
  eq(pending_visible(), true, "waiting modal shows before the tour arrives")
  eq(focused_float(), false, "waiting modal does not take focus")
  vim.cmd("edit " .. dir .. "/b.ts")
  write_tour("Round requested")
  local requested = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Round requested"
  end, 50)
  eq(requested, true, "requested tour loads on arrival")
  eq(pending_visible(), false, "waiting modal hides when the tour arrives")
  eq(hud_visible(), true, "requested tour opens the HUD on arrival")
  eq(focused_float(), true, "requested tour HUD takes focus on arrival")
  local requested_buf, requested_cursor, requested_marks = code_state()
  eq(
    vim.fn.fnamemodify(vim.api.nvim_buf_get_name(assert(requested_buf)), ":t"),
    "a.ts",
    "requested tour jumps the code to the first step file"
  )
  eq(requested_cursor[1], 3, "requested tour lands the code on the first step line")
  eq(#requested_marks, 1, "requested tour selects the first step in the code")
  local requested_mark = assert(requested_marks[1])
  eq(requested_mark[2], 2, "requested tour highlight starts on the first step row")
  eq(requested_mark[4].end_row, 2, "requested tour highlight ends on the first step row")

  -- focused, the HUD cursor takes the current-step row colours so it
  -- merges into the highlight instead of sitting on it as a block, and
  -- the title takes the bright group.
  local hud_cursor_hl = vim.api.nvim_get_hl(0, { link = false, name = "DebriefHudCursor" })
  local hud_current_hl = vim.api.nvim_get_hl(0, { link = false, name = "DebriefCurrent" })
  local normal_hl = vim.api.nvim_get_hl(0, { link = false, name = "Normal" })
  local expected_cursor_fg = hud_current_hl.fg or normal_hl.fg
  contains(vim.o.guicursor, "n:block-DebriefHudCursor", "focused HUD recolours the normal-mode cursor")
  eq(hud_cursor_hl.bg, hud_current_hl.bg, "HUD cursor background matches the current-step row")
  eq(hud_cursor_hl.fg, expected_cursor_fg, "HUD cursor foreground matches the current-step row")
  local focused_title = assert(vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).title)
  local focused_chunk = assert(focused_title[1])
  eq(focused_chunk[2], "DebriefTitle", "focused hud title uses the bright group")

  -- <CR> in the HUD jumps to the step buffer, hides the HUD, and stays
  -- in the code; tour and step highlight survive the hide.
  hud.goto_index(2)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      hud_win = win
    end
  end
  local dimmed_title = assert(vim.api.nvim_win_get_config(assert(hud_win)).title)
  local dimmed_chunk = assert(dimmed_title[1])
  eq(dimmed_chunk[2], "DebriefTitleDim", "leaving the HUD dims its title")
  hud.focus()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
  eq(hud_visible(), false, "<CR> hides the HUD")
  eq(focused_float(), false, "<CR> leaves focus in the code")
  eq(vim.fn.expand("%:t"), "b.ts", "<CR> jumps to the step file")
  eq(vim.api.nvim_win_get_cursor(0)[1], 2, "<CR> lands on the step line")
  eq(assert(ar.tour()).title, "Round requested", "<CR> hide keeps the tour loaded")
  eq(vim.o.guicursor, original_guicursor, "leaving the HUD restores guicursor")
  vim.o.cursorline = false
  marks = line_marks()
  eq(#marks, 1, "<CR> hide keeps the step highlight")
  local why_kept = false
  local why_ns_cr = vim.api.nvim_get_namespaces()["debrief.why"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_cr, 0, -1, { details = true })) do
    if mark[4].virt_lines then
      why_kept = true
    end
  end
  eq(why_kept, true, "<CR> hide keeps the why box in the code")

  -- walking extras: the jump shows why inline in the code, visited steps
  -- are dimmed, a count walks that many steps, and y yanks the current
  -- step's file:line.
  hud.goto_index(1)
  local why_inline = false
  local why_ns_id = vim.api.nvim_get_namespaces()["debrief.why"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_id, 0, -1, { details = true })) do
    local vt = mark[4].virt_lines
    if vt and mark[2] == 2 and not mark[4].virt_lines_above then
      for _, vline in ipairs(vt) do
        for _, chunk in ipairs(vline) do
          if chunk[2] == "DebriefWhy" and chunk[1]:find("Start in a.", 1, true) then
            why_inline = true
          end
        end
      end
    end
  end
  eq(why_inline, true, "jump shows the step why in a box below its block")

  -- a multi-line block anchors the box on its last row, not its first.
  hud.goto_index(2)
  local why_below_last = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_id, 0, -1, { details = true })) do
    local vt = mark[4].virt_lines
    if vt and mark[2] == 2 and not mark[4].virt_lines_above then
      for _, vline in ipairs(vt) do
        for _, chunk in ipairs(vline) do
          if chunk[2] == "DebriefWhy" and chunk[1]:find("Then b.", 1, true) then
            why_below_last = true
          end
        end
      end
    end
  end
  eq(why_below_last, true, "multi-line block shows why below its last line")
  hud.goto_index(1)
  hud.open()
  local a_buf_now = assert(vim.fn.bufnr(dir .. "/a.ts"))
  eq(
    #vim.api.nvim_buf_get_extmarks(a_buf_now, why_ns_id, 0, -1, {}),
    0,
    "showing the HUD clears the why box from the code"
  )
  ---@type number|nil
  local walked_buf
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      walked_buf = vim.api.nvim_win_get_buf(win)
    end
  end
  local visited_dimmed = false
  local hud_ns_id = vim.api.nvim_get_namespaces()["debrief.hud"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(assert(walked_buf), hud_ns_id, 0, -1, { details = true })) do
    if mark[4].hl_group == "DebriefVisited" then
      visited_dimmed = true
    end
  end
  eq(visited_dimmed, true, "HUD dims visited steps other than the current one")
  local file_marked = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(assert(walked_buf), hud_ns_id, 0, -1, { details = true })) do
    if mark[4].hl_group == "DebriefFile" then
      local marked_line = assert(vim.api.nvim_buf_get_lines(assert(walked_buf), mark[2], mark[2] + 1, false)[1])
      local marked_text = marked_line:sub(mark[3] + 1, mark[4].end_col)
      if marked_text == "a.ts" or marked_text == "b.ts" then
        file_marked = true
      end
    end
  end
  eq(file_marked, true, "HUD colours step filenames with DebriefFile")
  do
    local range_marked = false
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(assert(walked_buf), hud_ns_id, 0, -1, { details = true })) do
      if mark[4].hl_group == "DebriefLineRange" then
        local marked_line = assert(vim.api.nvim_buf_get_lines(assert(walked_buf), mark[2], mark[2] + 1, false)[1])
        local marked_text = marked_line:sub(mark[3] + 1, mark[4].end_col)
        if marked_text:match("^:%d") then
          range_marked = true
        end
      end
    end
    eq(range_marked, true, "HUD dims step line ranges with DebriefLineRange")
  end
  vim.api.nvim_feedkeys("2]t", "mx", false)
  eq(ar.current(), 1, "count prefix wraps the full two-step tour back to step 1")
  if vim.fn.has("win32") == 0 then
    vim.fn.writefile({}, clip_capture_path)
    vim.api.nvim_feedkeys("y", "mx", false)
    eq(vim.fn.readfile(clip_capture_path)[1], "a.ts:3", "y yanks the current step file:line")
  end

  -- a block starting at line 1 still gets its boxed why below it.
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Top",
      steps = { { file = "a.ts", line = 1, why = "Top step." } },
    }),
  }, dir .. "/top.json")
  eq(ar.load(dir .. "/top.json"), true, "load top-of-file tour")
  hud.focus()
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
  local top_inline = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, why_ns_id, 0, -1, { details = true })) do
    local vt = mark[4].virt_lines
    if vt and mark[2] == 0 and not mark[4].virt_lines_above then
      for _, vline in ipairs(vt) do
        for _, chunk in ipairs(vline) do
          if chunk[2] == "DebriefWhy" and chunk[1]:find("Top step.", 1, true) then
            top_inline = true
          end
        end
      end
    end
  end
  eq(top_inline, true, "top-of-file block shows why in a box below line 1")
  ar._command({ "close" })
  write_tour("Round two")

  -- a hidden HUD stays hidden on resize, and a watcher reload while hidden
  -- still updates the tour without popping the HUD back up.
  eq(ar.load(dir .. "/.debrief.json"), true, "load for hidden-HUD checks")
  eq(ar.toggle(), false, "hide HUD for resize check")
  vim.api.nvim_exec_autocmds("VimResized", {})
  local reopened = vim.wait(300, function()
    return hud_visible()
  end, 50)
  eq(reopened, false, "VimResized does not reopen a hidden HUD")
  eq(hud_visible(), false, "HUD still hidden after resize")
  write_tour("Round four")
  local reloaded_hidden = vim.wait(3000, function()
    return assert(ar.tour()).title == "Round four"
  end, 50)
  eq(reloaded_hidden, true, "hidden tour still reloads on rewrite")
  eq(hud_visible(), false, "watcher reload does not reopen a hidden HUD")
  write_tour("Round two")
  ar._command({ "close" })

  -- a failed delivery hides the waiting modal at once.
  ar._command({ "close" })
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, done)
        done(false, "boom")
      end,
    },
  })
  ar.request()
  eq(pending_visible(), false, "failed request hides the waiting modal")

  -- a failed request also restores the watch on the previously loaded tour.
  write_tour("Round one")
  eq(ar.load(dir .. "/.debrief.json"), true, "reload before failed-request watch check")
  ar.setup({
    path = dir .. "/other.json",
    request = {
      sink = function(_, done)
        done(false, "boom")
      end,
    },
  })
  ar.request()
  eq(pending_visible(), false, "failed request with previous tour hides the waiting modal")
  eq(require("debrief.watch").path(), dir .. "/.debrief.json", "failed request restores the previous watch")
  ar._command({ "close" })

  -- a sink that ran its agent to completion and says so (done's third
  -- argument) loads the tour it already wrote, instead of leaving the
  -- watcher baseline to swallow it and the spinner up forever.
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, done)
        write_tour("Sink tour")
        done(true, nil, true)
      end,
    },
  })
  ar.request()
  local sink_loaded = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Sink tour"
  end, 50)
  eq(sink_loaded, true, "completed sink loads the tour it wrote")
  eq(pending_visible(), false, "completed sink hides the waiting modal")
  eq(hud_visible(), true, "completed sink opens the HUD")
  ar._command({ "close" })

  -- safety net: a sink that wrote the tour before a plain done(true) (no
  -- completed flag) still loads it, by the same content-change check.
  ar.setup({
    path = dir .. "/.debrief.json",
    request = {
      sink = function(_, done)
        write_tour("Sink tour two")
        done(true)
      end,
    },
  })
  ar.request()
  local sink_loaded_plain = vim.wait(3000, function()
    local current_tour = ar.tour()
    return current_tour ~= nil and current_tour.title == "Sink tour two"
  end, 50)
  eq(sink_loaded_plain, true, "sink that wrote before done(true) still loads its tour")
  eq(pending_visible(), false, "plain-done sink hides the waiting modal")
  ar._command({ "close" })

  -- a completed sink whose tour does not parse: the error surfaces, pending
  -- clears, and the watch stays on the file so fixing it loads the tour.
  do
    local settle_notices = {}
    local settle_prev_notify = vim.notify
    vim.notify = function(msg)
      table.insert(settle_notices, msg)
    end
    ar.setup({
      path = dir .. "/.debrief.json",
      request = {
        sink = function(_, done)
          vim.fn.writefile({ "not json" }, dir .. "/.debrief.json")
          done(true, nil, true)
        end,
      },
    })
    ar.request()
    vim.notify = settle_prev_notify
    eq(pending_visible(), false, "unparseable completed tour clears the waiting modal")
    eq(ar.tour(), nil, "unparseable completed tour loads nothing")
    contains(table.concat(settle_notices, "\n"), "could not be loaded", "unparseable completed tour says why")
    local ignored_count = 0
    for _ in table.concat(settle_notices, "\n"):gmatch("update ignored") do
      ignored_count = ignored_count + 1
    end
    eq(ignored_count, 0, "failed settle does not also warn the update was ignored")
    vim.fn.delete(dir .. "/.debrief.json")
    local _, missing_err = require("debrief.watch").reload_if_changed(dir .. "/.debrief.json")
    contains(missing_err or "", "missing", "watch reload names a missing file")
    write_tour("Recovered tour")
    local recovered = vim.wait(3000, function()
      local current_tour = ar.tour()
      return current_tour ~= nil and current_tour.title == "Recovered tour"
    end, 50)
    eq(recovered, true, "watch kept after a failed reload loads the fixed tour")
  end
  ar._command({ "close" })
  write_tour("Round two")

  -- Direct-agent tests spawn POSIX shell-script fakes; off Windows only,
  -- same as the delivery tests above.
  local function direct_agent_tests()
    -- a direct agent reports completion only after writing the tour: the
    -- modal hides and the tour loads on completion, watcher baseline aside.
    local direct_dir = vim.fn.tempname()
    vim.fn.mkdir(direct_dir, "p")
    vim.fn.writefile({ "x" }, direct_dir .. "/a.ts")
    local direct_bin = vim.fn.tempname()
    vim.fn.mkdir(direct_bin, "p")
    local direct_script = direct_bin .. "/opencode"
    vim.fn.writefile({
      "#!/bin/sh",
      "cat >/dev/null",
      "cat > " .. direct_dir .. "/.debrief.json <<'EOF'",
      '{"title":"Direct tour","steps":[{"file":"a.ts","line":1,"why":"Written by the direct agent."}]}',
      "EOF",
      "exit 0",
    }, direct_script)
    vim.fn.setfperm(direct_script, "rwxr-xr-x")
    local direct_orig_path = vim.env.PATH
    vim.env.PATH = direct_bin .. ":" .. direct_orig_path
    ar.setup({ path = direct_dir .. "/.debrief.json", agent = { tool = "opencode" } })
    vim.cmd("edit " .. dir .. "/b.ts")
    ar.request()
    eq(pending_visible(), true, "direct request shows the waiting modal while running")
    local direct_loaded = vim.wait(5000, function()
      local current_tour = ar.tour()
      return current_tour ~= nil and current_tour.title == "Direct tour"
    end, 50)
    vim.env.PATH = direct_orig_path
    eq(direct_loaded, true, "direct completion loads the written tour")
    eq(pending_visible(), false, "direct completion hides the waiting modal")
    eq(hud_visible(), true, "direct completion opens the HUD")
    eq(focused_float(), true, "direct completion focuses the HUD")
    local direct_buf, direct_cursor, direct_marks = code_state()
    eq(
      vim.fn.fnamemodify(vim.api.nvim_buf_get_name(assert(direct_buf)), ":t"),
      "a.ts",
      "direct completion jumps the code to the first step file"
    )
    eq(direct_cursor[1], 1, "direct completion lands the code on the first step line")
    eq(#direct_marks, 1, "direct completion selects the first step in the code")
    ar._command({ "close" })
    vim.fn.delete(direct_bin, "rf")
    vim.fn.delete(direct_dir, "rf")

    -- a slow direct agent cancelled mid-run (toggle, then close) must not load,
    -- watch, or open anything once it finally exits.
    local cancel_dir = vim.fn.tempname()
    vim.fn.mkdir(cancel_dir, "p")
    vim.fn.writefile({ "x" }, cancel_dir .. "/a.ts")
    local cancel_bin = vim.fn.tempname()
    vim.fn.mkdir(cancel_bin, "p")
    local cancel_script = cancel_bin .. "/opencode"
    vim.fn.writefile({
      "#!/bin/sh",
      "cat >/dev/null",
      "sleep 1",
      "touch " .. cancel_dir .. "/done_marker",
      "cat > " .. cancel_dir .. "/.debrief.json <<'EOF'",
      '{"title":"Late tour","steps":[{"file":"a.ts","line":1,"why":"Written after cancel."}]}',
      "EOF",
      "exit 0",
    }, cancel_script)
    vim.fn.setfperm(cancel_script, "rwxr-xr-x")
    local cancel_orig_path = vim.env.PATH
    vim.env.PATH = cancel_bin .. ":" .. cancel_orig_path
    ar.setup({ path = cancel_dir .. "/.debrief.json", agent = { tool = "opencode" } })
    ar._command({ "close" })
    ar.request()
    eq(pending_visible(), true, "running direct request shows the waiting modal")
    eq(ar.toggle(), false, "toggle cancels a running direct request")
    local late_loaded = vim.wait(2500, function()
      return ar.tour() ~= nil
    end, 50)
    eq(late_loaded, false, "toggle-cancelled direct completion loads nothing")
    eq(hud_visible(), false, "toggle-cancelled direct completion opens nothing")
    eq(vim.fn.filereadable(cancel_dir .. "/done_marker"), 0, "toggle-cancelled agent was killed before finishing")

    ar.request()
    eq(pending_visible(), true, "second running request shows the waiting modal")
    ar.close()
    local late_loaded2 = vim.wait(2500, function()
      return ar.tour() ~= nil
    end, 50)
    vim.env.PATH = cancel_orig_path
    eq(late_loaded2, false, "close-cancelled direct completion loads nothing")
    eq(hud_visible(), false, "close-cancelled direct completion opens nothing")
    vim.fn.delete(cancel_bin, "rf")
    vim.fn.delete(cancel_dir, "rf")
  end
  if vim.fn.has("win32") == 0 then
    direct_agent_tests()
  end

  -- the user command itself: `load` takes its path argument, bare opens.
  vim.cmd("Debrief load " .. dir .. "/.debrief.json")
  eq(assert(ar.tour()).title, "Round two", "user command load takes a path argument")
  vim.cmd("Debrief")
  eq(ar.current(), 1, "bare command opens at the current step")
  vim.cmd("Debrief close")
  eq(ar.tour(), nil, "user command close forgets the tour")

  -- load: a tour naming another branch, with one step file gone, warns by
  -- name at load and says so in the HUD title and step list.
  local stale_dir = vim.fn.tempname()
  vim.fn.mkdir(stale_dir, "p")
  vim.fn.writefile({ "one", "two" }, stale_dir .. "/a.ts")
  vim.fn.system({ "git", "init", "-q", "-b", "main", stale_dir })
  eq(vim.v.shell_error, 0, "stale fixture git init succeeds")
  vim.fn.writefile({
    vim.fn.json_encode({
      title = "Stale tour",
      branch = "other-branch",
      repo = stale_dir,
      steps = {
        { file = "a.ts", line = 1, why = "Still here." },
        { file = "gone.ts", line = 1, why = "Deleted since." },
      },
    }),
  }, stale_dir .. "/stale.json")
  local stale_warnings = {}
  local stale_orig_notify = vim.notify
  vim.notify = function(msg)
    table.insert(stale_warnings, msg)
  end
  local stale_loaded = ar.load(stale_dir .. "/stale.json")
  vim.notify = stale_orig_notify
  eq(stale_loaded, true, "stale tour still loads")
  local stale_text = table.concat(stale_warnings, "\n")
  contains(stale_text, "stale", "load warns that the tour is stale")
  contains(stale_text, "missing", "load warns about the missing step file")
  local stale_title, stale_hud_lines = "", {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      stale_hud_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
      local chunk = assert(vim.api.nvim_win_get_config(win).title[1])
      stale_title = tostring(chunk[1])
    end
  end
  contains(stale_title, "stale", "HUD title badges a stale tour")
  contains(stale_title, "missing", "HUD title badges missing step files")
  local stale_marked = false
  for _, line in ipairs(stale_hud_lines) do
    if line:find("2. ! gone.ts:1", 1, true) then
      stale_marked = line:find("! gone.ts", 1, true) ~= nil
    end
  end
  eq(stale_marked, true, "HUD marks the missing step file")
  local stale_status = hud.set_tour(assert(ar.tour()))
  contains(stale_status.stale or "", "branch changed", "set_tour reports the stale reason")
  eq(stale_status.missing_count, 1, "set_tour reports the missing count")
  eq(stale_status.missing[2], true, "set_tour reports the missing step index")
  eq(hud.goto_index(2), false, "goto a missing step fails")
  hud.goto_index(1)
  local gone_dimmed = false
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      local stale_hud_buf = vim.api.nvim_win_get_buf(win)
      for _, mark in
        ipairs(
          vim.api.nvim_buf_get_extmarks(
            stale_hud_buf,
            vim.api.nvim_get_namespaces()["debrief.hud"],
            0,
            -1,
            { details = true }
          )
        )
      do
        if mark[4].hl_group == "DebriefVisited" then
          gone_dimmed = true
        end
      end
    end
  end
  eq(gone_dimmed, false, "a step that never opened is not marked visited")

  -- stale refresh: switching the repo to the tour's branch clears the
  -- badge without reloading the tour file (the BufEnter/FocusGained path).
  local stale_before = hud.refresh_status()
  contains(stale_before.stale or "", "branch changed", "refresh_status reports the live stale reason")
  vim.fn.system({ "git", "-C", stale_dir, "symbolic-ref", "HEAD", "refs/heads/other-branch" })
  eq(vim.v.shell_error, 0, "stale fixture branch switch succeeds")
  local stale_after = hud.refresh_status()
  eq(stale_after.stale, nil, "refresh_status clears stale after the branch matches")
  eq(stale_after.missing_count, 1, "refresh_status still reports the missing file")

  -- deleted steps: set/goto succeed without opening the gone file.
  local del_tour = assert(tour_mod.parse({
    title = "Del",
    steps = {
      { file = "gone.ts", line = 1, why = "Removed file.", kind = "deleted" },
      { file = "a.ts", line = 1, why = "Still here." },
    },
  }, stale_dir, stale_dir .. "/del.json"))
  local del_status = hud.set_tour(del_tour)
  eq(del_status.missing_count, 0, "set_tour never reports a deleted step missing")
  eq(hud.goto_index(1), true, "goto a deleted step succeeds")
  eq(hud.goto_index(2), true, "goto past a deleted step lands on the live file")

  -- renamed steps: the new path exists, so never missing; goto lands there.
  do
    local ren_tour = assert(tour_mod.parse({
      title = "Ren",
      steps = {
        { file = "a.ts", old_file = "gone.ts", line = 1, why = "Moved here.", kind = "renamed" },
      },
    }, stale_dir, stale_dir .. "/ren.json"))
    local ren_status = hud.set_tour(ren_tour)
    eq(ren_status.missing_count, 0, "set_tour never reports a renamed step with a live new path missing")
    eq(hud.goto_index(1), true, "goto a renamed step succeeds")
    eq(vim.fn.expand("%:t"), "a.ts", "goto a renamed step lands on the new path")
    local status_marked = false
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local ren_hud_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              ren_hud_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group == "DebriefStatus" then
            local loc_line = assert(vim.api.nvim_buf_get_lines(ren_hud_buf, mark[2], mark[2] + 1, false)[1])
            status_marked = loc_line:sub(mark[3] + 1, mark[4].end_col) == "M"
          end
        end
      end
    end
    eq(status_marked, true, "HUD paints the M status with DebriefStatus")
    local status_tour = assert(tour_mod.parse({
      title = "St",
      steps = {
        { file = "gone.ts", line = 1, why = "Del.", kind = "deleted" },
        { file = "miss.ts", line = 1, why = "Miss." },
      },
    }, stale_dir, stale_dir .. "/status.json"))
    hud.set_tour(status_tour)
    hud.goto_index(1)
    local painted_icons = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local status_hud_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              status_hud_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group then
            local loc_line = assert(vim.api.nvim_buf_get_lines(status_hud_buf, mark[2], mark[2] + 1, false)[1])
            painted_icons[loc_line:sub(mark[3] + 1, mark[4].end_col)] = mark[4].hl_group
          end
        end
      end
    end
    eq(painted_icons.D, "DebriefStatus", "HUD paints the D status with DebriefStatus")
    eq(painted_icons["!"], "DebriefStatus", "HUD paints the ! status with DebriefStatus")
  end

  -- also annex: step walks stay on main files; the also cycle wraps
  -- inside the step, skipping missing entries, and never advances it.
  do
    vim.fn.writefile({ "x", "y" }, stale_dir .. "/b.ts")
    vim.fn.writefile({ "x", "y", "z" }, stale_dir .. "/c.ts")
    local annex = assert(tour_mod.parse({
      title = "Annex",
      steps = {
        {
          file = "a.ts",
          line = 1,
          why = "Main step.",
          also = {
            { file = "b.ts", line = 2 },
            { file = "gone.ts", line = 1 },
            { file = "c.ts", line = 3 },
          },
        },
        { file = "a.ts", line = 2, why = "Second step." },
      },
    }, stale_dir, stale_dir .. "/annex.json"))
    hud.set_tour(annex)
    hud.open({ focus = false })
    eq(hud.goto_index(1), true, "goto an annex step lands on its main file")
    eq(vim.fn.expand("%:t"), "a.ts", "annex step main file")
    local annex_title = ""
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local title = vim.api.nvim_win_get_config(win).title
        if title and title[1] then
          annex_title = assert(title[1])[1]
        end
      end
    end
    contains(annex_title, "(1/2 · 1/4)", "hud title shows step and location counts")
    local annex_dimmed = false
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local annex_hud_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              annex_hud_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group == "DebriefAlsoFile" then
            local marked_line = assert(vim.api.nvim_buf_get_lines(annex_hud_buf, mark[2], mark[2] + 1, false)[1])
            local span = marked_line:sub(mark[3] + 1, mark[4].end_col)
            if span == "b.ts" or span == "c.ts" then
              annex_dimmed = true
            end
          end
        end
      end
    end
    eq(annex_dimmed, true, "HUD paints annex filenames with DebriefAlsoFile")
    eq(hud.also_next(), true, "also-next leaves the main file")
    eq(vim.fn.expand("%:t"), "b.ts", "also-next lands on the first annex file")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "also-next lands on the annex line")
    eq(hud.also_next(), true, "also-next skips the missing annex entry")
    eq(vim.fn.expand("%:t"), "c.ts", "also-next lands past the missing entry")
    eq(vim.api.nvim_win_get_cursor(0)[1], 3, "also-next lands on the last annex line")
    eq(hud.also_next(), true, "also-next wraps inside the step")
    eq(vim.fn.expand("%:t"), "a.ts", "also-next wraps back to the main file")
    eq(hud.also_prev(), true, "also-prev wraps inside the step")
    eq(vim.fn.expand("%:t"), "c.ts", "also-prev wraps to the last live annex entry")
    eq(hud.also_next(2), true, "also-next count cycles locations")
    eq(vim.fn.expand("%:t"), "b.ts", "also-next 2 from the last entry lands on the first annex")
    eq(ar.current(), 1, "also cycle never advances the step")
    ar._command({ "also-next" })
    eq(vim.fn.expand("%:t"), "c.ts", ":Debrief also-next cycles the annex")
    ar._command({ "also-prev" })
    eq(vim.fn.expand("%:t"), "b.ts", ":Debrief also-prev cycles back")
    hud.hide()
    eq(ar.toggle(), true, "toggle reopens the hidden HUD")
    vim.cmd("wincmd p")
    eq(vim.fn.expand("%:t"), "b.ts", "reopen resumes the annex location, not the main file")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "reopen resumes the annex line")
    eq(hud.also_next(1000000), true, "also-next huge count jumps directly")
    eq(vim.fn.expand("%:t"), "c.ts", "also-next huge count lands by modulo")
    eq(hud.next(), true, "next leaves the annex step")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "next lands on the second step main line")
    eq(hud.also_next(), false, "also-next on a step without also is a no-op")
    eq(vim.api.nvim_win_get_cursor(0)[1], 2, "no-op also-next stays on the step")
  end
  -- devicons: off by default; hud.devicons=true paints a stubbed
  -- nvim-web-devicons' glyphs in its own DevIcon* groups on main and
  -- annex rows, and hud.devicons=false drops them again.
  do
    package.loaded["nvim-web-devicons"] = {
      get_icon = function(name)
        if name:match("%.ts$") then
          return "T", "DevIconTs"
        end
        return "F", "DevIconFile"
      end,
    }
    require("debrief").setup({})
    local iconed = assert(tour_mod.parse({
      title = "Icons",
      steps = {
        { file = "a.ts", line = 1, why = "Iconed.", also = { { file = "b.ts", line = 1 } } },
      },
    }, stale_dir, stale_dir .. "/icons.json"))
    hud.set_tour(iconed)
    hud.open({ focus = false })
    local painted_icon_groups = {}
    local function hud_lines_now()
      local collected = {}
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
          collected = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
        end
      end
      return collected
    end
    eq(
      vim.tbl_contains(hud_lines_now(), " 1. a.ts:1"),
      true,
      "hud.devicons defaults to false: no file icon on main row"
    )
    require("debrief").setup({ hud = { devicons = true } })
    hud.goto_index(1)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative ~= "" then
        local icon_buf = vim.api.nvim_win_get_buf(win)
        for _, mark in
          ipairs(
            vim.api.nvim_buf_get_extmarks(
              icon_buf,
              vim.api.nvim_get_namespaces()["debrief.hud"],
              0,
              -1,
              { details = true }
            )
          )
        do
          if mark[4].hl_group and mark[4].hl_group:sub(1, 7) == "DevIcon" then
            local icon_line = assert(vim.api.nvim_buf_get_lines(icon_buf, mark[2], mark[2] + 1, false)[1])
            painted_icon_groups[icon_line:sub(mark[3] + 1, mark[4].end_col)] = mark[4].hl_group
          end
        end
      end
    end
    eq(painted_icon_groups.T, "DevIconTs", "HUD paints file icons with the devicon group")
    eq(vim.tbl_contains(hud_lines_now(), " 1. T a.ts:1"), true, "HUD main location line carries the file icon")
    eq(vim.tbl_contains(hud_lines_now(), "    - T b.ts:1"), true, "HUD annex location line carries the file icon")
    require("debrief").setup({ hud = { devicons = false } })
    hud.goto_index(1)
    eq(vim.tbl_contains(hud_lines_now(), " 1. a.ts:1"), true, "hud.devicons=false drops the file icons on repaint")
    require("debrief").setup({})
    package.loaded["nvim-web-devicons"] = nil
    hud.hide()
  end

  ar._command({ "close" })
  vim.fn.delete(stale_dir, "rf")

  -- read: a missing file errors by path instead of loading an empty tour.
  local missing, missing_err = tour_mod.read(dir .. "/nope.json")
  eq(missing, nil, "read missing rejected")
  contains(missing_err, "nope.json", "read missing names the path")

  -- read: a stored tour resolves steps against its stored repo, not the
  -- store directory the file lives in; an explicit root wins over both.
  local store_dir = vim.fn.tempname()
  vim.fn.mkdir(store_dir, "p")
  vim.fn.writefile({
    vim.fn.json_encode({
      repo = dir,
      timestamp = 1730000000,
      branch = "main",
      head = "abc1234",
      steps = { { file = "a.ts", line = 1, why = "Stored tour." } },
    }),
  }, store_dir .. "/tour.json")
  local stored = assert(tour_mod.read(store_dir .. "/tour.json"))
  eq(stored.root, dir, "read resolves against the stored repo")
  local stored_step = assert(stored.steps[1])
  eq(stored_step.abs_path, dir .. "/a.ts", "stored tour step resolves into the repo")
  eq(stored.branch, "main", "read keeps the stored branch")
  local _, stored_missing = tour_mod.missing_steps(stored)
  eq(stored_missing, 0, "missing check passes step files that exist")
  local overridden = assert(tour_mod.read(store_dir .. "/tour.json", dir .. "-elsewhere"))
  local overridden_step = assert(overridden.steps[1])
  eq(overridden_step.abs_path, dir .. "-elsewhere/a.ts", "explicit read root wins over the stored repo")

  -- read: a UTF-8 BOM (Windows writers) is stripped before decoding, and
  -- stray single backslashes in strings (Windows paths, regex anchors)
  -- are escaped on a retry instead of rejecting the whole tour.
  do
    vim.fn.writefile({
      "\239\187\191" .. vim.fn.json_encode({ steps = { { file = "a.ts", line = 1, why = "BOM tour." } } }),
    }, store_dir .. "/bom.json")
    local bom_tour = assert(tour_mod.read(store_dir .. "/bom.json", dir))
    eq(assert(bom_tour.steps[1]).why, "BOM tour.", "read strips a UTF-8 BOM")
    vim.fn.writefile({
      '{"steps":[{"file":"a.ts","line":1,"why":"see src\\app and \\d+ flags"}]}',
    }, store_dir .. "/stray.json")
    local stray_tour = assert(tour_mod.read(store_dir .. "/stray.json", dir))
    local stray_why = assert(stray_tour.steps[1]).why
    contains(stray_why, "src\\app", "read escapes a stray backslash in a Windows path")
    contains(stray_why, "\\d+", "read escapes a stray backslash in a regex anchor")
  end
  vim.fn.delete(store_dir, "rf")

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

  print(string.format("debrief tests: OK (%d checks)", checks))
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  io.stderr:write("debrief tests failed: " .. tostring(err) .. "\n")
  os.exit(1)
end
os.exit(0)
