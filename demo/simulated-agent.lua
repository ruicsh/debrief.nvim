-- Simulated agent for the demo recording (demo/demo.tape): installs a
-- `request.sink` once debrief loads, so `:Debrief request` shows the
-- waiting HUD and the watcher arrival without a live agent CLI. The sink
-- acknowledges delivery at once, then writes the tour setup.sh generated
-- (demo/work/demo-tour.json) to the store a few seconds later, like an
-- agent finishing in the background. Loaded only by demo/run.sh.

local info = assert(debug.getinfo(1, "S"))
local source = info.source:sub(2)
local holding = vim.fn.fnamemodify(source, ":h") .. "/work/demo-tour.json"
local delay_ms = 3500

---Tour text setup.sh generated, or nil when unreadable.
---@return string|nil
local function read_tour()
  local handle = io.open(holding, "r")
  if not handle then
    return nil
  end
  local text = handle:read("*a")
  handle:close()
  return text
end

---Write `text` to debrief's store path for the cwd's repository and branch.
---@param text string
local function write_tour(text)
  local path = require("debrief.tour").default_path()
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local handle = io.open(path, "w")
  if not handle then
    return
  end
  handle:write(text)
  handle:close()
end

---Demo sink: delivery succeeds at once (like an external agent taking the
---prompt); the tour file arrives later and the watcher loads it into the
---waiting HUD, exactly as for a real background agent.
---@param prompt string
---@param done fun(ok?: boolean, err?: string)
local function sink(prompt, done)
  local _ = prompt
  done(true)
  vim.defer_fn(function()
    local text = read_tour()
    if text then
      write_tour(text)
    end
  end, delay_ms)
end

local installed = false

---Install the sink through the public setup once debrief is loaded (by
---then the recording config's own setup has run, so this overrides it).
local function install()
  if installed then
    return
  end
  installed = true
  require("debrief").setup({ request = { sink = sink } })
end

local group = vim.api.nvim_create_augroup("demo.simulated-agent", { clear = true })
-- lazy.nvim fires LazyLoad (data = plugin name) after the plugin's own
-- setup ran; that is the moment to override the recording config's agent.
vim.api.nvim_create_autocmd("User", {
  group = group,
  pattern = "LazyLoad",
  callback = function(ev)
    if tostring(ev.data):find("debrief", 1, true) then
      install()
    end
  end,
})
-- Fallback for a config that loads debrief before VeryLazy without lazy.
vim.api.nvim_create_autocmd("User", {
  group = group,
  pattern = "VeryLazy",
  callback = function()
    if package.loaded["debrief"] then
      install()
    end
  end,
})
if package.loaded["debrief"] then
  install()
end
