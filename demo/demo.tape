# Records assets/demo.gif. Run `just demo` from the repository root.
#
# This records the real thing in the author's Neovim config: their theme,
# their keymaps (`<localleader>` is `,`, `]t`/`[t` walk the tour, `,t`
# toggles the HUD), and debrief loaded from this working tree. It needs
# that config with debrief installed; it is not a portable sandbox.
# `demo/run.sh` puts this working tree first on the runtimepath, so the
# recording shows the local code, and loads `demo/keycast.lua`, which
# shows the keys being typed in a corner float.
#
# `demo/setup.sh` has rebuilt the throwaway repo (staged retry loop in
# src/db.ts, a staged rename src/http.ts -> src/fetcher.ts and deletion
# of src/legacy-orders.ts, unstaged endpoint changes in src/api.ts, and
# new tests under test/ folded into steps 1 and 3 as `also` annex entries)
# and generated the
# agent's tour of that round into demo/work/demo-tour.json. `demo/run.sh`
# loads `demo/simulated-agent.lua`, which patches debrief's delivery:
# `:Debrief request` shows the waiting HUD, and a few seconds later the
# simulated agent writes the tour to the store and the watcher loads it —
# the same pending-to-arrival path a real background agent takes, without
# waiting on a live `opencode`/`claude` run.
Output assets/demo.gif
Set Shell bash
Set FontFamily "JetBrainsMono Nerd Font"
Set FontSize 15
Set Columns 168
Set Rows 40
Set TypingSpeed 75ms
Set CursorBlink false
Set Framerate 25
Set PlaybackSpeed 1.6
Set Theme "Catppuccin Mocha"

Hide
Type "bash demo/run.sh"
Enter
Sleep 9s
Show

Sleep 400ms
# Ask for a tour: the HUD waits with a spinner while the (simulated) agent
# works — demo/simulated-agent.lua writes the tour a few seconds after
# delivery — then the arrival loads step 1 and focuses the HUD, with the
# entry point's lines highlighted in the code behind it.
Type ",T"
Wait+Screen /Waiting/
Sleep 1500ms
Wait+Screen /\(1\/6 · 1\/2\)/
Sleep 3s

# Walk inside the HUD: ]t, then j (both next-step keys), into the retry
# loop the tour puts third. The code window follows each step.
Type "]t"
Wait+Screen /\(2\/6\)/
Sleep 2s
Type "j"
Wait+Screen /\(3\/6 · 1\/3\)/
Sleep 3s

# ]f cycles the step's annex (also) locations without leaving the step:
# main db.ts -> the two test/db.test.ts entries -> wraps back to main.
# The title's second fraction counts locations within the step.
Type "]f"
Wait+Screen /\(3\/6 · 2\/3\)/
Sleep 3s
Type "]f"
Wait+Screen /\(3\/6 · 3\/3\)/
Sleep 3s
Type "]f"
Wait+Screen /\(3\/6 · 1\/3\)/
Sleep 2s

# y yanks the step's file:line. <CR> drops into the code and hides the
# HUD; the step stays highlighted and its why appears in a boxed note
# below the block (the note only shows while the HUD is hidden).
Type "y"
Sleep 1500ms
Enter
Sleep 3s

# From the code, the global ]t walks on to the backoff step, and ,t
# reopens the HUD at that step.
Type "]t"
Sleep 2s
Type ",t"
Wait+Screen /\(4\/6\)/
Sleep 2s

# ]t twice more: the renamed fetcher step (M status icon; walking lands
# on src/fetcher.ts) and the deleted legacy stub (D icon; walking lands
# nowhere, the HUD block and its why carry the stop).
Type "]t"
Wait+Screen /\(5\/6\)/
Sleep 2s
Type "]t"
Wait+Screen /\(6\/6\)/
Sleep 2s

# Back two steps with a count, then to the first, still from inside
# the HUD (visited steps stay dimmed behind the current one).
Type "2[t"
Wait+Screen /\(4\/6\)/
Sleep 1800ms
Type "gg"
Wait+Screen /\(1\/6 · 1\/2\)/
Sleep 2s

# q hides the HUD (tour and step stay loaded); ,t reopens it there.
Type "q"
Sleep 1800ms
Type ",t"
Wait+Screen /\(1\/6 · 1\/2\)/
Sleep 2s

# G jumps to the last step; one more ]t wraps back to the first.
Type "G"
Wait+Screen /\(6\/6\)/
Sleep 2s
Type "]t"
Wait+Screen /\(1\/6 · 1\/2\)/
Sleep 3s
