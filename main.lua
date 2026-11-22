-- Recorder: record from the mics, a live level meter, play takes back.
-- on_command("selfcheck") runs the audio stream's M6 self-check.
local ui    = require "tb.ui"
local audio = require "tb.audio"
local media = require "tb.media"
local fs    = require "tb.fs"
local timer = require "tb.timer"

local ID  = "com.tab5os.recorder"
local DIR = "home:/recordings"
local s = ui.state{ files = {}, meter = "", state = "Ready", status = "" }
local files = {}
local rec, player, rec_t0, peak_hold = nil, nil, 0, -100

local function meter(rms, peak)
  -- -60 .. 0 dBFS in 40 cells; the peak is a bar mark.
  local function cell(db) return math.max(0, math.min(40, math.floor((db + 60) * 40 / 60 + 0.5))) end
  local n, p = cell(rms), cell(peak)
  local t = {}
  for i = 1, 40 do t[i] = i <= n and "#" or (i == p and "|" or ".") end
  return table.concat(t) .. string.format("  %5.1f dB", rms)
end

local function scan()
  local list = fs.list(DIR)
  if not list then
    fs.mkdir(DIR)
    list = {}
  end
  files = {}
  local items = {}
  for _, e in ipairs(list) do
    if not e.dir and e.name:lower():match("%.wav$") and not e.name:match("^selfcheck") then
      files[#files + 1] = e.name
    end
  end
  table.sort(files, function(a, b) return a > b end)       -- newest first
  for i, f in ipairs(files) do
    local st = fs.stat(DIR .. "/" .. f)
    local secs = st and math.max(0, (st.size - 44) / 96000) or 0
    items[i] = string.format("%s\t%d:%02d", f:gsub("%.wav$", ""):sub(1, 40), secs // 60, math.floor(secs % 60))
  end
  s.files = items
end

local list_w

local function stop_play()
  if player then player:close() end
  player = nil
end

local function toggle_rec()
  if rec then
    rec:stop()
    return
  end
  stop_play()
  local name = "rec-" .. os.date("%Y%m%d-%H%M%S") .. ".wav"
  local r, err = audio.record{
    path = DIR .. "/" .. name, rate = 48000, channels = 1,
    on_level = function(rms, peak)
      s.meter = meter(rms, peak)
      s.state = string.format("Recording  %d s", (timer.now() - rec_t0) // 1000)
    end,
    on_event = function(what)
      rec = nil
      s.state = "Saved " .. name
      s.meter = ""
      scan()
    end,
  }
  if not r then
    s.status = err == "busy" and "The microphone is in use by another app" or ("Can't record: " .. err)
    return
  end
  rec, rec_t0 = r, timer.now()
  s.state, s.status = "Recording", ""
end

local function toggle_play(i)
  i = i or (list_w and list_w:selected())
  if player then
    stop_play()
    s.state = "Ready"
    return
  end
  if rec or not i or not files[i] then return end
  local p, err = audio.play(DIR .. "/" .. files[i], { category = "media", on_event = function(what)
    if what == "ended" or what == "stopped" or what == "error" then player = nil; s.state = "Ready" end
  end })
  if not p then s.status = "Can't play: " .. err return end
  player = p
  s.state = "Playing " .. files[i]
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
  ui.split{ ratio = 0.45,
    ui.list{ items = s.bind.files, id = "list", focus = true, on_activate = function(w, i) toggle_play(i) end },
    ui.column{
      ui.text{ s.bind.state, style = "title", wrap = true },
      ui.text{ s.bind.meter, style = "mono" },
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

function on_command(id)
  if id == "record" then toggle_rec()
  elseif id == "selfcheck" then selfcheck() end
end

scan()
