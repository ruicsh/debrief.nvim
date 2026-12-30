# debrief.nvim

Agent-written walkthrough of a diff in a floating HUD: ordered steps, one per logical change (entry point → core logic → supporting), each anchored to its code with a one-sentence `why`. Supporting files (tests, types, docs, config) ride along as `also` annex stops. Walk steps with `]t` / `[t` and annex stops with `]f` / `[f`; each step's lines stay highlighted in the code.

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

1. **Ask.** `:Debrief request` has an agent turn a line-numbered diff (lockfiles excluded) into a debrief in this repo-and-branch's store file under `stdpath("data")/debrief/` — one step per logical change (15 or fewer), each anchored to its code, companions folded in as `also` entries. Stored per branch, so switching branches never overwrites another's. Delivery: `request.sink` if set, else the first installed verified agent (headless, in the background), else the clipboard. The HUD shows a waiting spinner until it arrives, then loads it.
2. **Walk.** `:Debrief load` (or just `:Debrief`) loads the debrief, jumps to step 1, and watches the file for rewrites. `]t` / `[t` step through it (wrapping); closing the HUD keeps the debrief and step.

If your agent runs outside Neovim, put this in `AGENTS.md` / `CLAUDE.md` instead of step 1:

```markdown
After finishing a multi-file change, write the debrief to the store path shown by `:Debrief path` in Neovim (per repo+branch, under `stdpath("data")/debrief/`), copying `base` from the `:Debrief prompt` output (`timestamp`/`repo`/`branch`/`head` are stamped by the viewer from git on load — do not write them):
{
  "base": "main",
  "title": "Short title",
  "summary": "1-3 sentences on the overall change.",
  "steps": [
    {
      "file": "path/to/file",
      "kind": "core",
      "anchor": "exact line(s) of code starting the block",
      "line": 42,
      "end_line": 57,
      "why": "One sentence explaining why this change exists.",
      "also": [
        { "file": "path/to/test", "anchor": "exact line", "line": 10, "end_line": 25 }
      ]
    }
  ]
}
- Order waypoints logically (entry point -> core logic -> supporting), aiming for <= 15 steps. Fold mechanical companions (tests, types, docs, config) into `also`, each with its own anchor, and name them in `why`.
- For every non-deleted step and `also` entry, set `anchor` to a verbatim, trimmed line of code from the start of the target block, visible right in the `git diff` output (strip the diff marker and leading indentation; for untracked files, read just the block start). When that line is generic on its own (`}`, `return`, `end`, `)`, `});`), use two consecutive lines instead — the generic line plus the next line — in the one `anchor` string.
- Use the diff hunk header (`@@ -a,b +c,d @@`) for an approximate `line` hint, and include `end_line` only when the block end is visible in the diff. Omit `end_line` when unsure instead of guessing: the viewer snaps a declaration's end from Treesitter on load, and a missing `end_line` otherwise highlights just the anchor line(s). Do not run extra file reads just to count or verify line numbers; the viewer resolves `anchor` dynamically.
- For deleted files, omit `anchor`/`line`/`end_line` and set `"kind": "deleted"` with the old path. For renamed files, use one `"kind": "renamed"` step with the new path in `file` and the old path in `old_file` only (no separate deleted step).
- Cover every behavior-meaningful change.
- Lockfiles (`package-lock.json`, `yarn.lock`, `Cargo.lock`, `go.sum`, ...) are excluded from the diff: do not inspect them or make steps for them; mention a dependency bump in the summary only when its manifest (`package.json`, `go.mod`, `Cargo.toml`) changed.
```

## Options

```lua
opts = {
  path = nil, -- debrief file: nil = per-(repo, branch) store under stdpath("data")/debrief/; a string is absolute or git-root-relative (~ and $ENV expanded)
  silent = false,         -- mute info/warning messages (errors still show)
  debug = false,          -- echo HH:MM:SS.mmm-timestamped diagnostic lines (loads, watches, requests, steps, agent spawn/exit/output) to :messages
  hud = {                 -- floating HUD window
    position = "top_right", -- corner: top_right | top_left | bottom_right | bottom_left
    width = 0.42,           -- fraction of the editor width
    border = "rounded",     -- any border nvim_open_win accepts (string or table)
    devicons = false,       -- show nvim-web-devicons file icons before HUD filenames when installed; true opts in
  },
  agent = { -- direct agent CLI for :Debrief request, spawned headless in a fresh session
    tool = nil,  -- "opencode"|"claude"|"codex"|"copilot"|"antigravity"|"grok"|"kiro"|"qwen"|"goose"|"muse"|"pi"; nil = first installed
    model = nil, -- passed as the CLI's --model flag; nil = CLI's configured default
    timeout = nil, -- seconds a direct agent may run before it is timed out and killed; nil = 180
  },
  request = { -- custom delivery for :Debrief request; overrides agent when set
    sink = nil, -- fn(prompt, done): done()/done(true) = delivered, done(false, err), throwing, or returning false = failed; may be async; done(true, nil, true) = tour file already written (loads at once)
    base = nil, -- ref the round is diffed against (an explicit <base> arg wins, then this, then the upstream)
    diff_lines = 1000, -- numbered-diff lines baked per prompt section, fair-shared across files
  },
}
```

### Supported agents

`:Debrief request` spawns one of these CLIs headless in a fresh session. With `agent.tool` unset, only adapters marked with verified scoped grants participate in auto-detection; pin an explicitly supported adapter by setting `agent.tool`. Explicit unverified adapters are warned in `:checkhealth`. The scope column is the permission grant the adapter runs with, as also named in `:checkhealth`.

| Agent       | `agent.tool`    | Permission scope                                                                    |
| ----------- | --------------- | ----------------------------------------------------------------------------------- |
| Antigravity | `"antigravity"` | `accept-edits (no sandbox): edits, git diff/status`                                 |
| Claude Code | `"claude"`      | `tools: git diff/status, Read(repo), Edit(tour file)`                               |
| Codex       | `"codex"`       | `sandbox workspace-write + tour dir`                                                |
| Copilot     | `"copilot"`     | `tools: git diff/status shell, read, write(tour file), no builtin MCPs; unverified` |
| Grok        | `"grok"`        | `tools: git diff/status, Read(repo), Edit(tour file); unverified`                   |
| Goose       | `"goose"`       | `smart_approve: developer extension (shell+files, no sandbox)`                      |
| Kiro        | `"kiro"`        | `trusted read/write tools, default git shell (no path scope)`                       |
| Muse        | `"muse"`        | `exec: approvals disabled, sandbox on (no path scope)`                              |
| OpenCode    | `"opencode"`    | `permissions: git diff/status, read, write(tour file) only`                         |
| Pi          | `"pi"`          | `tools: read, bash, write (no sandbox)`                                             |
| Qwen        | `"qwen"`        | `tools: git diff/status, Read(repo), Edit(tour file); unverified`                   |

## Commands

| Command                            | Action                                                                                                                                                                                                                                                                                       |
| ---------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `:Debrief [open]`                  | Open HUD at the current step and focus it; if no debrief is loaded, loads the configured path first (step 1, focus stays in the code)                                                                                                                                                        |
| `:Debrief toggle`                  | Toggle HUD (keeps debrief/step/watch); loads if none in hand; cancels a pending request                                                                                                                                                                                                      |
| `:Debrief load [path]`             | Load a debrief, jump to step 1, start watching (explicit path resolves from the current directory, `~` expanded; the default is the configured path, else this branch's store file)                                                |
| `:Debrief next` / `prev`           | Next / previous step (wraps); a count prefix or `:Debrief next 3` walks that many steps; with no debrief loaded, warns and does nothing                                                                                                                                                      |
| `:Debrief also-next` / `also-prev` | Next / previous `also` annex location within the current step (wraps inside the step, skipping missing/deleted; a count cycles that many); step walks never enter the annex                                                                                                                  |
| `:Debrief first` / `last`          | First / last step; with no debrief loaded, warns and does nothing                                                                                                                                                                                                                            |
| `:Debrief request [base]`          | Ask the agent for a debrief diffed against `base` (default: configured `request.base`, else upstream); watch once delivered (HUD spinner names the agent, then opens on arrival). Toggle/close while in flight cancels it — killing a direct agent CLI outright; a late reply is ignored |
| `:Debrief prompt [base]`           | Copy the debrief prompt to the clipboard (in a git repo, includes capped changed-file lists with renames paired: worktree status, plus the `--name-status` diff vs `base` when one resolves; lockfiles are listed separately and excluded from the baked diff)                                                                                                 |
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
  "title": "Auth refactor",
  "summary": "Session validation moved into one middleware.",
  "steps": [
    {
      "file": "src/api.ts",
      "line": 42,
      "end_line": 57,
      "anchor": "export function requireSession(req) {",
      "why": "Entry point: session validated before routing."
    },
    {
      "file": "src/auth/session.ts",
      "line": 10,
      "end_line": 34,
      "anchor": "async function refreshToken(token) {",
      "why": "Core logic: token check and refresh in one place.",
      "also": [{ "file": "test/auth.test.ts", "line": 1, "end_line": 20, "anchor": "describe(\"refresh\", () => {" }]
    }
  ]
}
```

| Topic | Rules |
| --- | --- |
| `steps` | Non-empty; each step requires `file` (missing/junk `why` loads blank). Defaults `line` 1, `title` `Debrief`; `end_line` optional (omit when unsure; see `anchor`). `summary` tops the HUD (max 3 lines). Viewer-stamped metadata: `timestamp`, `repo`, `branch`, `head` come from git at load (file copies ignored); `base` is kept from the file. |
| `anchor` | Optional (steps/`also`): plain-text snippet starting the block — prompt tours quote one verbatim, trimmed line (two consecutive when the first is generic, e.g. `}` or `return`); parser accepts short multi-line too. **Resolve:** exact consecutive lines, then (one-line only) substring; nearest to hinted `line` wins, replaces `line`, shifts hinted `end_line` by the same delta (span kept, EOF-clamped; no hinted end → the anchor's own last line). Ignores indentation/spacing. Omitted/junk/unmatched → `line`/`end_line` as written. **Treesitter:** resolved line opens a block (function/method/class/`if`/…) and parser available → `end_line` snaps to node end if absent or >2 lines off; otherwise resolved lines stay (an omitted `end_line` off a declaration highlights just the anchor line(s)). |
| `kind: "deleted"` | Gone, never missing. Walk: counts visited, lands nowhere. HUD: `D` before filename (`!` = missing). |
| `kind: "renamed"` | `file` = new path (targeted; missing if gone), `old_file` = old. HUD: `M`, `old -> new`. `old_file` alone (any kind) also marks it moved. |
| `also` | Annex `{file, line?, end_line?, anchor?, kind?, old_file?}` (no `why`), under `why`. Walks stay on main file; `]f`/`[f`, `:Debrief also-next`/`also-prev` cycle annex, skipping missing/deleted. Click lands, `<CR>` enters, `y` yanks. Missing: `!`, counts in title total. |
| Paths | Configured/store tours resolve against the current repo root. Other tours: an explicit read root, else stored `repo` (older tours carry one; new tours do not), else the cwd git root for a store-dir tour, else the tour file's directory. Absolute paths as written. |
| Parsing | Strict shape, canonical keys only: bare-array tours and numeric-string lines are rejected; alias/unknown keys are ignored (a step naming its path only as `path` then fails for missing `file`). Clamps: <1 → 1, `end_line` < `line` → `line`, past EOF → last line. |
| Errors / staleness | Malformed → load fails, naming step/path. Branch/head moved since load (the values stamped at load), missing files → warn + HUD badge (refreshed on `BufEnter`/`FocusGained`). Local validation (uncovered changed non-lockfile files, anchor misses, blank `why`, duplicate resolved locations) → warn + HUD badge only, never rejects. Watched rewrite: invalid → warn, old kept; valid → reload at current step. |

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
| `DevIcon*`         | File icons in HUD (from nvim-web-devicons)     | Defined by nvim-web-devicons; absent unless `hud.devicons = true` and the plugin is installed       |
| `DebriefWhy`       | Current step's `why`, shown inline in the code | Links to `Comment`                                                                                  |

The other groups are set with `default = true` and re-derived on `:colorscheme`, so your own definitions win (set yours before `setup()`); `DebriefHudCursor` is derived from `DebriefCurrent` instead (re-derived whenever the HUD takes focus, so restyle that row and the cursor follows):

```lua
vim.api.nvim_set_hl(0, "DebriefTitle", { link = "String" })
```

## Requirements

- Neovim >= 0.9
- [nvim-web-devicons](https://github.com/nvim-tree/nvim-web-devicons) (optional; set `hud.devicons = true` to show its file icon before each HUD filename in its own `DevIcon*` colours when installed)
- git (optional; without it, the default store keys off the current directory and relative explicit paths resolve against it)
- For `:Debrief request`: `opencode`, `claude`, `codex`, `copilot`, `antigravity`, `grok`, `kiro`, `qwen`, `goose`, `muse`, or `pi` on PATH, or a custom `request.sink`. With no sink, no `agent.tool` set, and no supported CLI installed, the prompt is copied to the clipboard instead.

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
d.tour()        -- loaded debrief ({ title, summary?, steps, path, root, timestamp, repo, branch?, head?, base? }) or nil
d.current()     -- 1-based current step (1 when no debrief loaded)
```

A debrief is `{ title, summary?, steps, path, root, timestamp, repo, branch?, head?, base? }`; a step is `{ file, abs_path, anchor?, line, end_line?, kind?, old_file?, why, also }` (with `line`/`end_line` already anchor-resolved when an anchor matched), where `also` entries are `{ file, abs_path, anchor?, line, end_line?, kind?, old_file? }`. `first`/`last` are `:Debrief` subcommands only.

## Health, tests, license

`:checkhealth debrief` reports the Neovim version (error below 0.9), git availability (warning if missing), whether nvim-web-devicons is installed (info if missing), and where `:Debrief request` delivers: a custom `request.sink`, the resolved agent CLI named with its permission scope, or the clipboard (a configured CLI missing from PATH warns by name).

```bash
just test   # headless specs
just golden # golden rounds scored (steps, anchor hit rate, uncovered files, blank why)
just check  # format (stylua), lint (luacheck), tests
```

MIT — see [LICENSE](LICENSE).
