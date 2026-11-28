-- Recorder: record from the mics and play takes back. The right pane draws a
-- segmented level meter (falls back smoothly, holds the peak), the level of
-- the last 8 s scrolling by, a pulsing record light and the time.
-- on_command("selfcheck") runs the audio stream's M6 self-check.
local ui    = require "tb.ui"
local audio = require "tb.audio"
local media = require "tb.media"
local fs    = require "tb.fs"
local timer = require "tb.timer"

local floor, min, max, sin = math.floor, math.min, math.max, math.sin

local ID  = "com.tab5os.recorder"
local DIR = "home:/recordings"
local s = ui.state{ files = {}, status = "" }
local files = {}
local rec, player, rec_t0 = nil, nil, 0
local view
local LEVEL_MS = 50
local HIST = 160                             -- 8 s of levels
local levels = {}                            -- rms dB, oldest first
local rms_in, peak_in = -100, -100           -- the latest reading
local shown, hold, hold_t = -60, -60, 0      -- what the meter shows; peak hold
local pulse = 0
local last_saved
local stopping = false                       -- R pressed, the file is being finished
local rec_file                               -- the take being recorded (listed as "Recording…")
local last_toggle = -10000

local function scan()
  local list = fs.list(DIR)
  if not list then
    fs.mkdir(DIR)
    list = {}
  end
  files = {}
  local items = {}
  for _, e in ipairs(list) do
    if not e.dir and e.name:lower():match("%.wav$") and not e.name:match("^selfcheck")
       and not (rec and e.name == rec_file) then
      files[#files + 1] = e.name
    end
  end
  table.sort(files, function(a, b) return a > b end)       -- newest first
  local today = os.date("%Y%m%d")
  local MON = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
  for i, f in ipairs(files) do
    local st = fs.stat(DIR .. "/" .. f)
    local secs = st and math.max(0, (st.size - 44) / 96000) or 0
    -- rec-YYYYMMDD-HHMMSS.wav: say when, so takes differ in a narrow pane too
    local y, mo, d, hh, mi, ss = f:match("^rec%-(%d%d%d%d)(%d%d)(%d%d)%-(%d%d)(%d%d)(%d%d)%.wav$")
    local label
    if y then
      label = (y .. mo .. d == today) and string.format("%s:%s:%s", hh, mi, ss)
              or string.format("%d %s %s:%s", tonumber(d), MON[tonumber(mo)] or mo, hh, mi)
    else
      label = f:gsub("%.wav$", ""):sub(1, 40)
    end
    items[i] = string.format("%s\t%d:%02d", label, secs // 60, floor(secs % 60))
  end
  if rec then table.insert(items, 1, "• Recording…\t") end
  s.files = items
end

-- ---- drawing -----------------------------------------------------------------------------

local function mmss(ms)
  ms = floor(ms / 1000)
  return string.format("%d:%02d", ms // 60, ms % 60)
end

local function seg_col(db)
  if db >= -3 then return "err" elseif db >= -12 then return "warn" end
  return "ok"
end

local function draw(c, w, h)
  c:clear("bg")
  local x0, x1 = 8, w - 8
  local tfont = w >= 560 and "big" or "title"         -- the time: 64 px digits only when there's room
  -- header: light, state, time
  local y = 14
  if rec and stopping then
    c:fill_circle(x0 + 22, y + 34, 14, "err")
    c:text(x0 + 56, y + 34, "Saving…", "text", "title", "lm")
  elseif rec then
    local a = 0.55 + 0.45 * (0.5 + 0.5 * sin(pulse * 2 * math.pi))
    c:alpha(a * 0.3):fill_circle(x0 + 22, y + 34, 22, "err")
    c:alpha(a):fill_circle(x0 + 22, y + 34, 14, "err")
    c:alpha(1):text(x0 + 56, y + 34, "Recording", "text", "title", "lm")
    c:text(x1, y + 34, mmss(timer.now() - rec_t0), "text", tfont, "rm")
  elseif player then
    c:tri(x0 + 10, y + 16, x0 + 10, y + 52, x0 + 40, y + 34, "accent")
    c:text(x0 + 56, y + 34, "Playing", "text", "title", "lm")
    local pos, dur = player:position(), player:duration() or 0
    c:text(x1, y + 34, mmss(pos), "text", tfont, "rm")
    local by = y + 80
    c:fill_rect(x0, by, x1 - x0, 8, "surface2", 4)
    if dur > 0 then c:fill_rect(x0, by, max(8, (x1 - x0) * min(1, pos / dur)), 8, "accent", 4) end
  else
    c:fill_circle(x0 + 22, y + 34, 14, "surface2")
    c:text(x0 + 56, y + 34, "Ready", "text", "title", "lm")
    if w >= 560 then
      c:text(x1, y + 34, last_saved and ("Saved " .. last_saved) or "R records", "dim", "small", "rm")
    else
      c:text(x0 + 56, y + 62, last_saved and "Saved" or "R records", "dim", "small", "lt")
    end
  end
  -- level meter: 40 segments over -60..0 dBFS
  local my = y + 128
  local n = 40
  local gap = 3
  local sw = (x1 - x0 - gap * (n - 1)) / n
  local lit = floor((shown + 60) / 60 * n + 0.5)
  local hseg = floor((hold + 60) / 60 * n + 0.5)
  for i = 1, n do
    local db = -60 + 60 * i / n
    local on = rec and i <= lit
    local col = seg_col(db)
    c:alpha(on and 1 or 0.14):fill_rect(x0 + (i - 1) * (sw + gap), my, sw, 30, col, 2)
  end
  c:alpha(1)
  if rec and hseg >= 1 then
    c:fill_rect(x0 + (hseg - 1) * (sw + gap), my - 4, sw, 38, "text", 2)
  end
  for _, db in ipairs({ -60, -48, -36, -24, -12, 0 }) do
    local x = x0 + (x1 - x0) * (db + 60) / 60
    c:text(x, my + 40, tostring(db), "dim", "small", db == -60 and "lt" or db == 0 and "rt" or "ct")
  end
  if rec then
    c:text(x1, my - 10, string.format("%.0f dB", max(-99, rms_in)), "dim", "small", "rb")
  end
  -- history: the last 8 s, newest at the right, mirrored about a centre line
  local hy, hh = my + 84, h - (my + 84) - 8
  if hh > 60 then
    c:fill_rect(x0, hy, x1 - x0, hh, "surface", 10)
    local mid = hy + hh / 2
    c:line(x0 + 10, mid, x1 - 10, mid, "border", 1)
    local cw = (x1 - x0 - 20) / HIST
    local start = HIST - #levels
    for i, db in ipairs(levels) do
      local v = max(0, (db + 60) / 60)
      local bh = max(1, v * (hh / 2 - 10))
      local x = x0 + 10 + (start + i - 1) * cw
      c:fill_rect(x, mid - bh, max(1, cw - 1), 2 * bh, seg_col(db), 1)
    end
    if #levels == 0 then
      c:text((x0 + x1) / 2, mid - 22, w >= 560 and "The level of the last 8 s shows here while recording"
             or "Level, last 8 s", "dim", "small", "cm")
    end
  end
end

-- Meter ballistics and the light run on frames while recording or playing.
local function animate()
  if view:animating() then return end
  view:animate(function(c, dt, now)
    pulse = (pulse + dt / 1.4) % 1
    local target = rec and rms_in or -60
    if target > shown then shown = target else shown = max(target, shown - 24 * dt) end   -- 24 dB/s fall
    if rec and peak_in > hold then hold, hold_t = peak_in, now
    elseif (now - hold_t) & 0xFFFF > 1200 then hold = max(-60, hold - 30 * dt) end
    if not rec and not player and shown <= -59.9 then return false end
  end)
end

local list_w

local function stop_play()
  if player then player:close() end
  player = nil
end

local function toggle_rec()
  -- A second press within 0.4 s is a bounce or a double tap, not a new take.
  local now = timer.now()
  if now - last_toggle < 400 then return end
  last_toggle = now
  if rec then
    if not stopping then
      stopping = true
      rec:stop()
      view:redraw()
    end
    return
  end
  stop_play()
  local name = "rec-" .. os.date("%Y%m%d-%H%M%S") .. ".wav"
  levels = {}
  local r, err = audio.record{
    path = DIR .. "/" .. name, rate = 48000, channels = 1, level_ms = LEVEL_MS,
    on_level = function(rms, peak)
      rms_in, peak_in = rms, peak
      levels[#levels + 1] = rms
      if #levels > HIST then table.remove(levels, 1) end
    end,
    on_event = function(what)
      rec, stopping = nil, false
      last_saved = name:gsub("%.wav$", "")
      scan()
      view:redraw()
    end,
  }
  if not r then
    s.status = err == "busy" and "The microphone is in use by another app" or ("Can't record: " .. err)
    return
  end
  rec, rec_t0, rec_file = r, timer.now(), name
  s.status = ""
  scan()                                     -- the new take shows at the top
  animate()
end

local function toggle_play(i)
  i = i or (list_w and list_w:selected())
  if player then
    stop_play()
    view:redraw()
    return
  end
  if rec or not i or not files[i] then return end
  local p, err = audio.play(DIR .. "/" .. files[i], { category = "media", on_event = function(what)
    if what == "ended" or what == "stopped" or what == "error" then player = nil; view:redraw() end
  end })
  if not p then s.status = "Can't play: " .. err return end
  player = p
  animate()
end

local function delete()
  local i = list_w and list_w:selected()
  if rec or not i or not files[i] then return end
  if ui.confirm("Delete recording", "Delete " .. files[i] .. "?") then
    stop_play()
    fs.remove(DIR .. "/" .. files[i])
    scan()
  end
end

-- ---- self-check (docs/m6-brief.md: SELFCHECK <id> <step> PASS|FAIL|SKIP <detail>) ----

local failed
local function sc(step, ok, detail)
  local r = ok == nil and "SKIP" or (ok and "PASS" or "FAIL")
  if ok == false then failed = true end
  print(string.format("SELFCHECK %s %s %s %s", ID, step, r, detail or ""))
end

-- A 16-bit stereo 44.1 kHz WAV (resampled to 48 kHz on the way out).
local function make_wav(path, secs)
  local rate, hz = 44100, 440
  local t = {}
  for i = 1, rate do
    local v = math.floor(6000 * math.sin(2 * math.pi * hz * i / rate))
    t[i] = string.pack("<i2i2", v, v // 2)
  end
  local chunk = table.concat(t)
  t = nil
  local bytes = #chunk * secs
  local hdr = string.pack("<c4I4c4c4I4I2I2I4I4I2I2c4I4", "RIFF", 36 + bytes, "WAVE", "fmt ", 16, 1, 2, rate,
                          rate * 4, 4, 16, "data", bytes)
  local ok, err = fs.write(path, hdr)
  if not ok then return nil, err end
  for _ = 1, secs do
    ok, err = fs.append(path, chunk)
    if not ok then return nil, err end
  end
  return true
end

local function selfcheck()
  failed = false
  stop_play()
  if rec then rec:stop(); timer.sleep(300) end
  local st0 = audio.status()
  sc("hw", st0.hw and st0.codec_errors == 0,
     string.format("i2s clock=%s codec_errors=%d", st0.clock, st0.codec_errors))

  -- 1. A tone, and the route HP_DET calls for.
  local t = audio.tone(1000, 1200, { category = "alert", volume = 25 })
  timer.sleep(400)
  local st = audio.status()
  local expect = st.hp_det == 1 and "headphones" or "speaker"
  sc("tone_route", st.tx and st.route == expect,
     string.format("hp_det=%d route=%s tx=%s", st.hp_det, st.route, tostring(st.tx)))
  if st.hp_det == 1 then
    sc("headphones_path", st.speaker == false, "speaker amp off while headphones are in: " .. tostring(not st.speaker))
    sc("speaker_path", nil, "headphones are plugged in; unplug them and rerun (and listen) to check the speaker")
  else
    sc("speaker_path", st.speaker == true, "speaker amp on (no headphones): " .. tostring(st.speaker))
    sc("headphones_path", nil, "no headphones plugged in")
  end
  t:wait()

  -- 2. 30 s from a file (44.1 kHz stereo, resampled), no underruns.
  -- (The simulator check shortens it: `eval <id> PLAY_S = 3`.)
  local secs = PLAY_S or 30
  local path = DIR .. "/selfcheck-44k.wav"
  local ok, err = make_wav(path, secs)
  if not ok then
    sc("play_30s", false, "can't write the test file: " .. tostring(err))
  else
    local u0 = audio.status()
    local p, perr = audio.play(path, { category = "media", volume = 25 })
    if not p then
      sc("play_30s", false, "play: " .. tostring(perr))
    else
      local dur = p:duration() or 0
      local t0 = timer.now()
      local final = p:wait()
      local el = timer.now() - t0
      local u1 = audio.status()
      local under, starved = u1.underruns - u0.underruns, u1.starved - u0.starved
      sc("play_" .. secs .. "s", final == "ended" and under == 0 and starved == 0 and el >= secs * 1000 - 1000 and el <= secs * 1000 + 2500,
         string.format("end=%s dur_ms=%d played_ms=%d underruns=%d starved=%d loop_max_us=%d", final, dur, el,
                       under, starved, u1.loop_max_us))
      p:close()
    end
    fs.remove(path)
  end

  -- 3. Capture: levels, and TX running underneath.
  local levels = {}
  local r, rerr = audio.record{ seconds = 3, on_level = function(rms) levels[#levels + 1] = rms end }
  if not r then
    sc("mic_levels", false, "record: " .. tostring(rerr))
  else
    timer.sleep(1500)
    local sm = audio.status()
    sc("tx_while_recording", sm.tx and sm.mic, string.format("tx=%s mic=%s", tostring(sm.tx), tostring(sm.mic)))
    sc("mic_claimed", media.in_use("microphone"), "microphone claimed while recording")
    r:wait()
    local sum, lo, hi = 0, 0, -200
    for i = 3, #levels do
      sum = sum + levels[i]
      lo = math.min(lo, levels[i])
      hi = math.max(hi, levels[i])
    end
    local n = math.max(1, #levels - 2)
    local avg = sum / n
    -- Unit A's ambient at 30 dB gain is -43 to -54 dBFS; a dead or digital-silent
    -- capture sits near -100, a clipped one near 0.
    sc("mic_levels", #levels >= 20 and avg > -70 and avg < -20,
       string.format("avg=%.1f min=%.1f max=%.1f dBFS over %d windows (expect ~-43..-54 in a quiet room)", avg, lo,
                     hi, #levels))
  end

  -- 4. Ducking: an alert ducks media by 12 dB, and stops ducking when it ends.
  local m = audio.tone(330, 5000, { category = "media", volume = 15 })
  timer.sleep(300)
  local _, d0 = m:state()
  local a = audio.tone(1500, 600, { category = "alert", volume = 20 })
  timer.sleep(200)
  local _, d1, g1 = m:state()
  a:wait()
  timer.sleep(150)
  local _, d2 = m:state()
  m:close()
  sc("ducking", not d0 and d1 and g1 == -12 and not d2,
     string.format("before=%s during=%s (%s dB) after=%s", tostring(d0), tostring(d1), tostring(g1), tostring(d2)))

  -- 5. Nothing left behind.
  timer.sleep(400)
  local se = audio.status()
  sc("claims_released", se.streams == 0 and not se.mic and not media.in_use("microphone"),
     string.format("streams=%d mic=%s mic_claimed=%s", se.streams, tostring(se.mic), tostring(media.in_use("microphone"))))
  sc("internal_ram", se.iram_min >= 60 * 1024,
     string.format("free=%d KB floor=%d KB (>= 60)", se.iram_free // 1024, se.iram_min // 1024))
  print(string.format("SELFCHECK %s DONE %s", ID, failed and "FAIL" or "PASS"))
end

-- ---- window ----

local win = ui.window{
  title = "Recorder",
  ui.split{ ratio = 0.4,
    ui.list{ items = s.bind.files, id = "list", focus = true, on_activate = function(w, i) toggle_play(i) end },
    ui.column{ grow = 1,
      ui.canvas{ id = "view", grow = 1, on_draw = draw },
      ui.row{
        ui.button{ "Record", key = "r", on_press = toggle_rec },
        ui.button{ "Play/Stop", key = "Space", hint = "Space", on_press = function() toggle_play() end },
        ui.button{ "Delete", key = "Del", hint = "Del", on_press = delete },
      },
      ui.text{ s.bind.status, style = "small", wrap = true },
    },
  },
}
list_w = win:find("list")
view = win:find("view")

function on_command(id)
  if id == "record" then toggle_rec()
  elseif id == "selfcheck" then selfcheck() end
end

scan()
