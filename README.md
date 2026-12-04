# rex-pomodoro

A pomodoro timer for [Rex](https://www.superlogical.com/rex), driven from the command palette.

- **Pomodoro: Menu…** shows the status and what you can do next.
- **Start…** asks for a phase (or type minutes for a custom focus) and what you're focusing on.
- **Pause / Resume**, **Skip Phase**, **Stop**, **Show Timer**, **Dismiss Popup**, **Stats**.
- Phases advance on their own: focus, short break, focus, … and a long break every `rounds` focuses.
- When a phase ends, Rex sends its own notification and sound (the ticker reports
  [OSC 7501 program status](https://www.superlogical.com/rex/docs/build/program-status)), and the tab shows progress while it runs.

## How it works

Config actions can ask questions with `rex.ui` but can't run timers, and `rex do` scripts can run timers but can't ask.
So the actions (`lua/rex-pomodoro/init.lua`) and the ticker (`scripts/ticker.lua`) share one state file,
`~/.local/state/rex-pomodoro/state.json`. It stores when the phase ends rather than a counter,
so the time left is always known and a reopened ticker carries on where it was.
Finished phases go to `history.jsonl` in the same folder.

## Install (Amber)

```lua
{ "leovoon/rex-pomodoro", path = "/Users/leovoon/personal/rex-pomodoro",
  opts = { display = "split", keys = { menu = "ctrl+alt+p", toggle = "ctrl+alt+shift+p" } } }
```

Then `rex config reload`.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `display` | `"split"` | `"split"`: a small pane under the focused one. `"float"`: a floating layer. `"label"`: only the tab label; the ticker runs in the background. |
| `split_size` | `0.22` | The split's share of the focused pane. |
| `bounds` | `{ 0.72, 0.03, 0.26, 0.24 }` | The floating layer's `{ x, y, w, h }`, as fractions of the window. |
| `focus`, `short_break`, `long_break` | `25`, `5`, `15` | Minutes. Fractions are allowed. |
| `rounds` | `4` | Focuses before a long break. `0` means never. |
| `auto_advance` | `true` | Start the next phase as soon as one ends. With `false`, it waits for **Pause / Resume**. |
| `ask_task` | `true` | Ask what you're focusing on when a focus starts. |
| `history` | `true` | Record phases to `history.jsonl` and enable **Stats**. |
| `notify` | `"auto"` | `"auto"` uses Rex's notification in pane modes and a macOS one in label mode. Also `"rex"`, `"system"`, `"both"`, `"none"`. |
| `bell` | `true` | Ring the bell (or play a sound) when a phase ends. |
| `done_hold` | `3` | Seconds the "done" status shows before the next phase reports. |
| `on_done` | `"float"` | When a phase ends, `"float"` shows a popup on top. `"none"` turns it off. |
| `popup_style` | `"new"` | `"new"` opens a separate popup pane at its final place and leaves your layout alone. `"move"` floats the timer pane itself; a split then docks back under its pane, and a float returns to its old size. Label mode always uses `"new"`. |
| `popup_bounds` | `{ 0.3, 0.3, 0.4, 0.32 }` | The popup's `{ x, y, w, h }`, as fractions of the window. |
| `popup_secs` | `15` | Seconds before the popup goes back. `0` keeps it until **Dismiss Popup**, or until you start a phase by hand. |
| `popup_focus` | `false` | Also focus the popup and switch to its tab. Off by default so it doesn't take your typing. |
| `state_dir` | `~/.local/state/rex-pomodoro` | Where the state and history live. |
| `rex_bin` | found automatically | The `rex` CLI used to run the ticker. |
| `keys` | `{}` | Keys by action short name: `menu`, `start`, `toggle`, `skip`, `stop`, `show`, `dismiss`, `stats`. |

Settings are copied into the timer when it starts, so a change applies to the next **Start**.

## CLI

Every prompt can be skipped with an argument:

```sh
rex do pomodoro_start phase=focus minutes=50 task="write the plan"
rex do pomodoro_toggle
rex do pomodoro_stats days=14
```

## Known Rex quirks

- Floating layers have had transparent-background bugs, so `split` is the default.
- `rex.ui` prompts have no width control yet, so long task names get cut off in the picker.
