-- rex-pomodoro ticker: run with `rex do scripts/ticker.lua`.
--
-- The config actions can ask questions but can't run timers, so this script
-- is the clock. Every second it reads the state file, ends a phase when its
-- time is up, and shows the time left:
--
--   display=split|float  draws a big countdown in its own pane and reports
--                        OSC 7501 program status, so Rex shows a spinner on
--                        the tab and sends its own notification on `done`
--   display=label        runs headless and puts the countdown in the window
--                        (tab) label, with a macOS notification on `done`
--
-- It exits when the state is stopped or removed.

local ROOT = rex.args.root
  or (debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/scripts/[^/]+$")) or "."
local C = dofile(ROOT .. "/lua/rex-pomodoro/core.lua")

local DIR = rex.args.dir or C.default_dir
local MODE = rex.args.mode or "split"
local HEADLESS = MODE == "label"
-- mode=popup: a view-only countdown that label mode opens when a phase ends.
-- It never ends phases or reports status, and exits when the popup is over.
local POPUP = MODE == "popup"
local SHELL = "com.superlogical.terminal.shell"
local REX_BIN = rex.args.rex_bin or "rex"

-- ── drawing (pane modes) ──

local FONT = {
  ["0"] = { "███", "█ █", "█ █", "█ █", "███" },
  ["1"] = { " ██", "  █", "  █", "  █", "  █" },
  ["2"] = { "███", "  █", "███", "█  ", "███" },
  ["3"] = { "███", "  █", "███", "  █", "███" },
  ["4"] = { "█ █", "█ █", "███", "  █", "  █" },
  ["5"] = { "███", "█  ", "███", "  █", "███" },
  ["6"] = { "███", "█  ", "███", "█ █", "███" },
  ["7"] = { "███", "  █", "  █", "  █", "  █" },
  ["8"] = { "███", "█ █", "███", "█ █", "███" },
  ["9"] = { "███", "█ █", "███", "  █", "███" },
  [":"] = { " ", "▪", " ", "▪", " " },
}

-- Colours (256-colour). Each phase has one accent; everything else is
-- neutral, so the accent always marks the thing that's counting.
local ACCENT = { focus = "\27[38;5;203m", short = "\27[38;5;114m", long = "\27[38;5;75m" }
local AMBER = "\27[38;5;221m"
local MUTED = "\27[38;5;244m"
local FAINT = "\27[38;5;238m"
local BOLD, RESET = "\27[1m", "\27[0m"

-- Display width of UTF-8 text without escape codes. Emoji and CJK take two
-- columns, so a task like "写计划" still centres correctly.
local function cp_width(cp)
  if (cp >= 0x1100 and cp <= 0x115F) or (cp >= 0x2E80 and cp <= 0xA4CF)
    or (cp >= 0xAC00 and cp <= 0xD7A3) or (cp >= 0xF900 and cp <= 0xFAFF)
    or (cp >= 0xFE30 and cp <= 0xFE4F) or (cp >= 0xFF00 and cp <= 0xFF60)
    or (cp >= 0xFFE0 and cp <= 0xFFE6) or (cp >= 0x1F300 and cp <= 0x1FAFF) then
    return 2
  end
  return 1
end

local function chars(s)
  -- Iterates UTF-8 characters as (char, codepoint).
  local i = 1
  return function()
    if i > #s then return nil end
    local c = s:byte(i)
    local n = c < 0x80 and 1 or c < 0xE0 and 2 or c < 0xF0 and 3 or 4
    local ch = s:sub(i, i + n - 1)
    local cp = c
    if n > 1 then
      cp = c % (2 ^ (7 - n))
      for k = 2, n do cp = cp * 64 + (s:byte(i + k - 1) or 128) % 64 end
    end
    i = i + n
    return ch, cp
  end
end

local function width(s)
  s = s:gsub("\27%[[%d;?]*%a", "")
  local n = 0
  for _, cp in chars(s) do n = n + cp_width(cp) end
  return n
end

-- Cuts plain text to `max` columns, ending in "…" when it had to cut.
local function fit(s, max)
  if width(s) <= max then return s end
  local out, n = {}, 0
  for ch, cp in chars(s) do
    local w = cp_width(cp)
    if n + w > max - 1 then break end
    out[#out + 1] = ch
    n = n + w
  end
  return table.concat(out) .. "…"
end

-- The pane's size, kept current by terminal.size_changed (see the bottom).
-- Asking for it each draw isn't enough: right after the pane is floated or
-- docked, Rex still reports the old size until the app has laid it out.
local cols_now, rows_now
local function size()
  if cols_now then return cols_now, rows_now end
  if not rex.block_id then return 40, 10 end
  local r = rex.block.call("com.superlogical.terminal", "size", { block_id = rex.block_id })
  if type(r) ~= "table" then return 40, 10 end
  cols_now, rows_now = tonumber(r.columns) or 40, tonumber(r.rows) or 10
  return cols_now, rows_now
end

local function center(line, cols)
  local pad = math.max(0, math.floor((cols - width(line)) / 2))
  return string.rep(" ", pad) .. line
end

local function big(text)
  local rows = { "", "", "", "", "" }
  local first = true
  for ch in text:gmatch(".") do
    local g = FONT[ch]
    if g then
      for i = 1, 5 do rows[i] = rows[i] .. (first and "" or " ") .. g[i] end
      first = false
    end
  end
  return rows
end

-- "SHORT BREAK" → "S H O R T   B R E A K" when there's room for it.
local function spaced(s, max)
  local words = {}
  for w in s:upper():gmatch("%S+") do words[#words + 1] = (w:gsub("(.)", "%1 "):gsub(" $", "")) end
  local wide = table.concat(words, "   ")
  if width(wide) <= max then return wide end
  return s:upper()
end

-- A key spec such as "ctrl+alt+shift+p" as the Mac shows it: ⌃⌥⇧P.
local KEYCAP = { ctrl = "⌃", alt = "⌥", opt = "⌥", option = "⌥", shift = "⇧", cmd = "⌘", super = "⌘" }
local function keycap(spec)
  if type(spec) ~= "string" or spec == "" then return nil end
  local out = {}
  for part in spec:gmatch("[^+]+") do out[#out + 1] = KEYCAP[part:lower()] or part:upper() end
  return table.concat(out)
end

local function bar(fraction, w, accent)
  fraction = math.max(0, math.min(1, fraction))
  local filled = math.floor(fraction * w + 0.5)
  return accent .. string.rep("━", filled) .. FAINT .. string.rep("━", w - filled) .. RESET
end

local function rounds_meta(st)
  local rounds = tonumber(st.cfg.rounds) or 4
  if rounds <= 0 then return nil end
  local total = tonumber(st.focus_done) or 0
  local done = total % rounds
  if done == 0 and total > 0 and st.phase == "long" then done = rounds end
  local d = {}
  for i = 1, rounds do d[#d + 1] = i <= done and "●" or "○" end
  -- The focus you're in (or about to start) is the next one in the set.
  local current = st.phase == "focus" and math.min(done + 1, rounds) or done
  return table.concat(d, " "), string.format("round %d of %d", math.max(current, 1), rounds)
end

local last_frame -- { st, left, event }, to redraw on resize without re-reading state
-- While a pane is mid-move its size is stale, so draw nothing until the new
-- size arrives (or this many seconds pass, in case it never changes).
local hold_draw_until = 0

-- Draws the timer, most important first:
--   event      "✓ Focus complete" (only while the popup is up)
--   label      the phase, in its accent colour, with PAUSED / UP NEXT
--   clock      big digits, accent when running, muted otherwise
--   bar        progress through the phase
--   task       what you're focusing on, in normal text
--   meta       round dots and "round 2 of 4", muted
--   hint       the key that starts a waiting phase
-- Rows that don't fit are dropped from the bottom of that list, and gaps go
-- first. Below 7 rows it switches to a one-line layout.
local function draw(st, left, event, force)
  last_frame = { st, left, event }
  if not force and C.now() < hold_draw_until then return end
  local cols, rows = size()
  local phase = C.PHASES[st.phase]
  local accent = ACCENT[st.phase] or ""
  local running = st.status == "running"
  local planned = tonumber(st.planned) or 1
  local fraction = st.status == "waiting" and 0 or (planned - left) / planned
  local clock = C.clock(left)
  local task = st.task and st.task ~= "" and st.task or nil
  local dots, round_text = rounds_meta(st)
  local inner = math.max(4, cols - 4)

  local status_word = st.status == "paused" and "PAUSED" or st.status == "waiting" and "UP NEXT" or nil
  local label = spaced(phase.title, inner - (status_word and #status_word + 3 or 0))
  local label_line = accent .. BOLD .. label .. RESET
  if status_word then label_line = label_line .. MUTED .. "  ·  " .. AMBER .. status_word .. RESET end

  local event_line
  if event then
    local what = C.PHASES[event.phase] and C.PHASES[event.phase].title or "Phase"
    if event.completed then
      event_line = (ACCENT[event.phase] or "") .. BOLD .. "✓ " .. fit(what .. " complete", inner - 2) .. RESET
    else
      event_line = MUTED .. "↷ " .. fit(what .. " skipped", inner - 2) .. RESET
    end
  end

  local hint
  if st.status == "waiting" or st.status == "paused" then
    local keys = st.cfg.keys or {}
    local k = keycap(keys.toggle) or keycap(keys.menu)
    local verb = st.status == "paused" and "resume" or "start"
    hint = k and (MUTED .. k .. " " .. verb .. RESET) or (MUTED .. "Pomodoro: Toggle to " .. verb .. RESET)
  end

  local lines = {}
  if rows >= 7 and cols >= 24 then
    -- Blocks with a priority (lower = more important) and the blank rows
    -- above them. When space runs out, things go in this order (highest
    -- score first): small gaps by the task and round line, the round line,
    -- the gaps framing the clock, the hint, the task, the bar, the label.
    -- The event and the clock always stay.
    local clock_rows = big(clock)
    local clock_w = width(clock_rows[1])
    local bar_w = math.min(inner, math.max(clock_w + 6, 20))
    local blocks = {}
    local function add(prio, gap, ls, gap_score)
      blocks[#blocks + 1] = { prio = prio, gap = gap, lines = ls, gap_score = gap_score or (20 + prio) }
    end
    if event_line then add(1, 0, { event_line }) end
    add(2, event_line and 1 or 0, { label_line }, 5.2)
    local clock_color = running and accent or MUTED
    local cl = {}
    for i, r in ipairs(clock_rows) do cl[i] = clock_color .. r .. RESET end
    add(1, 1, cl, 5.1)
    add(3, 1, { bar(fraction, bar_w, running and accent or AMBER) }, 5.3)
    if task then add(4, 1, { fit(task, inner) }) end
    if dots then add(6, task and 0 or 1, { MUTED .. dots .. "   " .. round_text .. RESET }) end
    if hint then add(5, 1, { hint }) end

    local function total()
      local n = 0
      for _, b in ipairs(blocks) do n = n + #b.lines + b.gap end
      return n
    end
    while total() > rows do
      local best, at, is_gap = 0, nil, false
      for i, b in ipairs(blocks) do
        if b.gap > 0 and b.gap_score > best then best, at, is_gap = b.gap_score, i, true end
        if b.prio > 1 and b.prio > best then best, at, is_gap = b.prio, i, false end
      end
      if not at then break end
      if is_gap then blocks[at].gap = blocks[at].gap - 1 else table.remove(blocks, at) end
    end
    -- The first block needs no gap above it.
    if blocks[1] then blocks[1].gap = 0 end
    for _, b in ipairs(blocks) do
      for _ = 1, b.gap do lines[#lines + 1] = "" end
      for _, l in ipairs(b.lines) do lines[#lines + 1] = center(l, cols) end
    end
  else
    -- Compact: "FOCUS  12:34" then a bar, then the task if there's a row.
    local head = (event_line and (event_line .. "  ") or "") .. accent .. BOLD .. phase.title:upper() .. RESET
      .. "  " .. (running and BOLD or MUTED) .. clock .. RESET
      .. (status_word and (MUTED .. "  " .. AMBER .. status_word .. RESET) or "")
    if rows <= 1 then
      lines[1] = center(head, cols)
    else
      lines[#lines + 1] = center(head, cols)
      lines[#lines + 1] = center(bar(fraction, math.min(inner, 30), running and accent or AMBER), cols)
      if rows >= 3 and task then lines[#lines + 1] = center(fit(task, inner), cols) end
      if rows >= 4 and hint then lines[#lines + 1] = center(hint, cols) end
    end
  end

  -- Vertically center, redraw in place (no full clear, so no flicker).
  -- A forced draw follows a resize, where old cells can be left anywhere.
  local top = math.max(0, math.floor((rows - #lines) / 2))
  local out = { force and "\27[?25l\27[2J\27[H" or "\27[?25l\27[H" }
  for _ = 1, top do out[#out + 1] = "\27[K\n" end
  for i, l in ipairs(lines) do
    out[#out + 1] = l .. "\27[K" .. (i < #lines and "\n" or "")
  end
  out[#out + 1] = "\27[J"
  io.write(table.concat(out))
  io.flush()
end

-- ── status reporting ──

local last_report
local function report(fields)
  if HEADLESS or POPUP then return end
  local s = C.osc_status(fields)
  if s == last_report then return end
  last_report = s
  io.write(s)
  io.flush()
end

local last_label
local function set_label(text)
  if not HEADLESS then return end
  -- The window this timer was started from; the ticker's own session.
  local st_window = rex.args.window_id
  if not st_window or text == last_label then return end
  last_label = text
  rex.session.set_window_label{ window_id = st_window, label = text }
end

local function restore_label(st)
  if not HEADLESS then return end
  set_label((st and st.window_label) or "")
end

-- ── the clock ──

local notified_at
local done_until = 0

local function notify(st)
  local jf = st.just_finished
  if not jf or not jf.completed or jf.at == notified_at then return end
  notified_at = jf.at
  local text = C.finished_message(st)
  local how = st.cfg.notify or "auto"
  if how == "auto" then how = HEADLESS and "system" or "rex" end
  if how == "rex" or how == "both" then
    -- Hold `done` for a moment so Rex treats it as a finish, not a blip.
    report({ state = "done", msg = text })
    done_until = C.now() + (tonumber(st.cfg.done_hold) or 3)
    if st.cfg.bell ~= false and not HEADLESS then io.write("\7"); io.flush() end
  end
  if how == "system" or how == "both" or (HEADLESS and how == "rex") then
    C.system_notify("🍅 Pomodoro", text, st.cfg.bell ~= false)
  end
end

local function quit(st)
  report({ state = "clear" })
  restore_label(st)
  if not HEADLESS then io.write("\27[?25h\27[H\27[2J"); io.flush() end
  rex.stop(0)
end

-- ── popping out on done ──
--
-- When a phase ends with on_done = "float", the timer comes to the front as a
-- floating pane for popup_secs (or until Pomodoro: Dismiss Popup), then goes
-- back: a split docks under the pane it came from, a float returns to its
-- old size. Label mode has no pane, so it opens a view-only popup instead.

local popped -- { kind = "tiled" | "floating" | "popup", bounds = ... }

local function my_layer()
  if not rex.block_id then return nil end
  local view = rex.session.view{}
  if type(view) ~= "table" then return nil end
  for _, w in ipairs(view.windows or {}) do
    for _, l in ipairs(w.layers or {}) do
      for _, b in ipairs(l.blocks or {}) do
        if b.block_id == rex.block_id then return l, w end
      end
    end
  end
end

local function bring_forward(layer_id, focus)
  rex.session.raise_layer{ layer_id = layer_id }
  if focus then rex.session.set_layer_state{ layer_id = layer_id, state = "normal", focus = true } end
end

-- Called just before the pane moves or resizes. The frame on screen was
-- centred for the old size, so blank it, and hold drawing until the new
-- size arrives (terminal.size_changed below), so the first frame the popup
-- shows is already centred.
local function before_move()
  if HEADLESS then return end
  io.write("\27[2J")
  io.flush()
  hold_draw_until = C.now() + 2
end

local function pop(st)
  local cfg = st.cfg
  local bounds = cfg.popup_bounds or { 0.3, 0.3, 0.4, 0.32 }
  -- popup_style "new" (default): a separate popup layer opened at its final
  -- place, running this script in mode=popup. Your layout doesn't move, and
  -- there's no pane flying from the split to the centre.
  -- "move": float this pane itself, and dock it back afterwards.
  if HEADLESS or cfg.popup_style ~= "move" then
    local window_id = st.window_id
    if not HEADLESS then
      local _, w = my_layer()
      window_id = w and w.window_id
    end
    if not window_id then return end
    local r, err = rex.session.new_layer{
      window_id = window_id, bounds = bounds, focus = cfg.popup_focus == true,
      layout = { block = { flavor = SHELL, label = "rex-pomodoro-popup", options = {
        command = { REX_BIN, "do", ROOT .. "/scripts/ticker.lua", "root=" .. ROOT, "dir=" .. DIR, "mode=popup" },
        cwd = ROOT } } },
    }
    if r == nil then rex.log("warn", "rex-pomodoro: popup failed: " .. tostring(err)) return end
    -- A block belongs to the connection that made it, and follows its owner's
    -- size. This script never sends one, so the popup would stay at 80x24.
    -- Give it up so the Rex app owns it and lays it out.
    rex.session.disown_block{ block_ids = r.block_ids }
    popped = { kind = "popup" }
    return
  end
  local layer = my_layer()
  if not layer then return end
  if layer.kind == "tiled" then
    before_move()
    local r, err = rex.session.float_block{ block_id = rex.block_id, bounds = bounds }
    if r == nil then
      hold_draw_until = 0
      rex.log("warn", "rex-pomodoro: float failed: " .. tostring(err))
      return
    end
    popped = { kind = "tiled" }
    layer = my_layer()
  else
    popped = { kind = "floating", bounds = layer.bounds }
    before_move()
    rex.session.set_layer_state{ layer_id = layer.layer_id, state = "normal" }
    rex.session.resize_layer{ layer_id = layer.layer_id, bounds = bounds }
  end
  if layer then bring_forward(layer.layer_id, cfg.popup_focus == true) end
end

local function anchor_alive(st)
  if not st.anchor_block_id then return false end
  local list = rex.session.list_blocks{}
  for _, b in ipairs((type(list) == "table" and list.blocks) or {}) do
    if b.block_id == st.anchor_block_id and b.placement == "placed" then return true end
  end
  return false
end

local function dock(st)
  local was = popped
  popped = nil
  if not was or was.kind == "popup" then return end
  local layer = my_layer()
  if not layer or layer.kind == "tiled" then return end
  before_move()
  if was.kind == "tiled" and anchor_alive(st) then
    local size = math.min(0.9, math.max(0.1, tonumber(st.cfg.split_size) or 0.22))
    local r = rex.session.move_block{ block_id = rex.block_id, anchor_block_id = st.anchor_block_id,
      direction = "vertical", side = "after", ratio = 1 - size }
    if r ~= nil then return end
  end
  -- A float goes back to its old place; a split whose pane is gone stays
  -- floating, in the corner.
  rex.session.resize_layer{ layer_id = layer.layer_id, bounds = was.bounds or st.cfg.bounds }
end

local function popup_due(st)
  local u = tonumber(st.popup_until) or 0
  return u == -1 or u > C.now()
end

local function tick_popup()
  local st = C.load(DIR)
  if not st or st.status == "stopped" or not popup_due(st) then
    io.write("\27[?25h"); io.flush()
    return rex.stop(0)
  end
  local left = st.status == "waiting" and (tonumber(st.planned) or 0) or C.remaining(st)
  draw(st, left, st.just_finished)
end

local function tick()
  local st = C.load(DIR)
  if not st or st.status == "stopped" then return quit(st) end

  if st.status == "running" and C.remaining(st) <= 0 then
    local new = C.finish(DIR, st, true)
    if new.cfg.on_done == "float" then
      local secs = tonumber(new.cfg.popup_secs) or 15
      new.popup_until = secs > 0 and (C.now() + secs) or -1
    end
    st = C.save(DIR, new)
  end
  notify(st)

  -- Pop out while a popup is due; dock once it's over or dismissed.
  if popup_due(st) then
    if not popped then pop(st) end
  elseif popped then
    dock(st)
    if (tonumber(st.popup_until) or 0) ~= 0 then st.popup_until = 0; C.save(DIR, st) end
  end

  local left = C.remaining(st)
  if st.status == "waiting" then left = tonumber(st.planned) or 0 end
  local title = C.PHASES[st.phase].title

  if not HEADLESS then draw(st, left, popped and st.just_finished or nil) end

  if C.now() >= done_until then
    if st.status == "running" then
      local planned = tonumber(st.planned) or 1
      -- No clock in msg: the record then only changes when progress does.
      report({ state = "working", progress = 100 * (planned - left) / planned,
        msg = title .. (st.task and (" · " .. st.task) or "") })
    elseif st.status == "paused" then
      -- idle, not blocked: you paused it yourself, so it shouldn't ask for attention.
      report({ state = "idle", msg = title .. " paused at " .. C.clock(left) })
    else
      report({ state = "idle", msg = title .. " is next" })
    end
  end

  local icon = st.status == "paused" and "⏸" or st.status == "waiting" and "⏭" or "🍅"
  set_label(icon .. " " .. C.clock(left) .. " " .. title)
end

-- Redraw the moment the pane's size changes (a popup opening or docking,
-- or you resizing it), instead of waiting up to a second for the next tick.
if rex.block_id then
  rex.on("terminal.size_changed", function(ctx, ev)
    if ctx.block_id ~= rex.block_id then return end
    if ev.columns and ev.rows then
      cols_now, rows_now = tonumber(ev.columns), tonumber(ev.rows)
    else
      cols_now, rows_now = nil, nil -- ask again on the next draw
    end
    hold_draw_until = 0
    if last_frame then draw(last_frame[1], last_frame[2], last_frame[3], true) end
  end)
  -- A new pane starts at the default 80x24 and is laid out a moment later.
  -- If it still has the default size, wait for the real one (at most a
  -- second) so the first frame is already centred; otherwise draw now.
  local c, r = size()
  if c == 80 and r == 24 then
    cols_now, rows_now = nil, nil
    hold_draw_until = C.now() + 1
  end
end

if POPUP then
  tick_popup()
  rex.every(1, tick_popup)
else
  tick()
  rex.every(1, tick)
end
