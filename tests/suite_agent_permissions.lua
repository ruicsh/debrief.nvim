-- Per-adapter permission grants, driven through fake CLIs: each adapter
-- must run with only read-only git, file reads, and the tour write.
-- Run from suite_agent, which puts fakebin on PATH and owns the fakes.
local agent_mod = require("debrief.agent")

return function(H, fakebin, fake_agent)
  local eq, contains = H.eq, H.contains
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
      body = body:gsub(
        "exit 0",
        'printf \'%%s\\n\' \'{"title":"ok","steps":[{"file":"a.lua","line":1,"why":"ok"}]}\' > "'
          .. fakebin
          .. '/tour.json"\nexit 0'
      )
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
