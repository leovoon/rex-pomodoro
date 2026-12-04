-- rex-pomodoro for Rex: a pomodoro timer driven from the command palette.
--
-- Rex config actions can ask questions (rex.ui) but can't run timers, and
-- `rex do` scripts can run timers but can't ask. So this plugin has two
-- halves sharing one state file:
--
--   these actions   start, pause/resume, skip, stop, a menu, and stats,
--                   asking in the command palette when an argument is missing
--   the ticker      scripts/ticker.lua, run with `rex do`, which keeps time,
--                   ends phases, and shows the countdown
--
-- In ~/.config/rex/init.lua, with Amber:
--
--   { "leovoon/rex-pomodoro", path = "/Users/leovoon/personal/rex-pomodoro",
--     opts = { display = "split", keys = { menu = "ctrl+alt+p" } } }
--
-- or directly:
--
--   dofile("/path/to/rex-pomodoro/lua/rex-pomodoro/init.lua").setup{}
--
-- Every prompt can be skipped with an argument, so scripts ask nothing:
--
--   rex do pomodoro_start phase=focus minutes=25 task="write plan"
--   rex do pomodoro_toggle
--
-- setup options (see DEFAULTS for values):
--   display       where the countdown shows: "split" (a small pane under the
--                 focused one), "float" (a floating layer), or "label" (the
--                 tab's label only, ticker runs in the background)
--   split_size    the split's share of the focused pane, 0..1
--   bounds        the floating layer's { x, y, w, h } as window fractions
--   focus, short_break, long_break   minutes (fractions allowed)
--   rounds        focus sessions before a long break (0 = never)
--   auto_advance  start the next phase as soon as one ends
--   ask_task      ask what you're focusing on when a focus starts
--   history       record finished phases to history.jsonl, enables stats
--   notify        "auto" (Rex's own in pane modes, macOS in label mode),
--                 "rex", "system", "both", or "none"
--   bell          ring the bell / play a sound when a phase ends
--   done_hold     seconds the "done" status shows before the next phase
--   on_done       "float" pops the timer out as a floating pane on top when
--                 a phase ends, or "none"
--   popup_style   "new" opens a separate popup pane at its final place;
--                 "move" floats the timer pane itself and docks it back
--   popup_bounds  the popup's { x, y, w, h } as window fractions
--   popup_secs    seconds before the popup docks back (0 = until Dismiss)
--   popup_focus   also focus the popup (and switch to its tab)
--   state_dir     where state.json and history.jsonl live
--   rex_bin       the rex CLI used to run the ticker
--   keys          keys for actions by short name: menu, start, toggle,
--                 skip, stop, show, stats

local M = {}

local HOME = os.getenv("HOME") or ""
local ROOT = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/lua/[^/]+/[^/]+$") or "."
local C = dofile(ROOT .. "/lua/rex-pomodoro/core.lua")

local DEFAULTS = {
  display = "split",
  split_size = 0.22,
  bounds = { 0.72, 0.03, 0.26, 0.24 },
  on_done = "float",
  popup_style = "new",
  popup_bounds = { 0.3, 0.3, 0.4, 0.32 },
  popup_secs = 15,
  popup_focus = false,
  focus = 25,
  short_break = 5,
  long_break = 15,
  rounds = 4,
  auto_advance = true,
  ask_task = true,
  history = true,
  notify = "auto",
  bell = true,
  done_hold = 3,
  state_dir = C.default_dir,
  rex_bin = nil,
  keys = {},
}
local DISPLAYS = { split = true, float = true, label = true }
local NOTIFY = { auto = true, rex = true, system = true, both = true, none = true }

M.options = {}
for k, v in pairs(DEFAULTS) do M.options[k] = v end

local SHELL = "com.superlogical.terminal.shell"
local LABEL = "rex-pomodoro"
local TICKER = ROOT .. "/scripts/ticker.lua"

local function fail(message) error("rex-pomodoro: " .. message, 0) end

local function check(result, err)
  if result == nil then fail(tostring(err)) end
  return result
end

local function exists(path)
  local f = io.open(path, "r")
  if f then f:close() return true end
  return false
end

-- The Rex server may run with a minimal PATH, so find rex by absolute path.
local function rex_bin()
  if M.options.rex_bin then return M.options.rex_bin end
  local dir = os.getenv("REX_BIN_DIR")
  for _, p in ipairs({ dir and (dir .. "/rex"), HOME .. "/.local/bin/rex", "/usr/local/bin/rex", "/opt/homebrew/bin/rex" }) do
    if p and exists(p) then return p end
  end
  return "rex"
end

-- The settings a timer runs with, snapshotted into the state file so the
-- ticker doesn't need the config.
local function cfg()
  local o = M.options
  return {
    display = o.display, focus = o.focus, short_break = o.short_break, long_break = o.long_break,
    rounds = o.rounds, auto_advance = o.auto_advance, history = o.history,
    notify = o.notify, bell = o.bell, done_hold = o.done_hold,
    on_done = o.on_done, popup_style = o.popup_style, popup_bounds = o.popup_bounds, popup_secs = o.popup_secs,
    popup_focus = o.popup_focus, split_size = o.split_size, bounds = o.bounds,
    keys = o.keys,
  }
end

local function dir() return M.options.state_dir end

-- ── the ticker ──

local function find_block(session_id, block_id)
  local list = rex.session.list_blocks{ session_id = session_id }
  if type(list) ~= "table" then return nil end
  for _, b in ipairs(list.blocks or {}) do
    if (block_id and b.block_id == block_id) or (not block_id and b.label == LABEL) then return b end
  end
end

local function pid_alive(pid)
  if not pid then return false end
  local r = rex.exec({ "kill", "-0", tostring(pid) }, { timeout = 3 })
  return r ~= nil and r.ok
end

local function ticker_running(st)
  if not st then return false end
  if st.cfg.display == "label" then return pid_alive(st.ticker_pid) end
  return st.session_id ~= nil and find_block(st.session_id) ~= nil
end

local function window_of(ctx)
  local view = rex.session.view{}
  if type(view) ~= "table" then return nil, nil end
  local wid = view.active_window_id
  if ctx.block_id then
    for _, w in ipairs(view.windows or {}) do
      local s = rex.json.encode(w)
      if s:find(ctx.block_id, 1, true) then wid = w.window_id end
    end
  end
  for _, w in ipairs(view.windows or {}) do
    if w.window_id == wid then
      -- Rex names unlabeled windows "Window <last 8 hex of id>". Remember
      -- that as no label, so restoring hands it back to Rex's default.
      local label = w.label
      if label and label == "Window " .. tostring(wid):sub(-8) then label = nil end
      return wid, label
    end
  end
  return wid, nil
end

-- Opens the ticker for `st` if it isn't running. Returns the updated state.
local function ensure_ticker(ctx, st)
  if ticker_running(st) then return st end
  local mode = st.cfg.display
  local argv = { rex_bin(), "do", TICKER, "root=" .. ROOT, "dir=" .. dir(), "mode=" .. mode, "rex_bin=" .. rex_bin() }
  if mode == "label" then
    local wid, label = window_of(ctx)
    st.window_id, st.window_label = wid, label
    st.session_id = ctx.session_id
    argv[#argv + 1] = "window_id=" .. tostring(wid)
    table.insert(argv, 3, "-s")
    table.insert(argv, 4, ctx.session_id)
    local h, err = rex.exec.start(argv, { detach = true, stdout = false, stderr = false, cwd = ROOT })
    check(h, err)
    st.ticker_pid = h.pid
    return st
  end
  local block = { flavor = SHELL, label = LABEL, options = { command = argv, cwd = ROOT } }
  local result, err
  if mode == "float" then
    result, err = rex.session.new_layer{ bounds = M.options.bounds, focus = false, layout = { block = block } }
  else
    local size = math.min(0.9, math.max(0.1, tonumber(M.options.split_size) or 0.22))
    result, err = rex.session.new_split{
      anchor_id = ctx.block_id, direction = "vertical", side = "after", ratio = 1 - size,
      focus = false, layout = { block = block },
    }
  end
  check(result, err)
  -- Let the Rex app own the new pane, so it gets its real size right away
  -- (a block follows its owner's size). Harmless if the app already owns it.
  if result.block_ids then rex.session.disown_block{ block_ids = result.block_ids } end
  st.session_id = ctx.session_id
  -- The pane the split hangs off, so a popped-out timer can dock back under it.
  st.anchor_block_id = mode == "split" and ctx.block_id or nil
  return st
end

local function close_ticker(st)
  if not st then return end
  if st.cfg.display == "label" then
    -- The ticker exits on its own within a second and restores the label;
    -- restore it here too in case it isn't running.
    if st.window_id and st.session_id then
      rex.session.set_window_label{ session_id = st.session_id, window_id = st.window_id, label = st.window_label or "" }
    end
    return
  end
  -- Pane modes: the ticker sees `stopped`, clears its status, and exits,
  -- which closes its pane.
end

-- ── asking ──

local function stops(why) return why == "cancelled" or why == "timeout" end

local function phase_items(st)
  local items = {}
  local nxt = st and st.status ~= "stopped" and (st.status == "waiting" and st.phase or C.next_phase(st)) or "focus"
  for _, p in ipairs({ "focus", "short", "long" }) do
    items[#items + 1] = {
      id = p, title = C.PHASES[p].title, icon = p == "focus" and "clock" or "star",
      detail = (C.minutes_for(M.options, p) .. "m") .. (p == nxt and " · next" or ""),
    }
  end
  return items, nxt
end

-- Asks for the phase and its length. Returns phase, minutes, or nil.
local function ask_phase(st)
  if not rex.ui then return "focus", nil end
  local items, nxt = phase_items(st)
  -- The suggested phase first, so Return takes it.
  for i, it in ipairs(items) do
    if it.id == nxt then table.remove(items, i); table.insert(items, 1, it); break end
  end
  local id, why = rex.ui.pick{
    title = "Start a pomodoro", placeholder = "Pick a phase, or type minutes for a focus",
    confirm = "Start", items = items, allow_other = true,
  }
  if id == nil then
    if stops(why) then return nil end
    rex.log("warn", "rex-pomodoro: prompt " .. tostring(why) .. "; starting a focus")
    return "focus", nil
  end
  if type(id) == "table" then
    local mins = tonumber((id.text or ""):match("[%d%.]+"))
    if not mins or mins <= 0 then fail("type a number of minutes, such as 50") end
    return "focus", mins
  end
  return id, nil
end

local function ask_task(st)
  if not M.options.ask_task or not rex.ui then return st and st.last_task end
  local text, why = rex.ui.input{
    title = "What are you focusing on? (optional)", placeholder = "e.g. write the plan",
    value = st and st.last_task or "", confirm = "Focus",
  }
  if text == nil then
    if stops(why) then return false end
    return st and st.last_task
  end
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  return text ~= "" and text or nil
end

-- ── actions ──

local function status_text(st)
  if not st or st.status == "stopped" then return "No pomodoro running" end
  local phase = C.PHASES[st.phase].title
  local left = st.status == "waiting" and (tonumber(st.planned) or 0) or C.remaining(st)
  local parts = { "🍅 " .. phase .. " " .. C.clock(left) }
  if st.status ~= "running" then parts[#parts + 1] = "(" .. st.status .. ")" end
  if st.task then parts[#parts + 1] = "· " .. st.task end
  local rounds = tonumber(st.cfg.rounds) or 4
  if rounds > 0 then
    parts[#parts + 1] = string.format("· %d/%d", (tonumber(st.focus_done) or 0) % rounds, rounds)
  end
  return table.concat(parts, " ")
end

local function result(st)
  if not st then return { status = "stopped" } end
  return {
    status = st.status, phase = st.phase, task = st.task,
    remaining = C.remaining(st), focus_done = st.focus_done, display = st.cfg.display,
  }
end

function M.start(ctx, args)
  args = args or {}
  local st = C.load(dir())
  local phase, minutes = args.phase, args.minutes
  if phase ~= nil and not C.PHASES[phase] then fail("phase must be focus, short, or long") end
  if phase == nil and minutes == nil then
    phase, minutes = ask_phase(st)
    if phase == nil then return { cancelled = true } end
  end
  phase = phase or "focus"
  local task = args.task
  if task == nil and phase == "focus" then
    task = ask_task(st)
    if task == false then return { cancelled = true } end
  end
  -- A running ticker keeps its display; otherwise use the current setting.
  local c = cfg()
  if st and st.status ~= "stopped" and ticker_running(st) then c.display = st.cfg.display end
  local new = C.begin(st, c, phase, minutes, task)
  -- Starting by hand means you've seen the popup; put it back.
  new.popup_until = 0
  new = ensure_ticker(ctx, new)
  return result(C.save(dir(), new))
end

function M.toggle(ctx, args)
  local st = C.load(dir())
  if not st or st.status == "stopped" then return M.start(ctx, args) end
  if st.status == "running" then C.pause(st)
  elseif st.status == "paused" then C.resume(st)
  elseif st.status == "waiting" then
    st = C.begin(st, st.cfg, st.phase, nil, st.task)
  end
  st = ensure_ticker(ctx, st)
  return result(C.save(dir(), st))
end

function M.skip(ctx)
  local st = C.load(dir())
  if not st or st.status == "stopped" then fail("no pomodoro is running") end
  if st.status == "paused" then C.resume(st) end
  st = C.finish(dir(), st, false)
  st = ensure_ticker(ctx, st)
  return result(C.save(dir(), st))
end

function M.stop(ctx)
  local st = C.load(dir())
  if not st or st.status == "stopped" then return { status = "stopped" } end
  local running = st.status == "running" or st.status == "paused"
  if running and st.cfg.history ~= false then
    local actual = (tonumber(st.planned) or 0) - C.remaining(st)
    if actual > 0 then
      C.log(dir(), { phase = st.phase, task = st.task, completed = false, planned = st.planned,
        actual = actual, started_at = st.started_at, ended_at = C.now() })
    end
  end
  C.save(dir(), C.stop(st))
  close_ticker(st)
  return { status = "stopped" }
end

local function popup_open(st)
  local u = st and tonumber(st.popup_until) or 0
  return u == -1 or u > C.now()
end

-- Puts a popped-out timer back where it was. The ticker sees popup_until = 0
-- and docks it within a second.
function M.dismiss(ctx)
  local st = C.load(dir())
  if not st or not popup_open(st) then return { dismissed = false } end
  st.popup_until = 0
  C.save(dir(), st)
  return { dismissed = true }
end

function M.show(ctx)
  local st = C.load(dir())
  if not st or st.status == "stopped" then fail("no pomodoro is running") end
  if not ticker_running(st) then st = C.save(dir(), ensure_ticker(ctx, st)) end
  return result(st)
end

function M.stats(ctx, args)
  if M.options.history == false then fail("history is off (history = false)") end
  local days = math.max(1, math.floor(tonumber(args and args.days) or 7))
  local today = C.day_start()
  local entries = C.history(dir(), today - (days - 1) * 86400)
  local by_day = {}
  for _, e in ipairs(entries) do
    local d = C.day_start(tonumber(e.ended_at))
    by_day[d] = by_day[d] or {}
    table.insert(by_day[d], e)
  end
  local items, out = {}, {}
  for i = 0, days - 1 do
    -- Step back by calendar day; 86400s can be off by an hour around DST.
    local d = C.day_start(today - i * 86400 + 43200)
    local s = C.summary(by_day[d] or {})
    out[#out + 1] = { day = os.date("%Y-%m-%d", d), pomodoros = s.pomodoros, focus_secs = s.focus_secs }
    items[#items + 1] = {
      id = os.date("%Y-%m-%d", d), icon = "clock",
      title = (i == 0 and "Today" or os.date("%a %d %b", d)),
      subtitle = s.pomodoros .. " pomodoros · " .. C.duration(s.focus_secs) .. " focus",
      detail = string.rep("●", math.min(s.pomodoros, 12)),
    }
  end
  local s = C.summary(by_day[today] or {})
  local tasks = {}
  for t, secs in pairs(s.tasks) do tasks[#tasks + 1] = { task = t, secs = secs } end
  table.sort(tasks, function(a, b) return a.secs > b.secs end)
  for _, t in ipairs(tasks) do
    items[#items + 1] = { id = "task:" .. t.task, icon = "tag", title = t.task,
      subtitle = "today", detail = C.duration(t.secs) }
  end
  if ctx.origin ~= "cli" and ctx.origin ~= "api" and rex.ui then
    rex.ui.pick{ title = "Pomodoro stats, last " .. days .. " days", items = items, confirm = "Close" }
  end
  return { days = out, today_tasks = tasks }
end

function M.menu(ctx, args)
  if not rex.ui then return M.toggle(ctx, args) end
  local st = C.load(dir())
  local active = st and st.status ~= "stopped"
  local items = {}
  local function add(id, title, icon, detail) items[#items + 1] = { id = id, title = title, icon = icon, detail = detail } end
  if active then
    if st.status == "running" then add("toggle", "Pause", "clock")
    elseif st.status == "paused" then add("toggle", "Resume", "clock")
    else add("toggle", "Start " .. C.PHASES[st.phase].title, "clock") end
    if st.status ~= "waiting" then
      local nxt = C.next_phase(st)
      add("skip", "Skip to " .. C.PHASES[nxt].title, "star")
    end
    add("start", "Start something else…", "plus")
    if popup_open(st) then add("dismiss", "Dismiss popup", "link") end
    if not ticker_running(st) then add("show", "Show timer", "terminal", st.cfg.display) end
    add("stop", "Stop", "gear")
  else
    add("start", "Start…", "plus")
  end
  if M.options.history ~= false then
    local s = C.summary(C.history(dir(), C.day_start()))
    add("stats", "Stats", "tag", s.pomodoros .. " today · " .. C.duration(s.focus_secs))
  end
  local id, why = rex.ui.pick{ title = status_text(st), placeholder = "Pomodoro", confirm = "Run", items = items }
  if id == nil then return { cancelled = true, reason = why } end
  return M[id](ctx, {})
end

function M.setup(opts)
  for k, v in pairs(opts or {}) do
    if DEFAULTS[k] == nil and k ~= "rex_bin" then
      rex.log("warn", "rex-pomodoro: ignoring unknown option " .. tostring(k))
    else
      M.options[k] = v
    end
  end
  if not DISPLAYS[M.options.display] then
    rex.log("warn", "rex-pomodoro: display must be split, float, or label; using split")
    M.options.display = "split"
  end
  if not NOTIFY[M.options.notify] then
    rex.log("warn", "rex-pomodoro: unknown notify " .. tostring(M.options.notify) .. "; using auto")
    M.options.notify = "auto"
  end
  if M.options.on_done ~= "float" and M.options.on_done ~= "none" then
    rex.log("warn", "rex-pomodoro: on_done must be float or none; using float")
    M.options.on_done = "float"
  end
  if M.options.popup_style ~= "new" and M.options.popup_style ~= "move" then
    rex.log("warn", "rex-pomodoro: popup_style must be new or move; using new")
    M.options.popup_style = "new"
  end

  local function action(name, title, description, run, args)
    rex.action{
      name = "pomodoro_" .. name, title = "Pomodoro: " .. title, description = description,
      category = "Pomodoro", keywords = "pomodoro timer focus break tomato",
      args = args, run = run,
    }
  end

  action("menu", "Menu…", "Show the timer's status and what you can do next.",
    function(ctx, args) return M.menu(ctx, args) end)
  action("start", "Start…", "Start a focus or a break. Asks for the phase and task unless given.",
    function(ctx, args) return M.start(ctx, args) end,
    { phase = "string?", minutes = "number?", task = "string?" })
  action("toggle", "Pause / Resume", "Pause or resume the timer, or start one if none is running.",
    function(ctx, args) return M.toggle(ctx, args) end,
    { phase = "string?", minutes = "number?", task = "string?" })
  action("skip", "Skip Phase", "End the current phase now and go to the next.",
    function(ctx) return M.skip(ctx) end)
  action("stop", "Stop", "Stop the timer and close its display.",
    function(ctx) return M.stop(ctx) end)
  action("show", "Show Timer", "Reopen the countdown if its pane was closed.",
    function(ctx) return M.show(ctx) end)
  action("dismiss", "Dismiss Popup", "Put a timer that popped out when a phase ended back in its place.",
    function(ctx) return M.dismiss(ctx) end)
  if M.options.history ~= false then
    action("stats", "Stats", "Pomodoros and focus time per day, and today's tasks.",
      function(ctx, args) return M.stats(ctx, args) end, { days = "integer?" })
  end

  for short, key in pairs(M.options.keys or {}) do
    rex.bind(key, "pomodoro_" .. short)
  end
  return M
end

return M
