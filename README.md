# debrief.nvim

An agent-written debrief of a coding round, shown in a floating HUD: ordered `file:line` waypoints (entry point → core logic → supporting → tests), each with a one-sentence `why`. Walk them with `]t` / `[t`; each step's lines stay highlighted in the code.

![Requesting and walking a debrief of the retries round (keys shown on screen): the HUD waits for the agent, then opens on the entry point, steps through the endpoints and the retry loop, cycles the annexed retry tests with `]f`, drops into the highlighted code, and wraps from the last step back to the first](assets/demo.gif)

## Install

```lua
{
  "ruicsh/debrief.nvim",
  keys = {
    { "<localleader>t", "<cmd>Debrief toggle<cr>", desc = "Toggle" },
    { "<localleader>T", "<cmd>Debrief request<cr>", desc = "Request" },
    { "]t", "<cmd>Debrief next<cr>", desc = "Next step" },
    { "[t", "<cmd>Debrief prev<cr>", desc = "Previous step" },
    { "]f", "<cmd>Debrief also-next<cr>", desc = "Next also location" },
    { "[f", "<cmd>Debrief also-prev<cr>", desc = "Previous also location" },
  },
  opts = {},
  dependencies = {
    { "nvim-tree/nvim-web-devicons", optional = true }, -- optional: file icons in the HUD
  },
}
```

No global keymaps are installed; add your own via `keys` as above. The HUD gets buffer-local keys (see Commands). The `nvim-web-devicons` dependency is optional and off by default: HUD location lines show plain filenames unless `hud.devicons = true` and the plugin is installed by any spec, in which case each filename is preceded by its file icon (see `hud.devicons` under Options).

## Usage

1. **Ask.** `:Debrief request` prompts the agent to inspect the diff and write the debrief to this repository-and-branch's store file under `stdpath("data")/debrief/` (one waypoint per logical change — aim 15 steps or fewer, folding mechanical companions into the steps they support as `also` annex entries — with verified line numbers). Debriefs are stored per branch, so switching branches never overwrites or squashes another branch's debrief. Delivery: `request.sink` if set, else the first installed agent CLI (headless, in the background), else the clipboard. The HUD shows a waiting spinner until the debrief arrives, then loads it.
2. **Walk.** `:Debrief load` (or just `:Debrief`) loads the debrief, jumps to step 1, and watches the file for rewrites. `]t` / `[t` step through it (wrapping); closing the HUD keeps the debrief and step.

If your agent runs outside Neovim, put this in `AGENTS.md` / `CLAUDE.md` instead of step 1:

```markdown
After finishing a multi-file change, write the debrief to the store path shown by `:Debrief path` in Neovim (per repo+branch, under `stdpath("data")/debrief/`), copying `timestamp`/`repo`/`branch`/`head`/`base` from the `:Debrief prompt` output:
{"timestamp": 0, "repo": "abs/repo", "branch": "main", "head": "abc1234", "base": "main", "title": "...", "summary": "...", "steps": [{"file": "repo/relative/path", "kind": "core", "line": 1, "end_line": 2, "why": "one sentence"}]}
Order steps logically, verify every line number, keep it short (one step per logical change, aim 15 or fewer; fold tests/docs/config into the step they support as `also` entries, each with verified lines, and name them in `why`), and cover every behavior-meaningful change. For a file you deleted, use `"kind": "deleted"` with its old path; for a renamed file, use one `"kind": "renamed"` step with the new path in `file` and the old path in `old_file` instead of skipping it.
```

## Options

```lua
opts = {
  path = nil, -- debrief file: nil = per-(repo, branch) store under stdpath("data")/debrief/; a string is absolute or git-root-relative (~ and $ENV expanded)
  silent = false,         -- mute info/warning messages (errors still show)
  debug = false,          -- echo diagnostic lines (loads, watches, requests, steps, agent spawn/exit/output) to :messages
  hud = {                 -- floating HUD window
    position = "top_right", -- corner: top_right | top_left | bottom_right | bottom_left
    width = 0.42,           -- fraction of the editor width
    border = "rounded",     -- any border nvim_open_win accepts (string or table)
    devicons = false,       -- show nvim-web-devicons file icons before HUD filenames when installed; true opts in
  },
  agent = { -- direct agent CLI for :Debrief request, spawned headless in a fresh session
    tool = nil,  -- "opencode"|"claude"|"codex"|"copilot"|"gemini"|"pi"; nil = first installed
    model = nil, -- passed as the CLI's --model flag; nil = CLI's configured default
    timeout = nil, -- seconds a direct agent may run before it is timed out and killed; nil = 180
  },
  request = { -- custom delivery for :Debrief request; overrides agent when set
    sink = nil, -- fn(prompt, done): done()/done(true) = delivered, done(false, err), throwing, or returning false = failed; may be async; done(true, nil, true) = tour file already written (loads at once)
    base = nil, -- ref the round is diffed against (an explicit <base> arg wins, then this, then the upstream)
  },
}
```

### Supported agents

`:Debrief request` spawns one of these CLIs headless in a fresh session. With `agent.tool` unset, the first installed wins, in table order; pin one by setting `agent.tool`. The scope column is the permission grant the adapter runs with, as also named in the pending HUD and `:checkhealth`.

| Agent       | `agent.tool` | Permission scope                              |
| ----------- | ------------ | --------------------------------------------- |
| OpenCode    | `"opencode"` | `--auto`                                      |
| Claude Code | `"claude"`   | `tools: git, Read, Write, Edit`               |
| Codex       | `"codex"`    | `sandbox workspace-write`                     |
| Copilot     | `"copilot"`  | `--allow-all-tools`                           |
| Gemini CLI  | `"gemini"`   | `--approval-mode=yolo`                        |
| Pi          | `"pi"`       | `tools: read, bash, edit, write (no sandbox)` |

## Commands

| Command                            | Action                                                                                                                                                                                                                                                                                       |
| ---------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `:Debrief [open]`                  | Open HUD at the current step and focus it; if no debrief is loaded, loads the configured path first (step 1, focus stays in the code)                                                                                                                                                        |
| `:Debrief toggle`                  | Toggle HUD (keeps debrief/step/watch); loads if none in hand; cancels a pending request                                                                                                                                                                                                      |
| `:Debrief load [path]`             | Load a debrief, jump to step 1, start watching (explicit path resolves from the current directory, `~` expanded; the default is the configured path, else this branch's store file, falling back to a legacy `.debrief.json` at the git root)                                                |
| `:Debrief next` / `prev`           | Next / previous step (wraps); a count prefix or `:Debrief next 3` walks that many steps; with no debrief loaded, warns and does nothing                                                                                                                                                      |
| `:Debrief also-next` / `also-prev` | Next / previous `also` annex location within the current step (wraps inside the step, skipping missing/deleted; a count cycles that many); step walks never enter the annex                                                                                                                  |
| `:Debrief first` / `last`          | First / last step; with no debrief loaded, warns and does nothing                                                                                                                                                                                                                            |
| `:Debrief request [base]`          | Ask the agent for a debrief diffed against `base` (default: configured `request.base`, else upstream); watch once delivered (HUD spinner names agent + scope, then opens on arrival). Toggle/close while in flight cancels it — killing a direct agent CLI outright; a late reply is ignored |
| `:Debrief prompt [base]`           | Copy the debrief prompt to the clipboard (in a git repo, includes capped changed-file lists with renames paired: worktree status, plus the `--name-status` diff vs `base` when one resolves)                                                                                                 |
| `:Debrief path`                    | Show the loaded (or configured) debrief path                                                                                                                                                                                                                                                 |
| `:Debrief close`                   | Hide HUD, forget debrief, stop watching                                                                                                                                                                                                                                                      |

Unknown subcommands warn and list the valid ones. Subcommand names complete; after `load`, paths complete as files.

### HUD keys (buffer-local, while the HUD holds focus):

| Key                       | Action                                                                           |
| ------------------------- | -------------------------------------------------------------------------------- |
| `]t` / `j`                | Next step (a count, e.g. `3]t`, walks that many steps)                           |
| `[t` / `k`                | Previous step (a count walks that many steps)                                    |
| `]f` / `[f`               | Next / previous `also` annex location in current step (a count cycles that many) |
| `gg`                      | First step                                                                       |
| `G`                       | Last step                                                                        |
| `<CR>`                    | Jump into the code and hide the HUD (block stays highlighted)                    |
| `q` / `<Esc>`             | Hide the HUD (debrief and step stay loaded, highlight clears)                    |
| Click a step or annex row | Jump to it (annex row lands on that entry)                                       |
| `y`                       | Yank current location's `file:line` to the clipboard                             |

## Debrief format

```json
{
  "timestamp": 1730000000,
  "repo": "/abs/repo/root",
  "branch": "feat/auth",
  "head": "abc1234",
  "title": "Auth refactor",
  "summary": "Session validation moved into one middleware.",
  "steps": [
    {
      "file": "src/api.ts",
      "line": 42,
      "end_line": 57,
      "why": "Entry point: session validated before routing."
    },
    {
      "file": "src/auth/session.ts",
      "line": 10,
      "end_line": 34,
      "why": "Core logic: token check and refresh in one place.",
      "also": [{ "file": "test/auth.test.ts", "line": 1, "end_line": 20 }]
    }
  ]
}
```

- `steps` (non-empty) is the contract; each step needs `file` and non-blank `why`. `line` defaults to 1, `end_line` is optional, `title` defaults to `Debrief`; `summary` renders at the top of the HUD (capped at three lines). `timestamp` (epoch seconds), `repo`, `branch`, `head` (short HEAD; `HEAD` alias accepted), and `base` (the ref the round was diffed against) name the state the lines refer to and are kept on the debrief object. A step `kind` of `"deleted"` (aliases: `type`/`status`/`action`, other removal spellings, or `"deleted": true`) marks a removed file: never reported missing, walking to it lands nowhere but counts visited, and the HUD flags it with `D` just before the filename on its location line (where `!` marks a missing file). A step `kind` of `"renamed"` (aliases: `rename`/`move`/`moved`, or `"renamed": true`) marks a moved file: `file` is the new path — lines point there, walking lands there, and it is reported missing when the new path is gone — and `old_file` (aliases: `renamed_from`/`from`/`old_path`/`previous_file`) is where it moved from; the HUD puts `M` just before the filename and shows `old -> new` on its location line when the old path is known. A renamed `file` written as `"old -> new"` splits into the pair, and an `old_file` alone (with any other `kind`, or none) marks the step moved in the HUD too. A step may carry `also`: annex locations (`{file, line, end_line?, kind?, old_file?}`, like a step without its own `why`) folded into it for companions such as its tests or docs; they render as dash-bulleted rows under the `why` inside the step's block, step walks (`]t`/`[t`) still land on the main `file`, and `]f`/`[f` in the HUD (or `:Debrief also-next`/`also-prev` from the code) cycles them opt-in, skipping missing/deleted entries — clicking an annex row lands on that entry, `<CR>` enters it, and `y` yanks it. Missing annex files badge `!` on their own row and count toward the title's missing total. Step paths resolve against the debrief's stored `repo` when present (when a stored debrief is loaded from its own repository, the current repo root wins instead), else the debrief file's directory; absolute paths are used as written. Pair debrief with your own git-diff plugin for in-buffer before/after if you want it.
- Lenient parsing: bare step arrays, aliases (`path`, `lnum`/`start_line`, `endLine`/`last_line`, `text`/`explanation`/`description`/`summary`/`title` — first present wins), and numeric-string lines are accepted; values below 1 clamp to 1, and an `end_line` before `line` clamps to `line`. A jump clamps lines past the file end to the last line.
- A malformed debrief fails the whole load, naming the offending step or path. Loading also warns by name when the tour is stale (its stored branch/head differ from the repo's current branch/head) or step/annex files are missing; the HUD badges both and re-derives the badges on `BufEnter`/`FocusGained`, so a checkout in another terminal is picked up without reloading. While watching, an invalid rewrite warns and keeps the old debrief; a valid rewrite reloads in place, clamped, keeping the current step.

## Highlight groups

| Group              | Where                                          | Default                                                                                             |
| ------------------ | ---------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| `DebriefLine`      | Current step's lines in the code               | Background-only from `Visual`; syntax foregrounds preserved                                         |
| `DebriefCurrent`   | Current step's block in the HUD                | Same spec as `DebriefLine`                                                                          |
| `DebriefHudCursor` | Cursor while the HUD is focused                | `DebriefCurrent` colours (unset sides from `Normal`), so the cursor merges into the highlighted row |
| `DebriefTitle`     | HUD window title                               | Links to `Function`                                                                                 |
| `DebriefTitleDim`  | HUD window title while unfocused               | Links to `Comment`                                                                                  |
| `DebriefVisited`   | Visited steps in the HUD                       | Links to `Comment`                                                                                  |
| `DebriefFile`      | Step filenames in the HUD                      | Links to `Directory`                                                                                |
| `DebriefAlsoFile`  | Annex (`also`) filenames in the HUD            | Links to `Comment` (dimmed behind the main file)                                                    |
| `DebriefLineRange` | Step line ranges in the HUD (`:10-20`)         | Links to `Comment`                                                                                  |
| `DebriefStatus`    | Status icons in HUD (`D`/`M`/`!`)              | Links to `Comment` (dim, like `DebriefLineRange`)                                                   |
| `DevIcon*`         | File icons in HUD (from nvim-web-devicons)     | Defined by nvim-web-devicons; absent unless `hud.devicons = true` and the plugin is installed      |
| `DebriefWhy`       | Current step's `why`, shown inline in the code | Links to `Comment`                                                                                  |

The other groups are set with `default = true` and re-derived on `:colorscheme`, so your own definitions win (set yours before `setup()`); `DebriefHudCursor` is derived from `DebriefCurrent` instead (re-derived whenever the HUD takes focus, so restyle that row and the cursor follows):

```lua
vim.api.nvim_set_hl(0, "DebriefTitle", { link = "String" })
```

## Requirements

- Neovim >= 0.12
- [nvim-web-devicons](https://github.com/nvim-tree/nvim-web-devicons) (optional; set `hud.devicons = true` to show its file icon before each HUD filename in its own `DevIcon*` colours when installed)
- git (optional; without it, the default store keys off the current directory and relative explicit paths resolve against it)
- For `:Debrief request`: `opencode`, `claude`, `codex`, `copilot`, `gemini`, or `pi` on PATH, or a custom `request.sink`. With no sink, no `agent.tool` set, and no supported CLI installed, the prompt is copied to the clipboard instead.

## Lua API

```lua
local d = require("debrief")
d.setup(opts)
d.load(path?)   -- load, jump to step 1, watch; returns boolean
d.open()        -- load if none in hand, else jump to current step and focus HUD; returns boolean
d.request(base?) -- ask agent (diffed against base); watch on delivery
d.toggle()      -- boolean (visible after); cancels a pending request
d.next(count?) / d.prev(count?) -- boolean; wrapped walk, count steps
d.also_next(count?) / d.also_prev(count?) -- boolean; cycle annex locations in current step
d.close()
d.tour()        -- loaded debrief ({ title, summary?, steps, path, root, timestamp?, repo, branch?, head?, base? }) or nil
d.current()     -- 1-based current step (1 when no debrief loaded)
```

A debrief is `{ title, summary?, steps, path, root, timestamp?, repo, branch?, head?, base? }`; a step is `{ file, abs_path, line, end_line?, kind?, old_file?, why, also }`, where `also` entries are `{ file, abs_path, line, end_line?, kind?, old_file? }`. `first`/`last` are `:Debrief` subcommands only.

## Health, tests, license

`:checkhealth debrief` reports the Neovim version (error below 0.12), git availability (warning if missing), whether nvim-web-devicons is installed (info if missing), and where `:Debrief request` delivers: a custom `request.sink`, the resolved agent CLI named with its permission scope, or the clipboard (a configured CLI missing from PATH warns by name).

```bash
just test   # headless specs
just check  # format (stylua), lint (luacheck), tests
```

MIT — see [LICENSE](LICENSE).
