-- rex-pomodoro core: timer state, phase rules, and history.
--
-- Shared by the config actions (init.lua) and the ticker script
-- (scripts/ticker.lua). Both run Lua 5.1 with Rex's `rex` table, so this file
-- only uses io/os plus rex.json and rex.exec.
--
-- State lives in one JSON file. Time is stored as the phase's end timestamp
-- (or the seconds left while paused), never as a counter, so any reader can
-- work out the time left without asking the ticker.

local C = {}

local HOME = os.getenv("HOME") or ""
C.default_dir = (os.getenv("XDG_STATE_HOME") or (HOME .. "/.local/state")) .. "/rex-pomodoro"

C.PHASES = {
  focus = { title = "Focus", key = "focus" },
  short = { title = "Short break", key = "short_break" },
  long = { title = "Long break", key = "long_break" },
}

-- ── files ──

local function ensure_dir(dir)
  local f = io.open(dir .. "/.keep", "a")
  if f then f:close(); return end
  rex.exec({ "mkdir", "-p", dir }, { timeout = 5 })
end

local function read_all(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

function C.state_path(dir) return dir .. "/state.json" end
function C.history_path(dir) return dir .. "/history.jsonl" end

function C.load(dir)
  local s = read_all(C.state_path(dir))
  if not s or s == "" then return nil end
  local ok, st = pcall(rex.json.decode, s)
  if not ok or type(st) ~= "table" then return nil end
  return st
end

-- Atomic write: temp file then rename, so a reader never sees half a file.
function C.save(dir, st)
  ensure_dir(dir)
  st.rev = (tonumber(st.rev) or 0) + 1
  local path = C.state_path(dir)
  local tmp = path .. ".tmp"
  local f = assert(io.open(tmp, "w"))
  f:write(rex.json.encode(st))
  f:close()
  assert(os.rename(tmp, path))
  return st
end

function C.log(dir, entry)
  ensure_dir(dir)
  local f = io.open(C.history_path(dir), "a")
  if not f then return end
  f:write(rex.json.encode(entry), "\n")
  f:close()
end

function C.history(dir, since)
  local s = read_all(C.history_path(dir))
  local out = {}
  if not s then return out end
  for line in s:gmatch("[^\n]+") do
    local ok, e = pcall(rex.json.decode, line)
    if ok and type(e) == "table" and (not since or (tonumber(e.ended_at) or 0) >= since) then
      out[#out + 1] = e
    end
  end
  return out
end

-- ── time ──

function C.now() return os.time() end

-- Midnight (local time) of the day `t` falls in.
function C.day_start(t)
  local d = os.date("*t", t or C.now())
  d.hour, d.min, d.sec = 0, 0, 0
  return os.time(d)
end

function C.remaining(st, now)
  if not st or st.status == "stopped" then return 0 end
  if st.status == "paused" then return math.max(0, tonumber(st.paused_left) or 0) end
  return math.max(0, (tonumber(st.ends_at) or 0) - (now or C.now()))
end

function C.clock(secs)
  secs = math.max(0, math.floor(secs + 0.5))
  return string.format("%02d:%02d", math.floor(secs / 60), secs % 60)
end

function C.duration(secs)
  secs = math.floor(secs or 0)
  local h, m = math.floor(secs / 3600), math.floor((secs % 3600) / 60)
  if h > 0 then return string.format("%dh%02dm", h, m) end
  return string.format("%dm", m)
end

-- ── phases ──

function C.minutes_for(cfg, phase)
  return tonumber(cfg[C.PHASES[phase].key]) or 25
end

-- The phase that follows `st.phase`. Every `rounds`-th focus earns a long break.
function C.next_phase(st)
  if st.phase ~= "focus" then return "focus" end
  local rounds = tonumber(st.cfg.rounds) or 4
  local done = (tonumber(st.focus_done) or 0)
  if rounds > 0 and done > 0 and done % rounds == 0 then return "long" end
  return "short"
end

-- A fresh running state for `phase`. Carries over the set count and config.
function C.begin(prev, cfg, phase, minutes, task, where)
  local now = C.now()
  minutes = tonumber(minutes) or C.minutes_for(cfg, phase)
  local planned = math.max(1, math.floor(minutes * 60 + 0.5))
  local st = {
    rev = prev and prev.rev or 0,
    status = "running",
    phase = phase,
    task = task,
    last_task = task or (prev and prev.last_task),
    planned = planned,
    started_at = now,
    ends_at = now + planned,
    paused_left = nil,
    focus_done = prev and prev.status ~= "stopped" and prev.focus_done or 0,
    cfg = cfg,
  }
  -- Where the ticker lives, so a later action can find or reopen it.
  where = where or {}
  st.session_id = where.session_id or (prev and prev.session_id)
  st.window_id = where.window_id or (prev and prev.window_id)
  st.window_label = where.window_label or (prev and prev.window_label)
  st.anchor_block_id = where.anchor_block_id or (prev and prev.anchor_block_id)
  st.popup_until = prev and prev.popup_until
  st.ticker_pid = prev and prev.ticker_pid
  return st
end

function C.pause(st)
  if st.status ~= "running" then return st end
  st.paused_left = C.remaining(st)
  st.status = "paused"
  st.ends_at = nil
  return st
end

function C.resume(st)
  if st.status ~= "paused" then return st end
  st.ends_at = C.now() + (tonumber(st.paused_left) or 0)
  st.paused_left = nil
  st.status = "running"
  return st
end

-- Ends the current phase (completed or skipped), records it, and moves on.
-- With auto_advance the next phase starts now; otherwise it waits.
function C.finish(dir, st, completed)
  local now = C.now()
  local left = C.remaining(st, now)
  local actual = math.max(0, (tonumber(st.planned) or 0) - left)
  if st.cfg.history ~= false and actual > 0 then
    C.log(dir, {
      phase = st.phase, task = st.task, completed = completed,
      planned = st.planned, actual = actual,
      started_at = st.started_at, ended_at = now,
    })
  end
  if st.phase == "focus" and completed then
    st.focus_done = (tonumber(st.focus_done) or 0) + 1
  end
  local nxt = C.next_phase(st)
  local task = nxt == "focus" and (st.task or st.last_task) or nil
  local new = C.begin(st, st.cfg, nxt, nil, task)
  new.just_finished = { phase = st.phase, completed = completed, at = now }
  if st.cfg.auto_advance == false then
    new.status = "waiting"
    new.ends_at = nil
  end
  return new
end

function C.stop(st)
  st.status = "stopped"
  st.ends_at, st.paused_left = nil, nil
  return st
end

-- ── stats ──

function C.summary(entries)
  local s = { pomodoros = 0, focus_secs = 0, break_secs = 0, tasks = {} }
  for _, e in ipairs(entries) do
    if e.phase == "focus" then
      s.focus_secs = s.focus_secs + (tonumber(e.actual) or 0)
      if e.completed then s.pomodoros = s.pomodoros + 1 end
      local t = e.task or "(no task)"
      s.tasks[t] = (s.tasks[t] or 0) + (tonumber(e.actual) or 0)
    else
      s.break_secs = s.break_secs + (tonumber(e.actual) or 0)
    end
  end
  return s
end

-- ── program status (OSC 7501) ──

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

function C.base64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local c1 = math.floor(n / 262144) % 64
    local c2 = math.floor(n / 4096) % 64
    local c3 = math.floor(n / 64) % 64
    local c4 = n % 64
    out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
      .. (b and B64:sub(c3 + 1, c3 + 1) or "=") .. (c and B64:sub(c4 + 1, c4 + 1) or "=")
  end
  return table.concat(out)
end

-- One OSC 7501 report. `fields` holds state and optional kind/progress/msg/title.
function C.osc_status(fields)
  local parts = { "state=" .. fields.state, "app=pomodoro" }
  if fields.kind then parts[#parts + 1] = "kind=" .. fields.kind end
  if fields.progress then parts[#parts + 1] = "progress=" .. math.floor(fields.progress) end
  if fields.title then parts[#parts + 1] = "title=" .. C.base64(fields.title) end
  if fields.msg then parts[#parts + 1] = "msg=" .. C.base64((fields.msg:gsub("%c", " "))) end
  return "\27]7501;" .. table.concat(parts, ":") .. "\27\\"
end

-- A macOS notification, for the label display (no terminal to report to).
function C.system_notify(title, text, sound)
  local script = string.format("display notification %q with title %q", text or "", title or "Pomodoro")
  if sound then script = script .. ' sound name "Glass"' end
  rex.exec({ "osascript", "-e", script }, { timeout = 5 })
end

-- The text shown when a phase ends.
function C.finished_message(st)
  local jf = st.just_finished
  if not jf then return nil end
  local what = C.PHASES[jf.phase].title
  local verb = jf.completed and "done" or "skipped"
  local nxt = C.PHASES[st.phase].title
  local planned = tonumber(st.planned) or 0
  local len = planned % 60 == 0 and (planned / 60 .. "m") or C.clock(planned)
  if st.status == "waiting" then
    return string.format("%s %s. %s (%s) is next", what, verb, nxt, len)
  end
  return string.format("%s %s. %s, %s", what, verb, nxt, len)
end

return C
