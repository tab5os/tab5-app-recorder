-- Recorder (v2.1): record from the mics with configurable sample rate, channels
-- and mic gain, segmented level meter with peak hold, 8 s scrolling waveform,
-- playback with seek, take renaming, open in Music / show in Files, and the
-- full M6 audio self-check. Wide windows list the takes in a sidebar; narrow
-- panes put the list under the meter.
local ui    = require "tb.ui"
local audio = require "tb.audio"
local media = require "tb.media"
local fs    = require "tb.fs"
local kv    = require "tb.kv"
local timer = require "tb.timer"
local apps  = require "tb.apps"

local floor, min, max, sin = math.floor, math.min, math.max, math.sin

local ID  = "com.tab5os.recorder"
local DIR = "home:/recordings"
local s = ui.state{ files = {}, status = "" }
local files, labels = {}, {}
local rec, player, rec_t0 = nil, nil, 0
local play_name, play_tick
local view, list_w, list_a, list_b, ren_row, ren_field, play_btn, ren_btn, del_btn, rec_btn
local LEVEL_MS = 50
local HIST = 160                             -- 8 s of levels
local levels = {}                            -- rms dB, oldest first
local rms_in, peak_in = -100, -100
local shown, hold, hold_t = -60, -60, 0
local pulse = 0
local last_saved
local stopping = false
local rec_file
local last_toggle = -10000
local play_bar_box
local hits = {}
local renaming_idx
local mode

local RATES = { 48000, 24000, 16000, 8000 }
local GAINS = { 18, 24, 30, 36 }
local cfg_rate = kv.get("rate", 48000)
local cfg_ch   = kv.get("channels", 1)
local cfg_gain = kv.get("gain", 30)

local function cycle_val(list, cur)
  for i, v in ipairs(list) do if v == cur then return list[i % #list + 1] end end
  return list[1]
end

local function redraw() if view then view:redraw() end end

local MON = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

-- "10:15:00" for today's takes, "28 Nov 09:00" for older ones, else the name.
local function label_of(f)
  local y, mo, d, hh, mi, ss = f:match("^rec%-(%d%d%d%d)(%d%d)(%d%d)%-(%d%d)(%d%d)(%d%d)%.wav$")
  if not y then return (f:gsub("%.wav$", "")) end
  if y .. mo .. d == os.date("%Y%m%d") then return string.format("%s:%s:%s", hh, mi, ss) end
  return string.format("%d %s %s:%s", tonumber(d), MON[tonumber(mo)] or mo, hh, mi)
end

local function update_status()
  if rec or player then return end
  s.status = #files == 0 and "Takes are saved in home:/recordings"
             or string.format("%d recording%s in home:/recordings", #files, #files == 1 and "" or "s")
end

local function show_list()
  if list_b then list_b:hide(mode ~= "compact" or (#files == 0 and not rec)) end
end

local function scan()
  local list = fs.list(DIR)
  if not list then
    fs.mkdir(DIR)
    list = {}
  end
  files, labels = {}, {}
  local items = {}
  for _, e in ipairs(list) do
    if not e.dir and e.name:lower():match("%.wav$") and not e.name:match("^selfcheck")
       and not (rec and e.name == rec_file) then
      files[#files + 1] = e.name
    end
  end
  table.sort(files, function(a, b) return a > b end)
  for i, f in ipairs(files) do
    local info = audio.info(DIR .. "/" .. f)
    local secs
    if info and info.ms then
      secs = info.ms / 1000
    else
      local st = fs.stat(DIR .. "/" .. f)
      secs = st and math.max(0, (st.size - 44) / 96000) or 0
    end
    labels[i] = label_of(f)
    items[i] = string.format("%s\t%d:%02d", labels[i], secs // 60, floor(secs % 60))
  end
  if rec then table.insert(items, 1, "Recording…\tREC") end
  s.files = items
  update_status()
  show_list()
end

-- The list row selected -> index into `files` (the "Recording…" row shifts it).
local function sel_index()
  local i = list_w and list_w:selected()
  if not i then return nil end
  if rec then i = i - 1 end
  return files[i] and i or nil
end

local function select_file(name)
  for i, f in ipairs(files) do
    if f == name then list_w:select(i + (rec and 1 or 0)); return end
  end
end

-- ---- drawing -----------------------------------------------------------------------------

local CW_SMALL = 10.2

local function mmss(ms)
  ms = floor(ms / 1000)
  return string.format("%d:%02d", ms // 60, ms % 60)
end

local function seg_col(db)
  if db >= -3 then return "err" elseif db >= -12 then return "warn" end
  return "ok"
end

local function fit(str, px)
  local n = floor(px / CW_SMALL)
  local len = utf8.len(str) or #str
  if len <= n then return str end
  if n < 2 then return "" end
  return str:sub(1, (utf8.offset(str, n) or n) - 1) .. "…"
end

local function chip(c, x, y, label, fn)
  local w = floor((utf8.len(label) or #label) * CW_SMALL + 28)
  c:rect(x, y, w, 32, "border", 1, 16)
  c:text(x + w / 2, y + 16, label, "text", "small", "cm")
  hits[#hits + 1] = { x - 4, y - 8, w + 8, 48, fn }
  return w
end

local cfg_actions = {}

-- Rate, channels and gain for the next take (tap to change; keys Q, C, G).
local function cfg_chips(c, x, y, maxw)
  local items = {
    { string.format("%d kHz", cfg_rate // 1000), cfg_actions.rate },
    { cfg_ch == 2 and "Stereo" or "Mono", cfg_actions.ch },
    { string.format("Gain %d dB", cfg_gain), cfg_actions.gain },
  }
  local cx = x
  for _, it in ipairs(items) do
    local w = floor((utf8.len(it[1]) or #it[1]) * CW_SMALL + 28)
    if cx + w > x + maxw then break end
    cx = cx + chip(c, cx, y, it[1], it[2]) + 8
  end
end

local function draw(c, w, h)
  c:clear("bg")
  hits = {}
  local x0, x1 = 12, w - 12
  local wide = w >= 560
  local roomy = w >= 700
  local tfont = wide and "big" or "title"
  local y = 10
  local cy = y + 26
  play_bar_box = nil
  local line2, line2_col = nil, "dim"
  if rec and stopping then
    c:fill_circle(x0 + 16, cy, 12, "err")
    c:text(x0 + 40, cy, "Saving…", "text", "title", "lm")
  elseif rec then
    local a = 0.55 + 0.45 * (0.5 + 0.5 * sin(pulse * 2 * math.pi))
    c:alpha(a * 0.3):fill_circle(x0 + 16, cy, 18, "err")
    c:alpha(a):fill_circle(x0 + 16, cy, 12, "err")
    c:alpha(1):text(x0 + 40, cy, "Recording", "text", "title", "lm")
    c:text(x1, cy, mmss(timer.now() - rec_t0), "text", tfont, "rm")
    line2 = string.format("%d kHz · %s · gain %d dB", cfg_rate // 1000, cfg_ch == 2 and "stereo" or "mono", cfg_gain)
  elseif player then
    c:tri(x0 + 6, cy - 13, x0 + 6, cy + 13, x0 + 28, cy, "accent")
    c:text(x0 + 40, cy, "Playing", "text", "title", "lm")
    local pos = player:position()
    c:text(x1, cy, mmss(pos), "text", tfont, "rm")
    line2 = play_name
  else
    c:fill_circle(x0 + 16, cy, 12, "surface2")
    c:text(x0 + 40, cy, "Ready", "text", "title", "lm")
    if last_saved then
      line2 = roomy and ("Saved " .. last_saved .. " · O opens it in Music · F shows it in Files")
              or ("Saved " .. last_saved .. " · O: open in Music")
      line2_col = "ok"
    else
      line2 = #files == 0 and "No recordings yet. Press R to record." or "Press R to record"
    end
  end
  if line2 then c:text(x0, y + 62, fit(line2, x1 - x0), line2_col, "small", "lm") end
  -- Row 3: playback progress, or the settings chips for the next take.
  local ry = y + 84
  local tiny = h < 220             -- an overlay corner: header and meter only
  if tiny then ry = y + 20 end
  if tiny and player then
    local pos, dur = player:position(), player:duration() or 0
    c:fill_rect(x0, y + 76, x1 - x0, 6, "surface2", 3)
    if dur > 0 then c:fill_rect(x0, y + 76, max(6, (x1 - x0) * min(1, pos / dur)), 6, "accent", 3) end
  elseif tiny then
  elseif player then
    local pos, dur = player:position(), player:duration() or 0
    local by = ry + 12
    play_bar_box = { x0, by - 16, x1 - x0, 40 }
    c:fill_rect(x0, by, x1 - x0, 8, "surface2", 4)
    if dur > 0 then c:fill_rect(x0, by, max(8, (x1 - x0) * min(1, pos / dur)), 8, "accent", 4) end
    c:text(x1, by + 22, dur > 0 and ("-" .. mmss(dur - pos)) or "", "dim", "small", "rt")
  elseif not rec then
    cfg_chips(c, x0, ry, x1 - x0)
  end
  -- level meter: 40 segments over -60..0 dBFS (lit only while recording)
  local my = ry + 64
  if my + 28 > h then return end
  local n = wide and 40 or 24
  local gap = 3
  local sw = (x1 - x0 - gap * (n - 1)) / n
  local lit = floor((shown + 60) / 60 * n + 0.5)
  local hseg = floor((hold + 60) / 60 * n + 0.5)
  for i = 1, n do
    local db = -60 + 60 * i / n
    local on = rec and i <= lit
    c:alpha(on and 1 or 0.14):fill_rect(x0 + (i - 1) * (sw + gap), my, sw, 28, seg_col(db), 2)
  end
  c:alpha(1)
  if rec and hseg >= 1 then
    c:fill_rect(x0 + (hseg - 1) * (sw + gap), my - 4, sw, 36, "text", 2)
  end
  for _, db in ipairs(my + 54 > h and {} or wide and { -60, -48, -36, -24, -12, 0 } or { -60, -40, -20, 0 }) do
    local x = x0 + (x1 - x0) * (db + 60) / 60
    c:text(x, my + 36, tostring(db), "dim", "small", db == -60 and "lt" or db == 0 and "rt" or "ct")
  end
  if rec then
    local clip = peak_in >= -1.0 and "  CLIP" or ""
    c:text(x1, my - 8, string.format("%.0f dB%s", max(-99, rms_in), clip), peak_in >= -1.0 and "err" or "dim", "small", "rb")
  end
  -- history: the last 8 s
  local hy = my + 70
  local hh = h - hy - 8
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
      c:text((x0 + x1) / 2, mid - 20, wide and "The level of the last 8 s shows here while recording"
             or "Level of the last 8 s", "dim", "small", "cm")
    end
  end
end

-- Runs only while recording, then until the meter has fallen back.
local function animate()
  if view:animating() then return end
  view:animate(function(c, dt, now)
    pulse = (pulse + dt / 1.4) % 1
    local target = rec and rms_in or -60
    if target > shown then shown = target else shown = max(target, shown - 24 * dt) end
    if rec and peak_in > hold then hold, hold_t = peak_in, now
    elseif (now - hold_t) & 0xFFFF > 1200 then hold = max(-60, hold - 30 * dt) end
    if not rec and shown <= -59.9 and hold <= -59.9 then return false end
  end)
end

local function sync_buttons()
  if play_btn then play_btn:set_text(player and "Stop" or "Play") end
  if rec_btn then rec_btn:set_text(rec and "Stop" or "Record") end
end

local function stop_play()
  if player then player:close() end
  player, play_name = nil, nil
  if play_tick then timer.cancel(play_tick); play_tick = nil end
  sync_buttons()
  update_status()
end

local function toggle_rec()
  local now = timer.now()
  if now - last_toggle < 400 then return end
  last_toggle = now
  if rec then
    if not stopping then
      stopping = true
      rec:stop()
      redraw()
    end
    return
  end
  stop_play()
  local name = "rec-" .. os.date("%Y%m%d-%H%M%S") .. ".wav"
  levels = {}
  local r, err = audio.record{
    path = DIR .. "/" .. name, rate = cfg_rate, channels = cfg_ch, gain = cfg_gain, level_ms = LEVEL_MS,
    on_level = function(rms, peak)
      rms_in, peak_in = rms, peak
      levels[#levels + 1] = rms
      if #levels > HIST then table.remove(levels, 1) end
    end,
    on_event = function(what)
      rec, stopping = nil, false
      sync_buttons()
      last_saved = label_of(name)
      scan()
      select_file(name)
      redraw()
      ui.toast("Saved. O opens it in Music, F shows it in Files", 2500)
    end,
  }
  if not r then
    s.status = err == "busy" and "The microphone is in use by another app" or ("Can't record: " .. err)
    return
  end
  rec, rec_t0, rec_file, last_saved = r, timer.now(), name, nil
  sync_buttons()
  s.status = "Recording. R stops and saves."
  scan()
  list_w:select(1)
  animate()
end

local function toggle_play(i)
  i = i or sel_index()
  if player then
    stop_play()
    redraw()
    return
  end
  if rec or not i or not files[i] then return end
  local full = DIR .. "/" .. files[i]
  local p
  local err
  p, err = audio.play(full, { category = "media", on_event = function(what)
    if p ~= player then return end
    if what == "ended" or what == "stopped" or what == "error" then
      stop_play()
      redraw()
    end
  end })
  if not p then s.status = "Can't play: " .. err return end
  player, play_name = p, labels[i]
  local info = audio.info(full)
  s.status = info and string.format("Playing %s · %.1f kHz %s", labels[i], info.rate / 1000,
                                    info.channels == 2 and "stereo" or "mono") or ("Playing " .. labels[i])
  sync_buttons()
  -- The progress bar moves 4 times a second; nothing animates while playing.
  play_tick = timer.every(250, redraw)
  redraw()
end

local function start_rename()
  local i = sel_index()
  if rec or not i then return end
  renaming_idx = i
  ren_field:set_text((files[i]:gsub("%.wav$", "")))
  ren_row:show()
  ren_field:focus()
end

local function finish_rename(_, text)
  ren_row:hide()
  list_w:focus()
  local i = renaming_idx
  renaming_idx = nil
  if not i or not files[i] or not text or text == "" then return end
  if text:find("[/\\:]") then s.status = "Names can't contain / \\ or :"; return end
  local newname = text:lower():match("%.wav$") and text or (text .. ".wav")
  if player then stop_play() end
  local ok, err = fs.rename(DIR .. "/" .. files[i], DIR .. "/" .. newname)
  scan()
  if ok then select_file(newname) end
  s.status = ok and ("Renamed to " .. newname) or ("Rename failed: " .. tostring(err))
end

local function delete()
  local i = sel_index()
  if rec or not i then return end
  if ui.confirm("Delete recording", "Delete " .. labels[i] .. " (" .. files[i] .. ")?") then
    stop_play()
    fs.remove(DIR .. "/" .. files[i])
    scan()
    redraw()
  end
end

-- Hand the selected take to another app (tb.apps.open).
local function open_with(app, verb)
  local i = sel_index()
  if rec then ui.toast("Stop the recording first", 1500); return end
  if not i then ui.toast("No recording selected", 1500); return end
  if app == "com.tab5os.music" then stop_play(); redraw() end
  local path = DIR .. "/" .. files[i]
  local ok, err = apps.open(path, app)
  -- A Files without file handlers still opens the folder.
  if not ok and app == "com.tab5os.files" and err ~= "cancelled" then ok, err = apps.open(DIR, app) end
  if not ok and err ~= "cancelled" then ui.toast("Can't " .. verb .. ": " .. tostring(err), 2500) end
end

-- ---- self-check (docs/m6-brief.md: SELFCHECK <id> <step> PASS|FAIL|SKIP <detail>) ----

local failed
local function sc(step, ok, detail)
  local r = ok == nil and "SKIP" or (ok and "PASS" or "FAIL")
  if ok == false then failed = true end
  print(string.format("SELFCHECK %s %s %s %s", ID, step, r, detail or ""))
end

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

  local lvls = {}
  local r, rerr = audio.record{ seconds = 3, on_level = function(rms) lvls[#lvls + 1] = rms end }
  if not r then
    sc("mic_levels", false, "record: " .. tostring(rerr))
  else
    timer.sleep(1500)
    local sm = audio.status()
    sc("tx_while_recording", sm.tx and sm.mic, string.format("tx=%s mic=%s", tostring(sm.tx), tostring(sm.mic)))
    sc("mic_claimed", media.in_use("microphone"), "microphone claimed while recording")
    r:wait()
    local sum, lo, hi = 0, 0, -200
    for i = 3, #lvls do
      sum = sum + lvls[i]
      lo = math.min(lo, lvls[i])
      hi = math.max(hi, lvls[i])
    end
    local n = math.max(1, #lvls - 2)
    local avg = sum / n
    sc("mic_levels", #lvls >= 20 and avg > -70 and avg < -20,
       string.format("avg=%.1f min=%.1f max=%.1f dBFS over %d windows (expect ~-43..-54 in a quiet room)", avg, lo,
                     hi, #lvls))
  end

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

  timer.sleep(400)
  local se = audio.status()
  sc("claims_released", se.streams == 0 and not se.mic and not media.in_use("microphone"),
     string.format("streams=%d mic=%s mic_claimed=%s", se.streams, tostring(se.mic), tostring(media.in_use("microphone"))))
  sc("internal_ram", se.iram_min >= 60 * 1024,
     string.format("free=%d KB floor=%d KB (>= 60)", se.iram_free // 1024, se.iram_min // 1024))
  print(string.format("SELFCHECK %s DONE %s", ID, failed and "FAIL" or "PASS"))
end

-- ---- window ----

local function on_press(_, x, y)
  local b = play_bar_box
  if b and player then
    local dur = player:duration() or 0
    if dur > 0 and x >= b[1] and x <= b[1] + b[3] and y >= b[2] and y <= b[2] + b[4] then
      player:seek(floor(dur * max(0, min(1, (x - b[1]) / b[3]))))
      redraw()
      return
    end
  end
  for _, hb in ipairs(hits) do
    if x >= hb[1] and x <= hb[1] + hb[3] and y >= hb[2] and y <= hb[2] + hb[4] then hb[5](); return end
  end
end

cfg_actions.rate = function()
  cfg_rate = cycle_val(RATES, cfg_rate); kv.set("rate", cfg_rate); redraw()
end
cfg_actions.ch = function()
  cfg_ch = cfg_ch == 1 and 2 or 1; kv.set("channels", cfg_ch); redraw()
end
cfg_actions.gain = function()
  cfg_gain = cycle_val(GAINS, cfg_gain); kv.set("gain", cfg_gain); redraw()
end

-- Wide (>= 900 px): takes in a sidebar. Compact (a split pane): the meter on
-- top, the buttons, then the takes below. Mini (an overlay corner): the
-- status, the meter and the buttons.
local function layout(win, w, h)
  ren_btn:hide(w < 900)           -- N still renames
  del_btn:hide(w < 520)           -- Del still deletes
  local m = w >= 900 and "wide" or h >= 400 and "compact" or "mini"
  if m == mode then return end
  local sel = list_w and list_w:selected()
  mode = m
  win:find("split").left:hide(m ~= "wide")
  list_w = m == "wide" and list_a or list_b
  win:find("status"):hide(m == "mini")
  show_list()
  if sel then list_w:select(sel) end
  if m ~= "mini" then list_w:focus() end
  redraw()
end

local win = ui.window{
  title = "Recorder",
  on_resize = layout,
  ui.split{ id = "split", ratio = 0.32,
    ui.list{ items = s.bind.files, id = "list", focus = true, on_activate = function(w, i)
      if rec then i = i - 1 end
      toggle_play(i)
    end },
    ui.column{ grow = 1,
      ui.canvas{ id = "view", grow = 1, on_draw = draw, on_press = on_press },
      ui.row{ id = "renrow", hidden = true,
        ui.text{ "Rename to" },
        ui.field{ id = "renf", grow = 1, on_submit = finish_rename },
      },
      ui.row{
        ui.button{ id = "recbtn", "Record", key = "r", on_press = toggle_rec },
        ui.button{ id = "playbtn", "Play", key = "Space", hint = "Space", on_press = function() toggle_play() end },
        ui.button{ id = "renbtn", "Rename", key = "n", on_press = start_rename },
        ui.button{ id = "delbtn", "Delete", key = "Del", hint = "Del", on_press = delete },
      },
      ui.list{ items = s.bind.files, id = "list2", grow = 1, hidden = true, on_activate = function(w, i)
        if rec then i = i - 1 end
        toggle_play(i)
      end },
      ui.text{ id = "status", s.bind.status, style = "small" },
    },
  },
}
list_a, list_b = win:find("list"), win:find("list2")
list_w = list_a
view = win:find("view")
ren_row = win:find("renrow")
ren_field = win:find("renf")
play_btn = win:find("playbtn")
rec_btn = win:find("recbtn")
ren_btn = win:find("renbtn")
del_btn = win:find("delbtn")

win:command{ id = "open_music", title = "Open in Music", keys = "o", fn = function()
  open_with("com.tab5os.music", "open it in Music")
end }
win:command{ id = "show_files", title = "Show in Files", keys = "f", fn = function()
  open_with("com.tab5os.files", "show it in Files")
end }
win:command{ id = "rate", title = "Sample rate: 48 / 24 / 16 / 8 kHz", keys = "q", fn = cfg_actions.rate }
win:command{ id = "channels", title = "Mono / stereo", keys = "c", fn = cfg_actions.ch }
win:command{ id = "gain", title = "Mic gain: 18 / 24 / 30 / 36 dB", keys = "g", fn = cfg_actions.gain }
win:command{ id = "seek_back", title = "Seek back 5 s", keys = "Left", hidden = true, fn = function()
  if player then player:seek(max(0, player:position() - 5000)); redraw() end
end }
win:command{ id = "seek_fwd", title = "Seek forward 5 s", keys = "Right", hidden = true, fn = function()
  if player then player:seek(player:position() + 5000); redraw() end
end }
win:command{ id = "esc", title = "Cancel rename", keys = "Esc", hidden = true, fn = function()
  if renaming_idx then renaming_idx = nil; ren_row:hide(); list_w:focus() end
end }

function on_command(id)
  if id == "record" then toggle_rec()
  elseif id == "selfcheck" then selfcheck() end
end

function on_suspend()
  -- Nothing animates off screen; the playback ticker can wait too.
  if play_tick then timer.cancel(play_tick); play_tick = nil end
end

function on_resume()
  if player and not play_tick then play_tick = timer.every(250, redraw) end
  redraw()
end

timer.after(0, scan)          -- the window first, then the list
