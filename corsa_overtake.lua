--[[
  CORSA OVERTAKE  v2.3
  Overtake scoring for AssettoServer traffic servers (CSP online script).

  Load it from the server's csp_extra_options.ini:
    [SCRIPT_1]
    SCRIPT = "https://raw.githubusercontent.com/<you>/<repo>/main/corsa_overtake.lua"

  Needs: AssettoServer with EnableClientMessages: true (for the live leaderboard),
         Custom Shaders Patch on every rig.

  Based on ideas from the overtake mode by x4fab (MIT licence).
]]

---------------------------------------------------------------------------
-- SETTINGS (change these to tune the game)
---------------------------------------------------------------------------
local CFG = {
  MIN_SPEED          = 80,    -- km/h needed to score; a run starts when you pass it
  BANK_DELAY         = 3,     -- seconds under MIN_SPEED before the run ends and is saved
  CRASH_BANKS_SCORE  = true,  -- true = a crash still saves the highest score the run reached (shoulder resets never save)
  LIVES              = 2,     -- hits allowed per run: every hit but the last costs a share of the score
  HIT_LOSS           = 0.5,   -- share of the run score lost on a non-final hit (0.5 = 50%)
  HIT_COOLDOWN       = 1.5,   -- seconds after a hit before another one counts (one impact = one hit)
  HIT_CLEAR_TIME     = 0.4,   -- seconds of no contact before a new hit can count (one long scrape = one hit)
  BASE_POINTS        = 100,   -- points for one plain overtake at combo 1x
  -- How close you were when side by side (metres, centre of your car to centre of theirs, sideways).
  -- A car is ~1.85 m wide and a lane ~3.5 m, so a car in the next lane sits ~3.5 m away.
  NEAR_MISS_LAT      = 2.3,   -- <= this: NEAR MISS   (~0.4 m gap)      x3 points, combo +3
  CLOSE_LAT          = 3.0,   -- <= this: CLOSE PASS  (~1.1 m gap)      x1.75 points, combo +2
  NORMAL_LAT         = 4.2,   -- <= this: OVERTAKE    (next lane)       x1 points, combo +1
  FAR_LAT            = 6.0,   -- <= this: FAR PASS    (lane and a half) x0.25 points, no combo
                              -- >  this: not counted at all
  FAR_MULT           = 0.25,
  COMBO_TIME         = 5,     -- seconds the combo lasts without a new pass
  COMBO_DROP_STEP    = 0.5,   -- seconds between combo drops once the timer runs out
  SPLIT_WINDOW       = 1.0,   -- seconds: two passes on opposite sides = SPLIT
  DETECT_RADIUS      = 12,    -- metres around you where cars are tracked
  MILESTONES         = { 50000, 100000, 250000, 500000, 1000000, 2500000, 5000000, 10000000 },
  CHAT_ON_BANK_MIN   = 20000, -- post banked runs at or above this to the chat (0 = off)
  SCORETRACKER       = false, -- true = also send runs to ScoreTrackerPlugin (server plugin)
  -- Raw GitHub link to corsa_wordmark.png (upload it next to this script). Empty = text logo.
  LOGO_URL           = 'https://raw.githubusercontent.com/freered9855-sudo/corsa_overtake/refs/heads/main/corsa_wordmark.png',
  -- SHOULDER RULE: needs the lane map (corsa_lanes.txt) on GitHub. Empty = shoulder rule off.
  LANES_URL          = 'https://raw.githubusercontent.com/freered9855-sudo/corsa_overtake/refs/heads/main/corsa_lanes.txt',
  SHOULDER_DIST      = 2.5,   -- metres from the nearest traffic lane centre that counts as shoulder
  SHOULDER_TIME      = 3,     -- seconds allowed on the shoulder before the run resets
  OFFROAD_DIST       = 7,     -- further than this from any lane (ramps, parking areas): rule ignored
  -- SCORE TO BEAT: the server record is shared between every rig and kept between visits.
  -- To wipe it for everyone (new month, new season), raise this number by 1 and re-upload.
  RECORD_SEASON      = 1,
}

---------------------------------------------------------------------------
-- COLOURS (Corsa brand)
---------------------------------------------------------------------------
local function hex(h, a)
  h = h:gsub('#', '')
  return rgbm(tonumber(h:sub(1, 2), 16) / 255, tonumber(h:sub(3, 4), 16) / 255, tonumber(h:sub(5, 6), 16) / 255, a or 1)
end
local C = {
  yellow = hex('#FADE0C'),
  black  = hex('#0B0B0C'),
  panel  = hex('#0B0B0C', 0.82),
  panel2 = hex('#18181B', 0.90),
  white  = hex('#F4F4F1'),
  grey   = hex('#9C9CA3'),
  dark   = hex('#26262B'),
  green  = hex('#3DDC84'),
  red    = hex('#FF4D4D'),
  blue   = hex('#6E95FF'),
  orange = hex('#FF9F1C'),
  pink   = hex('#FF4FD8'),
}
local function withA(c, a) return rgbm(c.r, c.g, c.b, (c.mult or 1) * a) end

---------------------------------------------------------------------------
-- SMALL HELPERS (kept local so the script relies on very little of the API)
---------------------------------------------------------------------------
local function clamp(x, a, b) if x < a then return a elseif x > b then return b end return x end
local function sat(x) return clamp(x, 0, 1) end
local function lerp(a, b, t) return a + (b - a) * t end
local function approach(cur, target, speed, dt) return lerp(cur, target, sat(dt * speed)) end
local function easeOutBack(t) local c1, c3 = 1.70158, 2.70158; return 1 + c3 * (t - 1) ^ 3 + c1 * (t - 1) ^ 2 end

local function fmt(n)
  n = math.floor(n + 0.5)
  local s = tostring(math.abs(n))
  local out = s:reverse():gsub('(%d%d%d)', '%1,'):reverse()
  if out:sub(1, 1) == ',' then out = out:sub(2) end
  return (n < 0 and '-' or '') .. out
end

-- cut a name to n characters without breaking UTF-8 (Arabic names etc.)
local function utf8Cut(str, n)
  local count, i = 0, 1
  while i <= #str do
    count = count + 1
    if count > n then return str:sub(1, i - 1) .. '…' end
    local c = str:byte(i)
    i = i + (c >= 240 and 4 or c >= 224 and 3 or c >= 192 and 2 or 1)
  end
  return str
end

local function dist3(a, b)
  local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end
local function dot3(a, b) return a.x * b.x + a.y * b.y + a.z * b.z end

-- combo colour ramp: white -> yellow -> orange -> red -> pink
local function comboColor(m)
  local stops = { { 1, C.white }, { 5, C.yellow }, { 12, C.orange }, { 25, C.red }, { 45, C.pink } }
  if m <= stops[1][1] then return stops[1][2] end
  for i = 2, #stops do
    if m <= stops[i][1] then
      local a, b = stops[i - 1], stops[i]
      local t = (m - a[1]) / (b[1] - a[1])
      return rgbm(lerp(a[2].r, b[2].r, t), lerp(a[2].g, b[2].g, t), lerp(a[2].b, b[2].b, t), 1)
    end
  end
  return stops[#stops][2]
end

---------------------------------------------------------------------------
-- SAVED SETTINGS (stored on each rig)
---------------------------------------------------------------------------
local stored = ac.storage {
  scoreX = -1, scoreY = -1,   -- -1 = default position
  boardX = -1, boardY = -1,
  scale = 1,
  showHud = true,
  showBoard = true,
  allTimeBest = 0,
  debugLanes = false,
  scoreScale = 1,      -- 10 once old personal bests have been converted to the x10 scoring
  dayKey = '',         -- date|driver name of the saved best below
  dayBest = 0,         -- best banked run today for that driver on this rig (survives rejoining)
  showRecord = true,
  recX = -1, recY = -1,
  recSeason = 0, recScore = 0, recName = '', recCar = '',   -- the server record (score to beat)
}
if (tonumber(stored.scoreScale) or 1) < 10 then
  stored.allTimeBest = math.floor((tonumber(stored.allTimeBest) or 0) * 10)
  stored.scoreScale = 10
end

---------------------------------------------------------------------------
-- RUN STATE
---------------------------------------------------------------------------
local run = {
  active = false,
  score = 0,
  combo = 1,
  comboTimer = 0,
  dropTimer = 0,
  slowTimer = 0,
  passes = 0,
  startedAt = 0,
  lastPassTime = -10,
  lastPassSide = 0,
  milestoneIndex = 1,
  peakCombo = 1,
  lives = 2,
  lastHit = -10,
}
local function todayKey()
  local ok, d = pcall(os.date, '%Y-%m-%d')
  return (ok and d or 'today') .. '|' .. tostring(ac.getDriverName(0) or '')
end
local sessionBest = 0
if stored.dayKey == todayKey() then sessionBest = tonumber(stored.dayBest) or 0 end
local bestAlerted = false
local displayScore = 0
local clock = 0
local carsState = {}
local status = { text = '', color = C.grey, t = 0 }      -- line under the score
local popups = {}                                        -- "+340 CLOSE PASS"
local particles = {}
local milestone = nil                                    -- big centre banner
local scorePulse = 0
local comboPulse = 0
local crashFlash = 0
-- animation state (all driven from drawUI)
local fx = {
  intro = 99,        -- seconds since the run started (panel wipe + ring draw-on)
  shake = 0,         -- crash shake 0..1
  stamp = nil,       -- { text, color, age } big slanted stamp over the panel
  streaks = {},      -- light streaks across the panel on near misses
  echoes = {},       -- ring echoes when the combo reaches a new tier
  pbPulse = 0,
  sweep = 99,        -- gauge start-up sweep timer
}
local COMBO_TIERS = { 5, 10, 20, 30, 50, 75, 100 }

local function setStatus(text, color, seconds)
  status.text, status.color, status.t = text, color or C.grey, seconds or 3
end

local function addPopup(points, label, color, big, negative)
  table.insert(popups, 1, { points = points, label = label, color = color or C.white, age = 0, big = big, neg = negative })
  while #popups > 5 do table.remove(popups) end
end

local function burst(count, color)
  for _ = 1, count do
    local a = math.random() * math.pi * 2
    local s = 60 + math.random() * 160
    table.insert(particles, { x = 0, y = 0, vx = math.cos(a) * s, vy = math.sin(a) * s - 60, life = 0.5 + math.random() * 0.5, max = 1, color = color })
  end
  while #particles > 160 do table.remove(particles, 1) end
end

---------------------------------------------------------------------------
-- LEADERBOARD (shared live between everyone on the server)
---------------------------------------------------------------------------
local board = {}          -- [carIndex] = { best, current, combo, live, seen }
local lastSent = { best = -1, current = -1, live = -1, t = -10 }

local scoreEvent = ac.OnlineEvent({
  ac.StructItem.key('corsaOvertake_v3'),
  best = ac.StructItem.int32(),
  current = ac.StructItem.int32(),
  combo = ac.StructItem.float(),
  live = ac.StructItem.byte(),
}, function(sender, data)
  if sender == nil or sender.index == 0 then return end
  board[sender.index] = {
    best = tonumber(data.best) or 0,
    current = tonumber(data.current) or 0,
    combo = tonumber(data.combo) or 1,
    live = (tonumber(data.live) or 0) == 1,
    seen = clock,
  }
end)

local function sendScore(force)
  local cur = run.active and math.floor(run.score) or 0
  local live = run.active and 1 or 0
  if not force then
    if clock - lastSent.t < 1 then return end
    -- resend every 10 s even when nothing changed, so players who join later still see everyone
    if lastSent.best == sessionBest and lastSent.current == cur and lastSent.live == live and clock - lastSent.t < 10 then return end
  end
  lastSent.best, lastSent.current, lastSent.live, lastSent.t = sessionBest, cur, live, clock
  scoreEvent({ best = sessionBest, current = cur, combo = run.combo, live = live }, true)
end

-- optional: ScoreTrackerPlugin format (server-side saved leaderboard)
local trackerEvent = nil
if CFG.SCORETRACKER then
  trackerEvent = ac.OnlineEvent({
    ac.StructItem.key('overtakeScoreEnd'),
    Score = ac.StructItem.int64(),
    Multiplier = ac.StructItem.int32(),
    Car = ac.StructItem.string(64),
  }, function() end)
end

---------------------------------------------------------------------------
-- SCORE TO BEAT (server record)
-- There is no server database, so every rig remembers the record and passes it on:
-- whoever has the highest known record re-announces it, so a rig that joins later
-- learns it within a few seconds, and it survives when everyone leaves.
---------------------------------------------------------------------------
if (tonumber(stored.recSeason) or 0) ~= CFG.RECORD_SEASON then
  stored.recScore, stored.recName, stored.recCar = 0, '', ''
  stored.recSeason = CFG.RECORD_SEASON
end
local rec = { pulse = 0, lastSent = -10, startedAt = nil }
local function recScore() return tonumber(stored.recScore) or 0 end
local function myCarName()
  local ok, n = pcall(ac.getCarName, 0)
  if ok and n and n ~= '' then return n end
  return tostring(ac.getCarID(0) or '')
end
local announceRecord   -- set in the drawing section (big banner)
local recordEvent
local function sendRecord(fresh)
  if recScore() <= 0 then return end
  rec.lastSent = clock
  recordEvent({ season = CFG.RECORD_SEASON, score = recScore(), name = stored.recName, car = stored.recCar, fresh = fresh and 1 or 0 }, true)
end
recordEvent = ac.OnlineEvent({
  ac.StructItem.key('corsaRecord_v1'),
  season = ac.StructItem.int32(),
  score = ac.StructItem.int32(),
  name = ac.StructItem.string(32),
  car = ac.StructItem.string(48),
  fresh = ac.StructItem.byte(),
}, function(sender, data)
  if sender == nil or sender.index == 0 then return end
  if (tonumber(data.season) or 0) ~= CFG.RECORD_SEASON then return end
  local sc = tonumber(data.score) or 0
  if sc > recScore() then
    stored.recScore, stored.recName, stored.recCar = sc, tostring(data.name or '?'), tostring(data.car or '')
    rec.pulse = 1
    if (tonumber(data.fresh) or 0) == 1 and announceRecord then announceRecord(sc, stored.recName, false) end
  elseif sc < recScore() and clock - rec.lastSent > 2 then
    sendRecord(false)    -- they know an older record: tell them the current one
  end
end)

---------------------------------------------------------------------------
-- RUN FLOW
---------------------------------------------------------------------------
local function startRun()
  run.active = true
  run.score = 0
  run.combo = 1
  run.comboTimer = 0
  run.dropTimer = 0
  run.slowTimer = 0
  run.passes = 0
  run.startedAt = clock
  run.lastPassTime = -10
  run.milestoneIndex = 1
  run.peakCombo = 1
  run.peakScore = 0
  run.recAlert = false
  run.lives = CFG.LIVES
  run.lastHit = -10
  displayScore = 0
  bestAlerted = false
  fx.intro = 0
  setStatus('RUN STARTED', C.yellow, 2)
end

local function endRun(reason)
  if not run.active then return end
  -- what gets saved: the highest score this run reached (so a hit or crash never lowers it)
  local final = math.floor(math.max(run.score, run.peakScore or 0))
  if reason == 'shoulder' then final = math.floor(run.score) end
  local banked = reason == 'banked' or (reason == 'crash' and CFG.CRASH_BANKS_SCORE)
  run.active = false

  if reason == 'shoulder' then
    crashFlash = 1
    fx.shake = 0.6
    if final > 0 then fx.stamp = { text = 'SHOULDER', color = C.orange, age = 0 } end
    setStatus('SHOULDER  ·  ' .. fmt(final) .. ' NOT SAVED', C.orange, 4)
  elseif reason == 'crash' then
    crashFlash = 1
    fx.shake = 1
    if final > 0 then fx.stamp = { text = banked and 'CRASHED' or 'RUN LOST', color = C.red, age = 0 } end
    if banked then
      setStatus('CRASHED  ·  SAVED ' .. fmt(final), C.red, 4)
    else
      setStatus('CRASHED  ·  ' .. fmt(final) .. ' NOT SAVED', C.red, 4)
    end
  else
    setStatus('RUN SAVED  ·  ' .. fmt(final), C.green, 4)
    if final > 0 then fx.stamp = { text = 'SAVED', color = C.yellow, age = 0 } end
  end

  if banked and final > 0 then
    local newSession = final > sessionBest
    if newSession then
      sessionBest = final
      stored.dayKey = todayKey()
      stored.dayBest = final
    end
    if final > (tonumber(stored.allTimeBest) or 0) then
      stored.allTimeBest = final
      fx.pbPulse = 1
      addPopup(final, 'NEW PERSONAL BEST', C.yellow, true)
      burst(70, C.yellow)
    elseif newSession then
      addPopup(final, 'SESSION BEST', C.green, true)
    end
    local isRecord = final > recScore()
    if isRecord then
      stored.recScore = final
      stored.recName = utf8Cut(tostring(ac.getDriverName(0) or '?'), 15)
      stored.recCar = utf8Cut(myCarName(), 22)
      rec.pulse = 1
      sendRecord(true)
      if announceRecord then announceRecord(final, stored.recName, true) end
      ac.sendChatMessage('NEW SERVER RECORD: ' .. fmt(final) .. ' pts in the ' .. stored.recCar)
    elseif CFG.CHAT_ON_BANK_MIN > 0 and final >= CFG.CHAT_ON_BANK_MIN then
      ac.sendChatMessage('scored ' .. fmt(final) .. ' pts (x' .. string.format('%.1f', run.peakCombo) .. ' peak combo)')
    end
    if trackerEvent then
      trackerEvent({ Score = final, Multiplier = math.floor(run.peakCombo), Car = ac.getCarID(0) }, false, 255)
    end
  end

  run.score = 0
  run.combo = 1
  sendScore(true)
end

---------------------------------------------------------------------------
-- LANE MAP (shoulder rule): traffic lane centre lines, downloaded once
---------------------------------------------------------------------------
local lanes = { state = 'off', segs = 0 }    -- state: off / loading / ready / failed
local segAx, segAy, segAz, segBx, segBy, segBz = {}, {}, {}, {}, {}, {}
local grid = {}
local CELL = 25
local shoulder = { on = false, timer = 0, dist = -1, warnT = 0 }

local function cellKey(cx, cz) return cx * 100003 + cz end

local function parseLanes(body)
  local n = 0
  for line in body:gmatch('[^\n]+') do
    if line:sub(1, 3) ~= 'CL1' then
      local px, py, pz
      for a, b, c in line:gmatch('(-?%d+),(-?%d+),(-?%d+)') do
        a, b, c = tonumber(a), tonumber(b), tonumber(c)
        if px == nil then
          px, py, pz = a / 10, b / 10, c / 10
        else
          local qx, qy, qz = px + a / 10, py + b / 10, pz + c / 10
          n = n + 1
          segAx[n], segAy[n], segAz[n], segBx[n], segBy[n], segBz[n] = px, py, pz, qx, qy, qz
          local m = CFG.OFFROAD_DIST + 1
          local cx1, cx2 = math.floor((math.min(px, qx) - m) / CELL), math.floor((math.max(px, qx) + m) / CELL)
          local cz1, cz2 = math.floor((math.min(pz, qz) - m) / CELL), math.floor((math.max(pz, qz) + m) / CELL)
          for cx = cx1, cx2 do
            for cz = cz1, cz2 do
              local k = cellKey(cx, cz)
              local t = grid[k]
              if not t then t = {}; grid[k] = t end
              t[#t + 1] = n
            end
          end
          px, py, pz = qx, qy, qz
        end
      end
    end
  end
  return n
end

if CFG.LANES_URL ~= '' then
  lanes.state = 'loading'
  web.get(CFG.LANES_URL, function(err, response)
    if err or not response or not response.body or response.body:sub(1, 3) ~= 'CL1' then
      lanes.state = 'failed'
      return
    end
    local ok, n = pcall(parseLanes, response.body)
    if ok and n > 0 then lanes.state, lanes.segs = 'ready', n else lanes.state = 'failed' end
  end)
end

-- sideways distance (metres) from a position to the nearest lane centre line at the same height
local function laneDistance(pos)
  local t = grid[cellKey(math.floor(pos.x / CELL), math.floor(pos.z / CELL))]
  if not t then return nil end
  local best = nil
  for i = 1, #t do
    local k = t[i]
    local ax, az, bx, bz = segAx[k], segAz[k], segBx[k], segBz[k]
    local dx, dz = bx - ax, bz - az
    local L = dx * dx + dz * dz
    local u = L > 0 and clamp(((pos.x - ax) * dx + (pos.z - az) * dz) / L, 0, 1) or 0
    local cy = segAy[k] + (segBy[k] - segAy[k]) * u
    if math.abs(pos.y - cy) < 4 then
      local ex, ez = ax + dx * u - pos.x, az + dz * u - pos.z
      local d = math.sqrt(ex * ex + ez * ez)
      if not best or d < best then best = d end
    end
  end
  return best
end

local function registerPass(kind, lat, speed, side)
  if shoulder.on then
    if shoulder.warnT <= 0 then addPopup(0, 'SHOULDER · NO POINTS', C.orange, false) end
    shoulder.warnT = 1                         -- passes from the shoulder never score
    return
  end
  local speedMult = 1 + clamp((speed - CFG.MIN_SPEED) / 120, 0, 1.5)
  local closeMult, comboAdd, label, color = 1, 1, 'OVERTAKE', C.white
  local far = false

  if kind == 'oncoming' then
    closeMult, comboAdd, label, color = 2, 2, 'ONCOMING NEAR MISS', C.blue
  elseif lat > CFG.FAR_LAT then
    return                                   -- too far away: doesn't count
  elseif lat > CFG.NORMAL_LAT then
    closeMult, comboAdd, label, color, far = CFG.FAR_MULT, 0, 'FAR PASS', C.grey, true
  elseif lat <= CFG.NEAR_MISS_LAT then
    closeMult, comboAdd, label, color = 3, 3, 'NEAR MISS', C.orange
  elseif lat <= CFG.CLOSE_LAT then
    closeMult, comboAdd, label, color = 1.75, 2, 'CLOSE PASS', C.yellow
  end

  -- lane split: two counted passes on opposite sides in quick succession
  if not far and kind == 'pass' and clock - run.lastPassTime < CFG.SPLIT_WINDOW and side ~= 0 and run.lastPassSide ~= 0 and side ~= run.lastPassSide then
    closeMult = closeMult + 1
    comboAdd = comboAdd + 2
    label, color = 'LANE SPLIT', C.pink
  end

  local pts = math.ceil(CFG.BASE_POINTS * speedMult * closeMult * run.combo)
  run.score = run.score + pts
  run.peakScore = math.max(run.peakScore or 0, run.score)
  if not run.recAlert and recScore() > 0 and run.score > recScore() then
    run.recAlert = true
    bestAlerted = true
    rec.pulse = 1
    setStatus('ON RECORD PACE  ·  STAY OFF THE SHOULDER', C.green, 5)
  elseif not bestAlerted and sessionBest > 0 and run.score > sessionBest then
    bestAlerted = true
    setStatus('NEW BEST  ·  KEEP GOING', C.green, 4)
  end
  local oldCombo = run.combo
  run.combo = run.combo + comboAdd
  for _, t in ipairs(COMBO_TIERS) do
    if oldCombo < t and run.combo >= t then table.insert(fx.echoes, { age = 0, tier = t }) end
  end
  if closeMult >= 3 or label == 'LANE SPLIT' then
    for k = 1, 3 do table.insert(fx.streaks, { age = -k * 0.04, y = math.random(), len = 0.35 + math.random() * 0.3 }) end
  end
  run.peakCombo = math.max(run.peakCombo, run.combo)
  run.passes = run.passes + 1
  if not far then
    -- only real passes keep the combo alive; far passes don't
    run.comboTimer = CFG.COMBO_TIME
    run.dropTimer = 0
    if kind == 'pass' then run.lastPassTime, run.lastPassSide = clock, side end
    comboPulse = 1
  end

  addPopup(pts, label, color, closeMult >= 2)
  if closeMult >= 1.5 then burst(closeMult >= 2 and 26 or 12, color) end
  scorePulse = far and 0.3 or 1

  local m = CFG.MILESTONES[run.milestoneIndex]
  if m and run.score >= m then
    milestone = { text = fmt(m), age = 0 }
    run.milestoneIndex = run.milestoneIndex + 1
    burst(60, C.yellow)
  end
end

---------------------------------------------------------------------------
-- UPDATE (game logic)
---------------------------------------------------------------------------
local crashCooldown = 0
local wasTouching, lastContact = false, -10

function script.update(dt)
  clock = clock + dt
  local player = ac.getCar(0)
  if not player then return end
  local speed = player.speedKmh

  -- start / bank
  if not run.active then
    if speed >= CFG.MIN_SPEED and crashCooldown <= 0 then startRun() end
  else
    if speed < CFG.MIN_SPEED then
      run.slowTimer = run.slowTimer + dt
      run.combo = 1
      if run.slowTimer >= CFG.BANK_DELAY then endRun('banked') end
    else
      run.slowTimer = 0
    end
  end
  if crashCooldown > 0 then crashCooldown = crashCooldown - dt end

  -- crash detection (any contact: wall or car). Every hit but the last costs HIT_LOSS of the run.
  local touching = player.collisionDepth > 0
  if touching then lastContact = clock end
  local newHit = touching and not wasTouching
  wasTouching = touching or (clock - lastContact < CFG.HIT_CLEAR_TIME)
  if run.active and newHit and clock - run.startedAt > 0.5 and clock - run.lastHit > CFG.HIT_COOLDOWN then
    run.lastHit = clock
    run.lives = run.lives - 1
    if run.lives <= 0 then
      endRun('crash')
      crashCooldown = 2
    else
      local lost = math.floor(run.score * CFG.HIT_LOSS)
      run.score = run.score - lost
      run.combo = 1
      run.comboTimer = 0
      crashFlash = 0.7
      fx.shake = 0.7
      fx.stamp = { text = '-' .. math.floor(CFG.HIT_LOSS * 100 + 0.5) .. '%', color = C.orange, age = 0 }
      if lost > 0 then addPopup(lost, 'HIT', C.red, true, true) end
      setStatus('HIT  ·  LOST ' .. fmt(lost) .. '  ·  ' .. (run.lives == 1 and 'LAST LIFE' or (run.lives .. ' LIVES LEFT')), C.orange, 3)
    end
  end

  -- shoulder rule
  if lanes.state == 'ready' then
    local d = laneDistance(player.position)
    shoulder.dist = d or -1
    local wasOn = shoulder.on
    if d == nil or d > CFG.OFFROAD_DIST then
      shoulder.on = false                       -- ramps, parking areas, off the network
    elseif wasOn then
      shoulder.on = d > CFG.SHOULDER_DIST - 0.3 -- small margin so it doesn't flicker
    else
      shoulder.on = d > CFG.SHOULDER_DIST
    end
    if shoulder.on and run.active and speed > 20 then
      shoulder.timer = shoulder.timer + dt
      if shoulder.timer >= CFG.SHOULDER_TIME then
        endRun('shoulder')
        shoulder.timer = 0
        crashCooldown = 2
      end
    else
      shoulder.timer = math.max(0, shoulder.timer - dt * 2)
    end
  end
  shoulder.warnT = math.max(0, shoulder.warnT - dt)

  -- combo timer
  if run.active then
    if run.comboTimer > 0 then
      run.comboTimer = run.comboTimer - dt
    elseif run.combo > 1 then
      run.dropTimer = run.dropTimer + dt
      if run.dropTimer >= CFG.COMBO_DROP_STEP then
        run.dropTimer = 0
        run.combo = math.max(1, run.combo - 1)
      end
    end
  end

  -- traffic detection
  local sim = ac.getSim()
  local lookP = player.look
  for i = 1, sim.carsCount - 1 do
    local car = ac.getCar(i)
    local st = carsState[i]
    if not st then st = { near = false }; carsState[i] = st end
    if car then
      local d = dist3(car.position, player.position)
      if d < CFG.DETECT_RADIUS then
        if not st.near then
          st.near, st.maxPosDot, st.passed, st.minLat, st.nearMiss = true, -1, false, 99, false
        end
        local rel = { x = car.position.x - player.position.x, y = car.position.y - player.position.y, z = car.position.z - player.position.z }
        -- sideways and lengthways offset relative to the player's heading (flat, ignores height)
        local fx, fz = lookP.x, lookP.z
        local fl = math.max(0.001, math.sqrt(fx * fx + fz * fz))
        fx, fz = fx / fl, fz / fl
        local lon = rel.x * fx + rel.z * fz
        local lat = math.abs(rel.x * fz - rel.z * fx)
        if math.abs(lon) < 5 then st.minLat = math.min(st.minLat, lat) end   -- side by side
        local along = dot3(car.look, lookP) > 0.2

        if run.active then
          if not along then
            -- oncoming traffic near miss
            if not st.nearMiss and math.abs(lon) < 5 and lat <= CFG.CLOSE_LAT then
              st.nearMiss = true
              registerPass('oncoming', lat, speed, 0)
            end
          elseif not st.passed then
            local len = math.max(0.001, math.sqrt(rel.x * rel.x + rel.y * rel.y + rel.z * rel.z))
            local posDot = dot3(rel, car.look) / len
            st.maxPosDot = math.max(st.maxPosDot, posDot)
            if posDot < -0.5 and st.maxPosDot > 0.5 then
              st.passed = true
              -- which side did we pass on? (sign of the lateral offset)
              local sideVal = rel.x * fz - rel.z * fx
              registerPass('pass', st.minLat < 99 and st.minLat or lat, speed, sideVal > 0 and 1 or -1)
            end
          end
        end
      else
        st.near = false
      end
    end
  end

  sendScore(false)
  if not rec.startedAt then rec.startedAt = clock end
  if clock - rec.startedAt > 3 and clock - rec.lastSent > 15 then sendRecord(false) end
end

---------------------------------------------------------------------------
-- DRAWING
---------------------------------------------------------------------------
local fontBold = ui.DWriteFont('Bahnschrift'):weight(ui.DWriteFont.Weight.Bold)
local fontBlack = ui.DWriteFont('Bahnschrift'):weight(ui.DWriteFont.Weight.Black):style(ui.DWriteFont.Style.Italic)
local fontReg = ui.DWriteFont('Bahnschrift')
local LOGO_ASPECT = 3.875   -- corsa_wordmark.png is 651 x 168

local IA = 1                -- content alpha of the panel being drawn (intro fade)
local function A(c, a) return withA(c, (a or 1) * IA) end

local function text(str, size, x, y, color, font)
  ui.pushDWriteFont(font or fontBold)
  ui.dwriteDrawText(str, size, vec2(x, y), color)
  ui.popDWriteFont()
end
local function textW(str, size, font)
  ui.pushDWriteFont(font or fontBold)
  local w = ui.measureDWriteText(str, size).x
  ui.popDWriteFont()
  return w
end
local function rect(x1, y1, x2, y2, color, r) ui.drawRectFilled(vec2(x1, y1), vec2(x2, y2), color, r or 0) end

-- slanted box: top edge shifted right by `skew` (racing-style parallelogram)
local function para(x1, y1, x2, y2, skew, color)
  ui.pathLineTo(vec2(x1 + skew, y1))
  ui.pathLineTo(vec2(x2 + skew, y1))
  ui.pathLineTo(vec2(x2, y2))
  ui.pathLineTo(vec2(x1, y2))
  ui.pathFillConvex(color)
end

local function easeOut(t) t = sat(t); return 1 - (1 - t) ^ 3 end
local function easeInOut(t) t = sat(t); return t < 0.5 and 4 * t ^ 3 or 1 - (-2 * t + 2) ^ 3 / 2 end

-- logo: the CORSA wordmark image if a link is set, otherwise drawn as text
local function drawLogo(x, y, h, alpha)
  if CFG.LOGO_URL ~= '' then
    ui.drawImage(CFG.LOGO_URL, vec2(x, y), vec2(x + h * LOGO_ASPECT, y + h), rgbm(1, 1, 1, alpha))
    return h * LOGO_ASPECT
  end
  text('CORSA', h * 0.9, x, y - h * 0.05, withA(C.yellow, alpha), fontBlack)
  return textW('CORSA', h * 0.9, fontBlack)
end

---------------------------------------------------------------------------
-- Speedometer gauge helpers
---------------------------------------------------------------------------
local GA0, GA1 = math.rad(135), math.rad(405)    -- 270 degree sweep, open at the bottom
local GAUGE_MAX = 260                              -- km/h at the end of the scale
local function gAngle(f) return GA0 + (GA1 - GA0) * f end

local function arc(cx, cy, r, a0, a1, color, thick)
  if a1 - a0 < 0.005 then return end
  local steps = math.max(2, math.ceil((a1 - a0) / math.rad(4)))
  for i = 0, steps do
    local a = a0 + (a1 - a0) * i / steps
    ui.pathLineTo(vec2(cx + math.cos(a) * r, cy + math.sin(a) * r))
  end
  ui.pathStroke(color, false, thick)
end

---------------------------------------------------------------------------
-- drag & drop
---------------------------------------------------------------------------
local drag = { panel = nil, ox = 0, oy = 0, wasDown = false }
local panelRects = {}
local hoverT = { score = 0, board = 0 }

local function handleDrag(screen)
  local m = ui.mousePos()
  local down = ui.mouseDown(ui.MouseButton.Left)
  if down and not drag.wasDown then
    for name, r in pairs(panelRects) do
      if m.x >= r.x and m.x <= r.x + r.w and m.y >= r.y and m.y <= r.y + r.h then
        drag.panel, drag.ox, drag.oy = name, m.x - r.x, m.y - r.y
      end
    end
  elseif down and drag.panel then
    local r = panelRects[drag.panel]
    local nx = clamp(m.x - drag.ox, 0, screen.x - r.w)
    local ny = clamp(m.y - drag.oy, 0, screen.y - r.h)
    if drag.panel == 'score' then stored.scoreX, stored.scoreY = nx, ny
    elseif drag.panel == 'record' then stored.recX, stored.recY = nx, ny
    else stored.boardX, stored.boardY = nx, ny end
  elseif not down and drag.panel then
    drag.panel = nil
  end
  drag.wasDown = down
  for name, r in pairs(panelRects) do
    local inside = m.x >= r.x and m.x <= r.x + r.w and m.y >= r.y and m.y <= r.y + r.h
    hoverT[name] = (inside or drag.panel == name) and 1 or math.max(0, (hoverT[name] or 0) - 0.05)
  end
end

local function dragHint(name, x, y, w, h, S)
  local a = hoverT[name] or 0
  if a <= 0 then return end
  ui.drawRect(vec2(x - 2, y - 2), vec2(x + w + 2, y + h + 2), withA(C.yellow, 0.7 * a), 6 * S)
  local hint = drag.panel == name and 'MOVING' or 'DRAG TO MOVE'
  text(hint, 13 * S, x + 2, y - 19 * S, withA(C.yellow, a), fontReg)
end

-- moving checkered strip (the flag pattern from the Corsa menus)
local checkerOffset = 0
local function checker(x1, y1, x2, cell, rows, alpha)
  local off = checkerOffset % (cell * 2)
  for r = 0, rows - 1 do
    local cx = x1 - off + (r % 2) * cell
    while cx < x2 do
      local a1, a2 = math.max(cx, x1), math.min(cx + cell, x2)
      if a2 > a1 then rect(a1, y1 + r * cell, a2, y1 + (r + 1) * cell, withA(C.white, 0.85 * alpha)) end
      cx = cx + cell * 2
    end
  end
end

---------------------------------------------------------------------------
-- SCORE PANEL
---------------------------------------------------------------------------
-- shrink a text size so the string fits in maxW
local function fit(str, size, maxW, font)
  local w = textW(str, size, font)
  if w > maxW and w > 0 then return size * maxW / w end
  return size
end
-- draw text centred in a box, shrinking it if needed
local function textC(str, size, cx, y, maxW, color, font)
  size = fit(str, size, maxW, font)
  text(str, size, cx - textW(str, size, font) / 2, y, color, font)
  return size
end

-- multiplier box colour by combo tier (dark -> white -> blue -> purple -> orange -> Corsa yellow)
local TIER_COLORS = {
  { 1,  hex('#2E2E34'), C.white },
  { 5,  hex('#4A4A52'), C.white },
  { 10, hex('#2F6BFF'), C.white },
  { 20, hex('#7A35FF'), C.white },
  { 35, hex('#FF7A1A'), C.white },
  { 60, C.yellow,       C.black },
}
local function tierOf(m)
  local t = TIER_COLORS[1]
  for _, v in ipairs(TIER_COLORS) do if m >= v[1] then t = v end end
  return t
end

local roll = { cur = 'x1', prev = nil, t = 1 }
local boxGlow = 0
local hitBars = {}       -- flash timers for lost lives

local function drawHeart(cx, cy, r, color)
  ui.drawCircleFilled(vec2(cx - r * 0.5, cy - r * 0.15), r * 0.55, color)
  ui.drawCircleFilled(vec2(cx + r * 0.5, cy - r * 0.15), r * 0.55, color)
  ui.drawTriangleFilled(vec2(cx - r * 1.02, cy + r * 0.05), vec2(cx + r * 1.02, cy + r * 0.05), vec2(cx, cy + r * 1.05), color)
end

local function drawScorePanel(S, dt, screen)
  local w, h = 470 * S, 124 * S
  local tabH = 24 * S
  local x = tonumber(stored.scoreX) or -1
  local y = tonumber(stored.scoreY) or -1
  if x < 0 then x = 40 * S end
  if y < 0 then y = screen.y * 0.18 end
  x, y = clamp(x, 0, screen.x - w), clamp(y, tabH, screen.y - h - 40 * S)
  panelRects.score = { x = x, y = y - tabH, w = w, h = h + tabH }

  local player = ac.getCar(0)
  local speed = player and player.speedKmh or 0
  local speedMult = 1 + clamp((speed - CFG.MIN_SPEED) / 120, 0, 1.5)

  fx.shake = math.max(0, fx.shake - dt * 1.8)
  x = x + math.sin(clock * 72) * 10 * S * fx.shake ^ 2
  fx.intro = fx.intro + dt
  IA = fx.intro < 1 and sat((fx.intro - 0.1) / 0.3) or 1

  -- header tab: logo + OVERTAKE on the left, PB on the right
  local lw = (CFG.LOGO_URL ~= '' and 14 * S * LOGO_ASPECT or textW('CORSA', 14 * 0.9 * S, fontBlack))
  local tabW = 12 * S + lw + 8 * S + textW('OVERTAKE', 11 * S, fontBold) + 12 * S
  rect(x, y - tabH, x + tabW, y + 6 * S, C.panel, 6 * S)
  drawLogo(x + 12 * S, y - tabH + 5 * S, 14 * S, 1)
  text('OVERTAKE', 11 * S, x + 12 * S + lw + 8 * S, y - tabH + 6 * S, C.grey, fontBold)
  fx.pbPulse = math.max(0, fx.pbPulse - dt * 0.8)
  local pb = 'PB ' .. fmt(tonumber(stored.allTimeBest) or 0)
  local pbW = textW(pb, 11 * S, fontBold) + 24 * S
  rect(x + w - pbW, y - tabH, x + w, y + 6 * S, fx.pbPulse > 0 and withA(C.yellow, 0.25 + 0.6 * fx.pbPulse) or C.panel, 6 * S)
  text(pb, 11 * S, x + w - pbW + 12 * S, y - tabH + 6 * S, fx.pbPulse > 0 and C.white or C.grey, fontBold)

  -- red flash behind the panel on a crash
  if crashFlash > 0 then rect(x - 6 * S, y - 6 * S, x + w + 6 * S, y + h + 6 * S, withA(C.red, 0.45 * crashFlash), 12 * S) end

  -- panel body
  rect(x, y, x + w, y + h, C.panel, 10 * S)
  dragHint('score', x, y - tabH, w, h + tabH, S)

  -- shoulder warning: pulsing orange frame around the panel
  if run.active and shoulder.on then
    local pa = 0.55 + 0.45 * math.sin(clock * 12)
    local bc, t = withA(C.orange, pa), 3 * S
    rect(x - t, y - t, x + w + t, y, bc)
    rect(x - t, y + h, x + w + t, y + h + t, bc)
    rect(x - t, y, x, y + h, bc)
    rect(x + w, y, x + w + t, y + h, bc)
  end

  -----------------------------------------------------------------------
  -- lives: heart + one bar per life
  local lives = run.active and run.lives or CFG.LIVES
  local heartC = lives >= CFG.LIVES and C.yellow or (lives == 1 and withA(C.red, 0.6 + 0.4 * math.sin(clock * 8)) or C.red)
  drawHeart(x + 22 * S, y + 18 * S, 7 * S, heartC)
  local barTop, barBot = y + 32 * S, y + h - 14 * S
  local bh = (barBot - barTop - (CFG.LIVES - 1) * 6 * S) / CFG.LIVES
  for i = 1, CFG.LIVES do
    local by1 = barTop + (i - 1) * (bh + 6 * S)
    local alive = (CFG.LIVES - i) < lives        -- bars drain from the top
    local col = alive and C.yellow or C.dark
    if not alive and run.active and clock - run.lastHit < 0.6 then col = withA(C.red, 1 - (clock - run.lastHit) / 0.6) end
    rect(x + 17 * S, by1, x + 27 * S, by1 + bh, col, 3 * S)
  end

  -----------------------------------------------------------------------
  local cx0, cx1 = x + 42 * S, x + w - 12 * S          -- content area
  local boxW = 132 * S
  local statsR = cx1 - boxW - 10 * S

  -- stat cells: SPEED multiplier, PASSES, RUN TIME
  local cells = {
    { string.format('x%.1f', run.active and speedMult or 1), string.format('%d KM/H', math.floor(speed)), speed >= CFG.MIN_SPEED and C.white or C.red },
    { tostring(run.active and run.passes or 0), 'PASSES', C.white },
    { run.active and string.format('%02d:%02d', math.floor((clock - run.startedAt) / 60), math.floor(clock - run.startedAt) % 60) or '00:00', 'RUN TIME', C.white },
  }
  local cw = (statsR - cx0) / #cells
  for i, c in ipairs(cells) do
    local ccx = cx0 + (i - 0.5) * cw
    textC(c[1], 22 * S, ccx, y + 9 * S, cw - 10 * S, A(c[3]), fontBold)
    textC(c[2], 10 * S, ccx, y + 37 * S, cw - 10 * S, A(C.grey), fontBold)
    if i > 1 then rect(cx0 + (i - 1) * cw, y + 14 * S, cx0 + (i - 1) * cw + 1, y + 46 * S, C.dark) end
  end

  -- multiplier box: colour by tier, fills with the combo timer, number rolls when it changes
  local bx1, by1, bx2, by2 = cx1 - boxW, y + 10 * S, cx1, y + 54 * S
  local tier = tierOf(run.combo)
  local tfrac = run.active and sat(run.comboTimer / CFG.COMBO_TIME) or 0
  rect(bx1, by1, bx2, by2, C.panel2, 7 * S)
  rect(bx1, by1, bx2, by2, withA(tier[2], 0.45), 7 * S)
  if tfrac > 0.01 then rect(bx1, by1, bx1 + (bx2 - bx1) * tfrac, by2, tier[2], 7 * S) end
  boxGlow = math.max(0, boxGlow - dt * 1.6)
  local comboStr = 'x' .. string.format('%d', math.floor(run.combo))
  if comboStr ~= roll.cur then roll.prev, roll.cur, roll.t = roll.cur, comboStr, 0 end
  roll.t = roll.t + dt
  local rt = easeOut(roll.t / 0.2)
  local txtC = tfrac > 0.5 and tier[3] or C.white
  ui.pushClipRect(vec2(bx1, by1), vec2(bx2, by2), true)
  local bcx, fs = (bx1 + bx2) / 2, 30 * S
  if roll.prev and rt < 1 then
    textC(roll.prev, fs, bcx, by1 + 3 * S - rt * 40 * S, boxW - 16 * S, withA(txtC, 1 - rt), fontBold)
  end
  textC(roll.cur, fs, bcx, by1 + 3 * S + (1 - rt) * 40 * S, boxW - 16 * S, A(txtC), fontBold)
  ui.popClipRect()
  textC('COMBO', 10 * S, bcx, by2 + 3 * S, boxW, A(C.grey), fontBold)

  -- echoes when the combo reaches a new tier: the box glows outwards
  for i = #fx.echoes, 1, -1 do
    local e = fx.echoes[i]
    e.age = e.age + dt
    if e.age > 0.6 then table.remove(fx.echoes, i)
    else
      local t = e.age / 0.6
      local g = easeOut(t) * 14 * S
      local gc = e.tier >= 10 and tierOf(e.tier)[2] or C.white
      ui.drawRect(vec2(bx1 - g, by1 - g), vec2(bx2 + g, by2 + g), withA(gc, 0.9 * (1 - t)), 9 * S)
    end
  end

  -- points pill
  local px1, py1, px2, py2 = cx0, y + 70 * S, cx1, y + h - 12 * S
  displayScore = approach(displayScore, run.score, 14, dt)
  if math.abs(displayScore - run.score) < 1 then displayScore = run.score end
  scorePulse = math.max(0, scorePulse - dt * 3)
  local pillC = run.active and C.yellow or C.panel2
  if run.active and scorePulse > 0 then
    pillC = rgbm(lerp(C.yellow.r, 1, scorePulse * 0.7), lerp(C.yellow.g, 1, scorePulse * 0.7), lerp(C.yellow.b, 1, scorePulse * 0.7), 1)
  end
  rect(px1, py1, px2, py2, A(pillC), 9 * S)
  local pillStr, pillCol, pillSize
  if run.active or displayScore > 0 then
    pillStr, pillCol, pillSize = fmt(displayScore) .. ' PTS', run.active and C.black or C.grey, (30 + 4 * scorePulse) * S
  else
    pillStr, pillCol, pillSize = 'REACH ' .. CFG.MIN_SPEED .. ' KM/H TO START A RUN', C.grey, 16 * S
  end
  local ps = fit(pillStr, pillSize, px2 - px1 - 24 * S, fontBold)
  text(pillStr, ps, (px1 + px2) / 2 - textW(pillStr, ps, fontBold) / 2, (py1 + py2) / 2 - ps * 0.62, A(pillCol), fontBold)

  -- rolling checkered strip under the pill
  checkerOffset = checkerOffset + dt * speed / 3.6 * 3 * S
  ui.pushClipRect(vec2(px1, py2 + 4 * S), vec2(px2, py2 + 10 * S), true)
  checker(px1, py2 + 4 * S, px2, 3 * S, 2, run.active and 0.9 or 0.4)
  ui.popClipRect()

  -- status banner under the panel (warnings, banking, results)
  local line, lc = nil, C.grey
  if run.active and shoulder.on then
    line = string.format('ON THE SHOULDER  ·  NO POINTS  ·  RESET IN %.1fs', math.max(0, CFG.SHOULDER_TIME - shoulder.timer))
    lc = (math.floor(clock * 6) % 2 == 0) and C.orange or C.red
  elseif run.active and run.slowTimer > 0 then
    line = string.format('BELOW %d KM/H  ·  RUN ENDS IN %.1fs', CFG.MIN_SPEED, math.max(0, CFG.BANK_DELAY - run.slowTimer))
    lc = C.orange
  elseif status.t > 0 then
    line, lc = status.text, status.color
  end
  status.t = math.max(0, status.t - dt)
  if line then
    local sy1 = y + h + 6 * S
    rect(x, sy1, x + w, sy1 + 26 * S, C.panel, 7 * S)
    rect(x, sy1, x + 4 * S, sy1 + 26 * S, lc, 2 * S)
    local ls = fit(line, 13 * S, w - 28 * S, fontBold)
    text(line, ls, x + 14 * S, sy1 + 13 * S - ls * 0.62, lc, fontBold)
  end
  if stored.debugLanes then
    local dl = lanes.state ~= 'ready' and ('LANE MAP ' .. string.upper(lanes.state)) or (shoulder.dist >= 0 and string.format('LANE %.1f m', shoulder.dist) or 'LANE --')
    text(dl, 12 * S, x + w - textW(dl, 12 * S, fontBold), y + h + (line and 36 or 6) * S, shoulder.on and C.orange or C.grey, fontBold)
  end

  -- near-miss light streaks across the panel
  ui.pushClipRect(vec2(x, y), vec2(x + w, y + h), true)
  for i = #fx.streaks, 1, -1 do
    local s = fx.streaks[i]
    s.age = s.age + dt
    local t = s.age / 0.35
    if t > 1 then table.remove(fx.streaks, i)
    elseif t > 0 then
      local len = s.len * w * 0.6
      local sx1 = x + (t * 1.6 - 0.3) * w
      local sy1 = y + 8 * S + s.y * (h - 16 * S)
      ui.drawLine(vec2(sx1, sy1), vec2(sx1 - len, sy1 + len * 0.1), withA(C.white, 0.7 * (1 - t)), 2 * S)
    end
  end
  -- intro wipe as a run starts
  if fx.intro < 0.5 then
    local t = easeInOut(fx.intro / 0.5)
    local wx = x - 40 * S + (w + 80 * S) * t
    para(wx, y, wx + 26 * S, y + h, 22 * S, withA(C.yellow, 0.95))
  end
  ui.popClipRect()

  -- big stamp over the pill: -50% / RUN LOST / BANKED / SHOULDER
  if fx.stamp then
    local st = fx.stamp
    st.age = st.age + dt
    if st.age > 1.6 then fx.stamp = nil
    else
      local a = sat(st.age / 0.06) * sat((1.6 - st.age) / 0.3)
      local sc = 1.5 - 0.5 * easeOut(st.age / 0.18)
      local ts = fit(st.text, 30 * S, w * 0.6, fontBlack)
      local tw = textW(st.text, ts, fontBlack)
      local scx, scy = (px1 + px2) / 2, (py1 + py2) / 2
      ui.beginScale()
      para(scx - tw / 2 - 22 * S, scy - 24 * S, scx + tw / 2 + 18 * S, scy + 24 * S, 14 * S, withA(st.color, 0.95 * a))
      text(st.text, ts, scx - tw / 2 + 2 * S, scy - ts * 0.62, withA(C.black, a), fontBlack)
      ui.endScale(sc)
    end
  end

  -- popups to the right of the panel
  local popW = 250 * S
  local popX = x + w + 12 * S
  if popX + popW > screen.x then popX = x - popW - 12 * S end
  for i, p in ipairs(popups) do
    p.age = p.age + dt
    local a = sat(1 - (p.age - 2.2) / 0.6) * sat(p.age * 8)
    local slide = (1 - easeOut(p.age * 5)) * 40 * S
    local py = y - tabH + (i - 1) * 32 * S
    local ptsStr = p.neg and ('-' .. fmt(p.points)) or (p.points == 0 and '0' or ('+' .. fmt(p.points)))
    if p.label == 'NEW PERSONAL BEST' or p.label == 'SESSION BEST' then ptsStr = fmt(p.points) end
    local size = fit(ptsStr, (p.big and 22 or 19) * S, popW * 0.45, fontBold)
    local pw = textW(ptsStr, size, fontBold)
    local ls = fit(p.label, 12 * S, popW - pw - 34 * S, fontBold)
    local bw2 = 22 * S + pw + 8 * S + textW(p.label, ls, fontBold) + 12 * S
    rect(popX + slide, py, popX + slide + bw2, py + 28 * S, withA(C.panel, 0.92 * a), 7 * S)
    rect(popX + slide, py, popX + slide + 4 * S, py + 28 * S, withA(p.color, a), 2 * S)
    text(ptsStr, size, popX + slide + 14 * S, py + 14 * S - size * 0.62, withA(p.color, a), fontBold)
    text(p.label, ls, popX + slide + 22 * S + pw, py + 14 * S - ls * 0.62, withA(C.white, a * 0.9), fontBold)
  end
  for i = #popups, 1, -1 do if popups[i].age > 2.8 then table.remove(popups, i) end end

  -- particles burst from the multiplier box
  local ox, oy = (bx1 + bx2) / 2, (by1 + by2) / 2
  for i = #particles, 1, -1 do
    local p = particles[i]
    p.life = p.life - dt
    if p.life <= 0 then
      table.remove(particles, i)
    else
      p.vy = p.vy + 260 * dt
      p.x, p.y = p.x + p.vx * dt, p.y + p.vy * dt
      local px, py = ox + p.x * S, oy + p.y * S
      ui.drawLine(vec2(px, py), vec2(px - p.vx * 0.02 * S, py - p.vy * 0.02 * S), withA(p.color, sat(p.life * 2)), 2 * S)
    end
  end

  crashFlash = math.max(0, crashFlash - dt * 1.5)
  IA = 1
end

---------------------------------------------------------------------------
-- MILESTONE BANNER (slides across the top of the screen)
---------------------------------------------------------------------------
local function drawMilestone(S, dt, screen)
  if not milestone then return end
  milestone.age = milestone.age + dt
  local t = milestone.age
  local dur = milestone.dur or 2.1
  if t > dur then milestone = nil; return end
  local inT, outT = easeOut(t / 0.32), easeInOut((t - dur + 0.4) / 0.4)
  local bw, bh, sk = 560 * S, 96 * S, 30 * S
  local cx = screen.x / 2 + (1 - inT) * -(screen.x * 0.7) + outT * (screen.x * 0.7)
  local cy = screen.y * 0.1
  -- never cover the score-to-beat panel: drop below it if they would meet
  local r = panelRects.record
  if r and r.x < cx + bw / 2 + sk and r.x + r.w > cx - bw / 2 and r.y < cy + bh / 2 + 12 * S and r.y + r.h > cy - bh / 2 - 12 * S then
    cy = r.y + r.h + bh / 2 + 16 * S
  end
  local x1, y1 = cx - bw / 2, cy - bh / 2

  -- speed lines trailing the banner
  for k = 0, 5 do
    local ly = y1 + 10 * S + k * (bh - 20 * S) / 5
    local ll = (80 + (k * 37) % 90) * S * (1 - outT)
    ui.drawLine(vec2(x1 - 20 * S - ll, ly), vec2(x1 - 12 * S, ly), withA(C.yellow, 0.5 * inT), 2 * S)
  end
  para(x1, y1, x1 + bw, y1 + bh, sk, C.yellow)
  -- checkered edge on the right, following the slant
  local rows, cell = 6, bh / 6
  for r = 0, rows - 1 do
    for c = 0, 1 do
      if (r + c) % 2 == 0 then
        local qy1, qy2 = y1 + r * cell, y1 + (r + 1) * cell
        local s1, s2 = sk * (1 - (qy1 - y1) / bh), sk * (1 - (qy2 - y1) / bh)
        local qx = x1 + bw - (2 - c) * cell
        ui.pathLineTo(vec2(qx + s1, qy1)); ui.pathLineTo(vec2(qx + cell + s1, qy1))
        ui.pathLineTo(vec2(qx + cell + s2, qy2)); ui.pathLineTo(vec2(qx + s2, qy2))
        ui.pathFillConvex(C.black)
      end
    end
  end
  local title = milestone.title or 'MILESTONE'
  text(title, fit(title, 15 * S, bw - sk - 90 * S, fontBold), x1 + sk + 26 * S, y1 + 10 * S, C.black, fontBold)
  local ns = 58 * S
  text(milestone.text, ns, x1 + sk * 0.5 + 24 * S, y1 + 24 * S, C.black, fontBlack)
  local nw = textW(milestone.text, ns, fontBlack)
  text('PTS', 18 * S, x1 + sk * 0.5 + 34 * S + nw, y1 + 24 * S + ns - 28 * S, C.black, fontBold)
end

---------------------------------------------------------------------------
-- SCORE TO BEAT PANEL
---------------------------------------------------------------------------
announceRecord = function(score, name, mine)
  milestone = {
    title = mine and 'YOU SET A NEW SERVER RECORD' or ('NEW SERVER RECORD  ·  ' .. name),
    text = fmt(score), age = 0, dur = 3.6,
  }
end

local function drawCrown(cx, cy, r, color)
  rect(cx - r, cy + 0.25 * r, cx + r, cy + 0.75 * r, color, 1)
  ui.drawTriangleFilled(vec2(cx - r, cy + 0.3 * r), vec2(cx - r, cy - 0.75 * r), vec2(cx - 0.3 * r, cy + 0.3 * r), color)
  ui.drawTriangleFilled(vec2(cx - 0.55 * r, cy + 0.3 * r), vec2(cx, cy - r), vec2(cx + 0.55 * r, cy + 0.3 * r), color)
  ui.drawTriangleFilled(vec2(cx + 0.3 * r, cy + 0.3 * r), vec2(cx + r, cy - 0.75 * r), vec2(cx + r, cy + 0.3 * r), color)
end

local function drawRecord(S, dt, screen)
  local w, h = 400 * S, 72 * S
  local x = tonumber(stored.recX) or -1
  local y = tonumber(stored.recY) or -1
  if x < 0 then x = (screen.x - w) / 2 end
  if y < 0 then y = 16 * S end
  x, y = clamp(x, 0, screen.x - w), clamp(y, 0, screen.y - h)
  panelRects.record = { x = x, y = y, w = w, h = h }

  rec.pulse = math.max(0, rec.pulse - dt * 0.5)
  local score = recScore()
  local runScore = run.active and run.score or 0
  local beating = score > 0 and runScore > score
  local accent = beating and C.green or C.yellow

  -- glow when the record has just changed
  if rec.pulse > 0 then
    local g = 6 * S * rec.pulse
    rect(x - g, y - g, x + w + g, y + h + g, withA(accent, 0.4 * rec.pulse), 12 * S + g)
  end
  rect(x, y, x + w, y + h, C.panel, 10 * S)
  dragHint('record', x, y, w, h, S)

  -- slanted label block on the left
  local lw, sk = 118 * S, 14 * S
  ui.pushClipRect(vec2(x, y), vec2(x + w, y + h))
  para(x - sk, y, x + lw, y + h, sk, accent)
  ui.popClipRect()
  drawCrown(x + 24 * S, y + h * 0.5, 11 * S, C.black)
  local l1 = beating and 'ON RECORD' or 'SCORE'
  local l2 = beating and 'PACE' or 'TO BEAT'
  text(l1, fit(l1, 14 * S, lw - 50 * S, fontBlack), x + 42 * S, y + h * 0.5 - 17 * S, C.black, fontBlack)
  text(l2, fit(l2, 14 * S, lw - 50 * S, fontBlack), x + 42 * S, y + h * 0.5 + 1 * S, C.black, fontBlack)

  -- the record itself
  local nx, nMax = x + lw + 22 * S, w - lw - 40 * S
  if score <= 0 then
    text('NO RECORD YET', fit('NO RECORD YET', 24 * S, nMax, fontBlack), nx, y + 12 * S, C.white, fontBlack)
    text('BE THE FIRST TO SET ONE', fit('BE THE FIRST TO SET ONE', 12 * S, nMax, fontBold), nx, y + 44 * S, C.grey, fontBold)
  else
    local num = fmt(score)
    local ns = fit(num .. ' PTS', 30 * S, nMax, fontBlack)
    local pop = 1 + 0.12 * rec.pulse
    text(num, ns * pop, nx, y + 8 * S - (pop - 1) * 12 * S, beating and C.grey or C.white, fontBlack)
    text('PTS', ns * 0.45, nx + textW(num, ns * pop, fontBlack) + 6 * S, y + 8 * S + ns * 0.55, C.grey, fontBold)
    local who = tostring(stored.recName or '?')
    local car = tostring(stored.recCar or '')
    local line = car ~= '' and (who .. '  ·  ' .. car) or who
    text(line, fit(line, 12 * S, nMax, fontBold), nx, y + 46 * S, accent, fontBold)
  end

  -- your run against the record
  if run.active and score > 0 then
    local f = sat(runScore / score)
    local bx1, bx2, by = x + lw + 4 * S, x + w - 12 * S, y + h - 7 * S
    rect(bx1, by, bx2, by + 3 * S, C.dark, 2 * S)
    rect(bx1, by, bx1 + (bx2 - bx1) * f, by + 3 * S, accent, 2 * S)
  end
end

---------------------------------------------------------------------------
-- LEADERBOARD
---------------------------------------------------------------------------
local rowY = {}

local function drawBoard(S, dt, screen)
  local rows = {}
  local sim = ac.getSim()
  table.insert(rows, { idx = 0, name = ac.getDriverName(0), best = sessionBest, current = run.active and math.floor(run.score) or 0, live = run.active, me = true })
  for idx, e in pairs(board) do
    local car = idx < sim.carsCount and ac.getCar(idx) or nil
    if car and car.isConnected then
      table.insert(rows, { idx = idx, name = ac.getDriverName(idx), best = e.best, current = e.current, live = e.live })
    else
      board[idx] = nil
    end
  end
  table.sort(rows, function(a, b)
    if a.best ~= b.best then return a.best > b.best end
    return a.current > b.current
  end)

  local maxRows = 8
  local shown = math.min(#rows, maxRows)
  local myRank = 1
  for i, r in ipairs(rows) do if r.me then myRank = i end end
  local extraMe = myRank > maxRows

  local w = 300 * S
  local rowH = 26 * S
  local h = 38 * S + rowH * (shown + (extraMe and 1 or 0)) + 8 * S
  local x = tonumber(stored.boardX) or -1
  local y = tonumber(stored.boardY) or -1
  if x < 0 then x = screen.x - w - 40 * S end
  if y < 0 then y = screen.y * 0.18 - 24 * S end
  x, y = clamp(x, 0, screen.x - w), clamp(y, 0, screen.y - h)
  panelRects.board = { x = x, y = y, w = w, h = h }

  rect(x, y, x + w, y + h, C.panel, 10 * S)
  dragHint('board', x, y, w, h, S)
  -- header: little bar-chart icon + title
  for k = 0, 2 do
    local bh2 = (5 + k * 3) * S
    rect(x + 14 * S + k * 4 * S, y + 22 * S - bh2, x + 17 * S + k * 4 * S, y + 22 * S, C.yellow, 1)
  end
  text('Server Leaderboard', 13 * S, x + 32 * S, y + 9 * S, C.white, fontBold)
  local sub = 'BEST TODAY'
  text(sub, 10 * S, x + w - 12 * S - textW(sub, 10 * S, fontBold), y + 12 * S, C.grey, fontBold)

  local function row(i, r, ry)
    local bg = r.me and withA(C.yellow, 0.14) or (i % 2 == 1 and C.panel2 or nil)
    if bg then rect(x + 6 * S, ry, x + w - 6 * S, ry + rowH - 3 * S, bg, 5 * S) end
    local ty = ry + (rowH - 3 * S) / 2 - 13 * S * 0.62
    local rankC = i == 1 and C.yellow or C.grey
    text('#' .. i, 13 * S, x + 14 * S, ty, rankC, fontBold)
    local bestStr = fmt(r.best)
    local bw = textW(bestStr, 13 * S, fontBold)
    local liveW = 0
    if r.live and r.current > 0 then
      local liveStr = fmt(r.current)
      liveW = textW(liveStr, 11 * S, fontBold) + 20 * S
      local lx = x + w - 14 * S - bw - liveW
      local pulse = 0.55 + 0.45 * math.sin(clock * 6)
      ui.drawCircleFilled(vec2(lx + 4 * S, ty + 8 * S), 3.2 * S, withA(C.red, pulse))
      text(liveStr, 11 * S, lx + 12 * S, ty + 1.5 * S, C.grey, fontBold)
    end
    local nameMax = w - 14 * S - bw - liveW - 52 * S - 8 * S
    local name = utf8Cut(r.name or '?', 18)
    local ns = fit(name, 13 * S, nameMax, fontBold)
    text(name, ns, x + 48 * S, ty + (13 * S - ns) * 0.5, r.me and C.yellow or C.white, fontBold)
    text(bestStr, 13 * S, x + w - 14 * S - bw, ty, i == 1 and C.yellow or C.white, fontBold)
  end

  local base = y + 36 * S
  local seen = {}
  for i = 1, shown do
    local r = rows[i]
    local target = base + (i - 1) * rowH
    rowY[r.idx] = rowY[r.idx] and approach(rowY[r.idx], target, 10, dt) or target
    seen[r.idx] = true
    row(i, r, rowY[r.idx])
  end
  if extraMe then row(myRank, rows[myRank], base + shown * rowH) end
  for k in pairs(rowY) do if not seen[k] then rowY[k] = nil end end
end

function script.drawUI()
  local uiState = ac.getUI()
  local screen = uiState.windowSize
  local dt = uiState.dt
  local S = clamp(tonumber(stored.scale) or 1, 0.6, 2)

  ui.beginTransparentWindow('corsaOvertakeHud', vec2(0, 0), screen, true)
  panelRects = {}
  if stored.showHud then drawScorePanel(S, dt, screen) end
  if stored.showBoard then drawBoard(S, dt, screen) end
  if stored.showRecord then drawRecord(S, dt, screen) end
  drawMilestone(S, dt, screen)
  handleDrag(screen)
  ui.endTransparentWindow()
end

---------------------------------------------------------------------------
-- SETTINGS MENU (lightbulb menu in the CSP chat app)
---------------------------------------------------------------------------
ui.registerOnlineExtra(ui.Icons.CarFront, 'Corsa Overtake settings', nil, function()
  if ui.checkbox('Show score HUD', stored.showHud) then stored.showHud = not stored.showHud end
  if ui.checkbox('Show leaderboard', stored.showBoard) then stored.showBoard = not stored.showBoard end
  if ui.checkbox('Show score to beat', stored.showRecord) then stored.showRecord = not stored.showRecord end
  stored.scale = ui.slider('##corsaScale', tonumber(stored.scale) or 1, 0.6, 2, 'HUD size: %.2f')
  if ui.button('Reset HUD positions') then
    stored.scoreX, stored.scoreY, stored.boardX, stored.boardY = -1, -1, -1, -1
    stored.recX, stored.recY = -1, -1
  end
  if ui.button('Reset personal best') then stored.allTimeBest = 0 end
  ui.text('Tip: drag any panel with the mouse to move it.')
  local lm = lanes.state == 'ready' and ('loaded (' .. lanes.segs .. ' segments)') or lanes.state
  ui.text('Shoulder rule lane map: ' .. lm)
  if ui.checkbox('Show lane distance (for tuning)', stored.debugLanes) then stored.debugLanes = not stored.debugLanes end
end)

sendScore(true)
