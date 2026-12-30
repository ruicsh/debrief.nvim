-- Agent suite: subprocess delivery through fake CLIs on PATH, errors, sinks.
local tour_mod = require("debrief.tour")
local prompt_mod = require("debrief.prompt")
local agent_mod = require("debrief.agent")

return function(H)
  local eq, contains = H.eq, H.contains
  local uv = H.uv
  local permission_tests = H.suite("suite_agent_permissions")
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

    -- deliver/request: a successful run is silent, reports completion (a
    -- loadable tour file exists by then, verified with tour.read before
    -- completion is reported), and still hands off to watch. The tour
    -- lives in fakebin, never the configured repo-root path, so a failed
    -- check cannot overwrite or delete a real tour.
    local request_tour = fakebin .. "/.debrief.json"
    tour_mod.setup(request_tour)
    local request_path, request_root = prompt_mod.context()
    fake_agent(
      "opencode",
      "#!/bin/sh\ncat > "
        .. fake_seen
        .. '\nprintf \'%s\\n\' \'{"title":"T","steps":[{"file":"a.lua","line":1,"why":"x"}]}\' > "'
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

    permission_tests(H, fakebin, fake_agent)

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

    -- deliver: exit 0 after writing a tour that does not load is not
    -- completion: tour.read runs before completion is reported, and the
    -- written file stays in place for the watcher (previous tour kept in
    -- its backup) so fixing it loads in place.
    local bad_tour = fakebin .. "/bad-tour.json"
    vim.fn.writefile({ "previous" }, bad_tour)
    fake_agent("opencode", "#!/bin/sh\nprintf 'not json\\n' > " .. bad_tour .. "\nexit 0")
    local bad_delivered, bad_err, bad_reason
    agent_mod.deliver("x", function(sent_ok, sent_err, _, reason)
      bad_delivered, bad_err, bad_reason = sent_ok, sent_err, reason
    end, fakebin, bad_tour)
    eq(
      vim.wait(3000, function()
        return bad_delivered ~= nil
      end, 50),
      true,
      "unloadable-tour delivery reports back"
    )
    eq(bad_delivered, false, "exit 0 with an unloadable tour is reported as failure")
    contains(bad_err or "", "could not be loaded", "unloadable-tour failure says why")
    eq(bad_reason, "tour_unloadable", "unloadable-tour failure carries the structured reason")
    eq(vim.fn.readfile(bad_tour)[1], "not json", "unloadable tour delivery keeps the written file for fixing")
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

  -- deliver: a completed sink whose written tour does not load is not
  -- completion either: tour.read gates the completed report here too.
  do
    local bad_sink_tour = fakebin .. "/bad-sink-tour.json"
    vim.fn.writefile({ "previous" }, bad_sink_tour)
    agent_mod.setup({
      sink = function(_, done)
        vim.fn.writefile({ "not json" }, bad_sink_tour)
        done(true, nil, true)
      end,
    })
    local bad_sink_delivered, bad_sink_err, bad_sink_reason
    agent_mod.deliver("x", function(sent_ok, sent_err, _, reason)
      bad_sink_delivered, bad_sink_err, bad_sink_reason = sent_ok, sent_err, reason
    end, fakebin, bad_sink_tour)
    agent_mod.setup({})
    prompt_mod.setup({})
    eq(bad_sink_delivered, false, "completed sink with an unloadable tour is reported as failure")
    contains(bad_sink_err or "", "could not be loaded", "unloadable sink tour failure says why")
    eq(bad_sink_reason, "tour_unloadable", "unloadable sink failure carries the structured reason")
    eq(vim.fn.readfile(bad_sink_tour)[1], "not json", "unloadable sink tour keeps the written file for fixing")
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
end
