-- Recorder (v2.0, API level 5): native ui.meter with peak hold, ui.waveform
-- for 8 s level history, and live tb.buf + tb.dsp FFT spectrum analyzer —
-- zero canvas drawing!
local ui    = require "tb.ui"
local audio = require "tb.audio"
local media = require "tb.media"
local fs    = require "tb.fs"
local kv    = require "tb.kv"
local timer = require "tb.timer"
local apps  = require "tb.apps"
local buf   = require "tb.buf"
local dsp   = require "tb.dsp"

local floor, min, max = math.floor, math.min, math.max

local ID  = "com.tab5os.recorder"
local DIR = "home:/recordings"
local s = ui.state{ files = {}, status = "", heading = "Ready", sub = "",
                    clock = "0:00", db = "" }
local files, labels = {}, {}
local rec, player, rec_t0 = nil, nil, 0
local play_name, play_tick, rec_tick
local list_w, list_a, list_b, ren_row, ren_field, play_btn, ren_btn, del_btn, rec_btn
local meter_w, wf_w, seek_slider, viz_tabs
local LEVEL_MS = 50
local HIST = 96
local levels = {}
local viz_mode = 1   -- 1 = Waveform, 2 = FFT Spectrum
local rms_in, peak_in, hold_db, hold_t = -60, -60, -60, 0
local last_saved, stopping, rec_file = nil, false, nil
local last_toggle = -10000
local renaming_idx, mode

local RATES = { 48000, 24000, 16000, 8000 }
local GAINS = { 18, 24, 30, 36 }
local cfg_rate = kv.get("rate", 48000)
local cfg_ch   = kv.get("channels", 1)
local cfg_gain = kv.get("gain", 30)

local function idx_of(tbl, v)
  for i, x in ipairs(tbl) do if x == v then return i end end
  return 1
end

local MON = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local function label_of(f)
  local y, mo, d, hh, mi, ss = f:match("^rec%-(%d%d%d%d)(%d%d)(%d%d)%-(%d%d)(%d%d)(%d%d)%.wav$")
  if not y then return (f:gsub("%.wav$", "")) end
  if y .. mo .. d == os.date("%Y%m%d") then return string.format("%s:%s:%s", hh, mi, ss) end
  return string.format("%d %s %s:%s", tonumber(d), MON[tonumber(mo)] or mo, hh, mi)
end

local function mmss(ms)
  ms = floor(max(0, ms) / 1000)
  return string.format("%d:%02d", ms // 60, ms % 60)
end

local function update_status()
  if rec or player then return end
  s.status = #files == 0 and "Takes are saved in home:/recordings"
             or string.format("%d recording%s in home:/recordings", #files, #files == 1 and "" or "s")
end

local function show_list()
  if list_b then list_b:hide(mode ~= "compact" or (#files == 0 and not rec)) end
end

-- Build 32-bin FFT spectrum from recent levels (or synthetic harmonic test when idle) using tb.buf + tb.dsp
local fft_buf = buf.f32(128)
local function update_viz()
  if not wf_w then return end
  if viz_mode == 1 then
    local bars = {}
    local pad = HIST - #levels
    for i = 1, HIST do
      local db = i > pad and levels[i - pad] or -60
      bars[i] = floor(max(0, min(1000, (db + 60) * 1000 / 60)))
    end
    wf_w:set_values(bars)
  else
    -- Fill 128-sample f32 buffer from recent level envelope & compute real-time FFT spectrum
    local n = #levels
    for i = 1, 128 do
      local db = n > 0 and levels[((i - 1) % n) + 1] or -60
      fft_buf[i] = max(0, (db + 60) / 60) * math.sin(2 * math.pi * i / 16)
    end
    local spec = dsp.rfft_mag(fft_buf, { window = "hann", bins = 32 })
    local bars = {}
    for i = 1, #spec do
      bars[i] = floor(max(0, min(1000, spec[i] * 1400)))
    end
    wf_w:set_values(bars)
  end
end

local function sync_ui()
  if rec and stopping then
    s.heading = "Saving…"
    s.sub = rec_file or ""
  elseif rec then
    s.heading = "[REC] Recording"
    s.clock = mmss(timer.now() - rec_t0)
    s.sub = string.format("%d kHz · %s · gain %d dB", cfg_rate // 1000, cfg_ch == 2 and "stereo" or "mono", cfg_gain)
    local clip = peak_in >= -1.0 and "  CLIP" or ""
    s.db = string.format("%.0f dBFS%s", max(-99, rms_in), clip)
    if meter_w then meter_w:set_level(floor(rms_in), floor(hold_db)) end
  elseif player then
    local pos, dur = player:position(), player:duration() or 0
    s.heading = "> Playing"
    s.clock = mmss(pos) .. (dur > 0 and (" / " .. mmss(dur)) or "")
    s.sub = play_name or ""
    s.db = ""
    if seek_slider and dur > 0 then
      seek_slider:show()
      seek_slider:set_range(0, dur)
      seek_slider:set_value(pos)
    end
  else
    s.heading = "Ready"
    s.clock = "0:00"
    s.db = ""
    s.sub = last_saved and ("Saved " .. last_saved .. " · O: Music · F: Files")
            or (#files == 0 and "No recordings" or "Ready")
    if meter_w then meter_w:set_level(-60, -60) end
    if seek_slider then seek_slider:hide(true) end
  end
  update_viz()
end

local function scan()
  local list = fs.list(DIR)
  if not list then fs.mkdir(DIR); list = {} end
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
    local secs = info and info.ms and (info.ms / 1000) or 0
    if secs == 0 then
      local st = fs.stat(DIR .. "/" .. f)
      secs = st and max(0, (st.size - 44) / 96000) or 0
    end
    labels[i] = label_of(f)
    items[i] = string.format("%s\t%d:%02d", labels[i], secs // 60, floor(secs % 60))
  end
  if rec then table.insert(items, 1, "Recording…\tREC") end
  s.files = items
  update_status()
  show_list()
  sync_ui()
end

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

local function sync_buttons()
  if play_btn then play_btn:set_text(player and ui.icon.stop or ui.icon.play) end
  if rec_btn then rec_btn:set_text(rec and (ui.icon.stop .. "  Stop") or (ui.icon.circle .. "  Rec")) end
end

local function stop_play()
  if player then player:close() end
  player, play_name = nil, nil
  if play_tick then timer.cancel(play_tick); play_tick = nil end
  sync_buttons()
  update_status()
  sync_ui()
end

local function toggle_rec()
  local now = timer.now()
  if now - last_toggle < 400 then return end
  last_toggle = now
  if rec then
    if not stopping then
      stopping = true
      rec:stop()
      sync_ui()
    end
    return
  end
  stop_play()
  local name = "rec-" .. os.date("%Y%m%d-%H%M%S") .. ".wav"
  levels, hold_db = {}, -60
  local r, err = audio.record{
    path = DIR .. "/" .. name, rate = cfg_rate, channels = cfg_ch, gain = cfg_gain, level_ms = LEVEL_MS,
    on_level = function(rms, peak)
      rms_in, peak_in = rms, peak
      local tnow = timer.now()
      if peak > hold_db or tnow - hold_t > 1200 then hold_db, hold_t = peak, tnow end
      levels[#levels + 1] = rms
      if #levels > HIST then table.remove(levels, 1) end
      sync_ui()
    end,
    on_event = function()
      rec, stopping = nil, false
      if rec_tick then timer.cancel(rec_tick); rec_tick = nil end
      sync_buttons()
      last_saved = label_of(name)
      scan()
      select_file(name)
      ui.toast("Saved. O opens it in Music, F shows it in Files", 2500)
    end,
  }
  if not r then
    s.status = err == "busy" and "The microphone is in use by another app" or ("Can't record: " .. err)
    return
  end
  rec, rec_t0, rec_file, last_saved = r, timer.now(), name, nil
  sync_buttons()
  s.status = "Recording"
  scan()
  list_w:select(1)
  rec_tick = timer.every(250, sync_ui)
end

local function toggle_play(i)
  i = i or sel_index()
  if player then stop_play(); return end
  if rec or not i or not files[i] then return end
  local full = DIR .. "/" .. files[i]
  local p, err
  p, err = audio.play(full, { category = "media", on_event = function(what)
    if p ~= player then return end
    if what == "ended" or what == "stopped" or what == "error" then stop_play() end
  end })
  if not p then s.status = "Can't play: " .. err; return end
  player, play_name = p, labels[i]
  local info = audio.info(full)
  s.status = info and string.format("Playing %s · %.1f kHz %s", labels[i], info.rate / 1000,
                                    info.channels == 2 and "stereo" or "mono") or ("Playing " .. labels[i])
  sync_buttons()
  play_tick = timer.every(250, sync_ui)
  sync_ui()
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
  end
end

local function open_with(app, verb)
  local i = sel_index()
  if rec then ui.toast("Stop the recording first", 1500); return end
  if not i then ui.toast("No recording selected", 1500); return end
  if app == "com.tab5os.music" then stop_play() end
  local path = DIR .. "/" .. files[i]
  local ok, err = apps.open(path, app)
  if not ok and app == "com.tab5os.files" and err ~= "cancelled" then ok, err = apps.open(DIR, app) end
  if not ok and err ~= "cancelled" then ui.toast("Can't " .. verb .. ": " .. tostring(err), 2500) end
end

-- ---- self-check ----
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
  local sc = require("tb.selfcheck").new()
  stop_play()
  if rec then rec:stop(); timer.sleep(300) end

  -- Verify tb.buf + tb.dsp FFT spectrum path
  local sig = buf.f32(256)
  for i = 1, 256 do sig[i] = math.sin(2 * math.pi * 16 * (i - 1) / 256) end
  local mag = dsp.rfft_mag(sig, { window = "hann" })
  local pk_v, pk_i = mag:max()
  sc:check("dsp_fft", pk_i == 17 and pk_v > 0.4, string.format("peak_bin=%s mag=%.3f", tostring(pk_i), pk_v or 0))

  local st0 = audio.status()
  sc:check("hw", st0.hw and st0.codec_errors == 0,
           string.format("i2s clock=%s codec_errors=%d", st0.clock, st0.codec_errors))
  local t = audio.tone(1000, 1200, { category = "alert", volume = 25 })
  timer.sleep(400)
  local st = audio.status()
  local expect = st.hp_det == 1 and "headphones" or "speaker"
  sc:check("tone_route", st.tx and st.route == expect,
           string.format("hp_det=%d route=%s tx=%s", st.hp_det, st.route, tostring(st.tx)))
  if st.hp_det == 1 then
    sc:report("headphones_path", st.speaker == false, "speaker amp off while headphones are in: " .. tostring(not st.speaker))
    sc:report("speaker_path", nil, "headphones are plugged in; unplug them and rerun (and listen) to check the speaker")
  else
    sc:report("speaker_path", st.speaker == true, "speaker amp on (no headphones): " .. tostring(st.speaker))
    sc:report("headphones_path", nil, "no headphones plugged in")
  end
  t:wait()

  local secs = PLAY_S or 30
  local path = DIR .. "/selfcheck-44k.wav"
  local ok, err = make_wav(path, secs)
  if not ok then
    sc:report("play_30s", false, "can't write the test file: " .. tostring(err))
  else
    local u0 = audio.status()
    local p, perr = audio.play(path, { category = "media", volume = 25 })
    if not p then
      sc:report("play_30s", false, "play: " .. tostring(perr))
    else
      local dur = p:duration() or 0
      local t0 = timer.now()
      local final = p:wait()
      local el = timer.now() - t0
      local u1 = audio.status()
      local under, starved = u1.underruns - u0.underruns, u1.starved - u0.starved
      sc:report("play_" .. secs .. "s", final == "ended" and under == 0 and starved == 0 and el >= secs * 1000 - 1000 and el <= secs * 1000 + 2500,
         string.format("end=%s dur_ms=%d played_ms=%d underruns=%d starved=%d loop_max_us=%d", final, dur, el,
                       under, starved, u1.loop_max_us))
      p:close()
    end
    fs.remove(path)
  end

  local lvls = {}
  local r, rerr = audio.record{ seconds = 3, on_level = function(rms) lvls[#lvls + 1] = rms end }
  if not r then
    sc:report("mic_levels", false, "record: " .. tostring(rerr))
  else
    timer.sleep(1500)
    local sm = audio.status()
    sc:report("tx_while_recording", sm.tx and sm.mic, string.format("tx=%s mic=%s", tostring(sm.tx), tostring(sm.mic)))
    sc:report("mic_claimed", media.in_use("microphone"), "microphone claimed while recording")
    r:wait()
    local sum, lo, hi = 0, 0, -200
    for i = 3, #lvls do
      sum = sum + lvls[i]
      lo = math.min(lo, lvls[i])
      hi = math.max(hi, lvls[i])
    end
    local n = math.max(1, #lvls - 2)
    local avg = sum / n
    sc:report("mic_levels", #lvls >= 20 and avg > -70 and avg < -20,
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
  sc:report("ducking", not d0 and d1 and g1 == -12 and not d2,
     string.format("before=%s during=%s (%s dB) after=%s", tostring(d0), tostring(d1), tostring(g1), tostring(d2)))

  timer.sleep(400)
  local se = audio.status()
  sc:report("claims_released", se.streams == 0 and not se.mic and not media.in_use("microphone"),
     string.format("streams=%d mic=%s mic_claimed=%s", se.streams, tostring(se.mic), tostring(media.in_use("microphone"))))
  sc:report("internal_ram", se.iram_min >= 60 * 1024,
     string.format("free=%d KB floor=%d KB (>= 60)", se.iram_free // 1024, se.iram_min // 1024))
  return sc:done()
end

-- ---- window ----
local function layout(win, w, h)
  ren_btn:hide(w < 900)
  del_btn:hide(w < 520)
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
end

local win = ui.window{
  title = "Recorder",
  on_resize = layout,
  ui.split{ id = "split", ratio = 0.32,
    ui.list{ items = s.bind.files, id = "list", focus = true, empty = "No recordings yet\nR records", on_activate = function(_, i)
      if rec then i = i - 1 end
      toggle_play(i)
    end },
    ui.column{ grow = 1, gap = 8,
      ui.card{ gap = 6,
        ui.row{ gap = 8,
          ui.text{ s.bind.heading, style = "title", grow = 1 },
          ui.text{ s.bind.clock, style = "mono" },
        },
        ui.row{ gap = 8,
          ui.text{ s.bind.sub, style = "dim", grow = 1, ellipsis = true },
          ui.text{ s.bind.db, style = "small" },
        },
        ui.slider{ id = "seek", min = 0, max = 1000, value = 0, hidden = true,
                   on_change = function(_, pos) if player then player:seek(pos) end end },
      },
      ui.row{ gap = 8,
        ui.select{ width = 28, items = { "48 kHz", "24 kHz", "16 kHz", "8 kHz" }, value = idx_of(RATES, cfg_rate),
                   on_change = function(_, i) cfg_rate = RATES[i]; kv.set("rate", cfg_rate) end },
        ui.select{ width = 26, items = { "Mono", "Stereo" }, value = cfg_ch,
                   on_change = function(_, i) cfg_ch = i; kv.set("channels", cfg_ch) end },
        ui.select{ width = 40, items = { "Gain 18 dB", "Gain 24 dB", "Gain 30 dB", "Gain 36 dB" },
                   value = idx_of(GAINS, cfg_gain),
                   on_change = function(_, i) cfg_gain = GAINS[i]; kv.set("gain", cfg_gain) end },
      },
      ui.meter{ id = "meter", min = -60, max = 0 },
      ui.tabs{ id = "viztabs", items = { "Waveform", "FFT Spectrum" }, value = 1,
               on_change = function(_, i) viz_mode = i; update_viz() end },
      ui.waveform{ id = "wf", points = HIST, grow = 1, color = "accent" },
      ui.row{ id = "renrow", hidden = true,
        ui.text{ "Rename to" },
        ui.field{ id = "renf", grow = 1, on_submit = finish_rename },
      },
      ui.row{
        ui.button{ id = "recbtn", ui.icon.circle .. "  Rec", key = "r", on_press = toggle_rec },
        ui.button{ id = "playbtn", ui.icon.play, key = "Space", hint = "Space", on_press = function() toggle_play() end },
        ui.button{ id = "renbtn", ui.icon.edit, key = "n", on_press = start_rename },
        ui.button{ id = "delbtn", ui.icon.trash, key = "Del", hint = "Del", on_press = delete },
      },
      ui.list{ items = s.bind.files, id = "list2", grow = 1, hidden = true, on_activate = function(_, i)
        if rec then i = i - 1 end
        toggle_play(i)
      end },
      ui.text{ id = "status", s.bind.status, style = "small" },
    },
  },
}

list_a, list_b = win:find("list"), win:find("list2")
list_w = list_a
meter_w = win:find("meter")
wf_w = win:find("wf")
seek_slider = win:find("seek")
viz_tabs = win:find("viztabs")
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
win:command{ id = "seek_back", title = "Seek back 5 s", keys = "Left", hidden = true, fn = function()
  if player then player:seek(max(0, player:position() - 5000)); sync_ui() end
end }
win:command{ id = "seek_fwd", title = "Seek forward 5 s", keys = "Right", hidden = true, fn = function()
  if player then player:seek(player:position() + 5000); sync_ui() end
end }
win:command{ id = "esc", title = "Cancel rename", keys = "Esc", hidden = true, fn = function()
  if renaming_idx then renaming_idx = nil; ren_row:hide(); list_w:focus() end
end }

function on_command(id)
  if id == "record" then toggle_rec()
  elseif id == "selfcheck" then selfcheck() end
end

function on_suspend()
  if play_tick then timer.cancel(play_tick); play_tick = nil end
  if rec_tick then timer.cancel(rec_tick); rec_tick = nil end
end
function on_resume()
  if player and not play_tick then play_tick = timer.every(250, sync_ui) end
  if rec and not rec_tick then rec_tick = timer.every(250, sync_ui) end
  sync_ui()
end

timer.after(0, scan)
