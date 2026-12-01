--[[
  CORSA OVERTAKE  v1.2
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
  BANK_DELAY         = 3,     -- seconds under MIN_SPEED before the run is banked
  CRASH_BANKS_SCORE  = false, -- false = a crash loses the whole run (No Hesi style)
  BASE_POINTS        = 10,    -- points for one plain overtake at combo 1x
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
  MILESTONES         = { 5000, 10000, 25000, 50000, 100000, 250000, 500000, 1000000 },
  CHAT_ON_BANK_MIN   = 2000,  -- post banked runs at or above this to the chat (0 = off)
  SCORETRACKER       = false, -- true = also send runs to ScoreTrackerPlugin (server plugin)
  -- Raw GitHub link to corsa_wordmark.png (upload it next to this script). Empty = text logo.
  LOGO_URL           = 'https://raw.githubusercontent.com/freered9855-sudo/corsa_overtake/refs/heads/main/corsa_wordmark.png',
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
}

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
}
local sessionBest = 0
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
  lap = 0,           -- idle lapping dot position on the ring (0..1)
}
local COMBO_TIERS = { 5, 10, 20, 30, 50, 75, 100 }

local function setStatus(text, color, seconds)
  status.text, status.color, status.t = text, color or C.grey, seconds or 3
end

local function addPopup(points, label, color, big)
  table.insert(popups, 1, { points = points, label = label, color = color or C.white, age = 0, big = big })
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
  ac.StructItem.key('corsaOvertake_v1'),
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
    if lastSent.best == sessionBest and lastSent.current == cur and lastSent.live == live then return end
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
  displayScore = 0
  fx.intro = 0
  setStatus('RUN STARTED', C.yellow, 2)
end

local function endRun(reason)
  if not run.active then return end
  local final = math.floor(run.score)
  local banked = reason == 'banked' or (reason == 'crash' and CFG.CRASH_BANKS_SCORE)
  run.active = false

  if reason == 'crash' then
    crashFlash = 1
    fx.shake = 1
    if final > 0 then fx.stamp = { text = banked and 'CRASHED' or 'RUN LOST', color = C.red, age = 0 } end
    if banked then
      setStatus('CRASHED  ·  BANKED ' .. fmt(final), C.red, 4)
    else
      setStatus('CRASHED  ·  RUN LOST (' .. fmt(final) .. ')', C.red, 4)
    end
  else
    setStatus('RUN BANKED  ·  ' .. fmt(final), C.green, 4)
    if final > 0 then fx.stamp = { text = 'BANKED', color = C.yellow, age = 0 } end
  end

  if banked and final > 0 then
    local newSession = final > sessionBest
    if newSession then sessionBest = final end
    if final > (tonumber(stored.allTimeBest) or 0) then
      stored.allTimeBest = final
      fx.pbPulse = 1
      addPopup(final, 'NEW PERSONAL BEST', C.yellow, true)
      burst(70, C.yellow)
    elseif newSession then
      addPopup(final, 'SESSION BEST', C.green, true)
    end
    if CFG.CHAT_ON_BANK_MIN > 0 and final >= CFG.CHAT_ON_BANK_MIN then
      ac.sendChatMessage('banked ' .. fmt(final) .. ' pts (x' .. string.format('%.1f', run.peakCombo) .. ' peak combo)')
    end
    if trackerEvent then
      trackerEvent({ Score = final, Multiplier = math.floor(run.peakCombo), Car = ac.getCarID(0) }, false, 255)
    end
  end

  run.score = 0
  run.combo = 1
  sendScore(true)
end

local function registerPass(kind, lat, speed, side)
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

  -- crash detection (any contact: wall or car)
  if run.active and player.collisionDepth > 0 and clock - run.startedAt > 0.5 then
    endRun('crash')
    crashCooldown = 2
  end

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
-- The Nordschleife emblem from the Corsa logo, as a path we can animate
---------------------------------------------------------------------------
local RING_PTS = {0.095,0.219,0.115,0.204,0.139,0.180,0.161,0.155,0.174,0.128,0.169,0.100,0.171,0.073,0.191,0.050,0.218,0.044,0.246,0.054,0.278,0.056,0.307,0.046,0.332,0.028,0.362,0.017,0.391,0.004,0.417,0.000,0.429,0.020,0.430,0.051,0.442,0.078,0.468,0.096,0.498,0.106,0.529,0.115,0.557,0.130,0.584,0.148,0.613,0.160,0.643,0.156,0.671,0.142,0.699,0.141,0.714,0.161,0.709,0.189,0.715,0.214,0.739,0.231,0.758,0.252,0.753,0.277,0.739,0.303,0.727,0.333,0.708,0.359,0.685,0.382,0.658,0.401,0.628,0.411,0.605,0.426,0.610,0.450,0.625,0.475,0.619,0.501,0.596,0.521,0.570,0.540,0.544,0.560,0.517,0.579,0.490,0.596,0.462,0.611,0.433,0.625,0.405,0.640,0.377,0.656,0.350,0.675,0.325,0.698,0.301,0.721,0.276,0.744,0.251,0.769,0.227,0.793,0.202,0.817,0.177,0.839,0.152,0.861,0.126,0.880,0.101,0.884,0.080,0.881,0.065,0.901,0.051,0.930,0.048,0.959,0.048,0.984,0.027,1.000,0.003,0.996,0.000,0.970,0.012,0.941,0.025,0.912,0.029,0.883,0.026,0.854,0.041,0.828,0.065,0.805,0.094,0.792,0.126,0.789,0.157,0.782,0.185,0.769,0.202,0.752,0.188,0.738,0.159,0.736,0.129,0.729,0.101,0.715,0.077,0.694,0.053,0.672,0.033,0.649,0.027,0.608,0.030,0.543,0.036,0.478,0.046,0.413,0.059,0.348,0.075,0.284,0.095,0.219}
local RING_ASPECT = 0.758
local RING_DOT = { 0.083, 0.860 }
local RING, RING_LEN = {}, {}
do
  local total = 0
  for i = 1, #RING_PTS, 2 do
    local p = { RING_PTS[i], RING_PTS[i + 1] }
    if #RING > 0 then
      local q = RING[#RING]
      total = total + math.sqrt((p[1] - q[1]) ^ 2 + (p[2] - q[2]) ^ 2)
    end
    RING[#RING + 1] = p
    RING_LEN[#RING_LEN + 1] = total
  end
  for i = 1, #RING_LEN do RING_LEN[i] = RING_LEN[i] / total end
end

local function ringAt(f)
  f = f % 1
  for i = 2, #RING do
    if RING_LEN[i] >= f then
      local a, b = RING[i - 1], RING[i]
      local t = (f - RING_LEN[i - 1]) / math.max(1e-6, RING_LEN[i] - RING_LEN[i - 1])
      return a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t
    end
  end
  return RING[#RING][1], RING[#RING][2]
end

-- draw the part of the ring between fractions f0..f1 (0..1), optionally scaled about its centre
local function drawRing(ox, oy, h, f0, f1, color, thick, scale)
  scale = scale or 1
  local cx, cy = ox + h * RING_ASPECT / 2, oy + h / 2
  local function P(px, py) return vec2(cx + (ox + px * h - cx) * scale, cy + (oy + py * h - cy) * scale) end
  if f1 - f0 <= 0.001 then return end
  local x, y = ringAt(f0)
  ui.pathLineTo(P(x, y))
  for i = 1, #RING do
    if RING_LEN[i] > f0 and RING_LEN[i] < f1 then ui.pathLineTo(P(RING[i][1], RING[i][2])) end
  end
  x, y = ringAt(math.min(f1, 0.99999))
  ui.pathLineTo(P(x, y))
  ui.pathStroke(color, false, thick)
end

local function ringHead(ox, oy, h, f, color, S)
  local x, y = ringAt(f)
  local p = vec2(ox + x * h, oy + y * h)
  ui.drawCircleFilled(p, 9 * S, withA(color, 0.22 * IA))
  ui.drawCircleFilled(p, 4.2 * S, A(color))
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
    if drag.panel == 'score' then stored.scoreX, stored.scoreY = nx, ny else stored.boardX, stored.boardY = nx, ny end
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
local function drawScorePanel(S, dt, screen)
  local w, h = 450 * S, 176 * S
  local x = tonumber(stored.scoreX) or -1
  local y = tonumber(stored.scoreY) or -1
  if x < 0 then x = 40 * S end
  if y < 0 then y = screen.y * 0.18 end
  x, y = clamp(x, 0, screen.x - w), clamp(y, 0, screen.y - h)
  panelRects.score = { x = x, y = y, w = w, h = h }

  local player = ac.getCar(0)
  local speed = player and player.speedKmh or 0

  -- crash shake
  fx.shake = math.max(0, fx.shake - dt * 1.8)
  x = x + math.sin(clock * 72) * 10 * S * fx.shake ^ 2
  fx.intro = fx.intro + dt
  IA = fx.intro < 1 and sat((fx.intro - 0.1) / 0.3) or 1

  -- red flash behind the panel on a crash
  if crashFlash > 0 then rect(x - 6 * S, y - 6 * S, x + w + 6 * S, y + h + 6 * S, withA(C.red, 0.45 * crashFlash), 8 * S) end

  -- panel body
  rect(x, y, x + w, y + h, C.panel, 4 * S)
  rect(x, y, x + 5 * S, y + h - 10 * S, C.yellow)
  dragHint('score', x, y, w, h, S)

  -----------------------------------------------------------------------
  -- Nordschleife emblem = combo timer
  local ringH = 118 * S
  local rx, ry = x + 22 * S, y + 18 * S
  drawRing(rx, ry, ringH, 0, 1, withA(C.yellow, 0.14), 2.2 * S)
  local rdx, rdy = ringAt(0)
  local cc = comboColor(run.combo)
  if crashFlash > 0 then
    drawRing(rx, ry, ringH, 0, 1, withA(C.red, crashFlash), 3.2 * S)
  elseif run.active then
    local drawOn = easeInOut(fx.intro / 0.8)
    local f = drawOn < 1 and drawOn or sat(run.comboTimer / CFG.COMBO_TIME)
    local rc = drawOn < 1 and C.yellow or cc
    if f > 0.002 then
      drawRing(rx, ry, ringH, 0, f, A(rc), 3.4 * S)
      ringHead(rx, ry, ringH, f, rc, S)
    end
  else
    -- idle: a dot laps the circuit, faster the faster you drive
    fx.lap = (fx.lap + dt * (0.05 + speed / 2500)) % 1
    local f0 = fx.lap - 0.07
    if f0 >= 0 then drawRing(rx, ry, ringH, f0, fx.lap, withA(C.yellow, 0.8), 3 * S)
    else
      drawRing(rx, ry, ringH, 1 + f0, 1, withA(C.yellow, 0.8), 3 * S)
      drawRing(rx, ry, ringH, 0, fx.lap, withA(C.yellow, 0.8), 3 * S)
    end
    local IAold = IA; IA = 1; ringHead(rx, ry, ringH, fx.lap, C.yellow, S); IA = IAold
  end
  -- start / finish dot
  ui.drawCircleFilled(vec2(rx + RING_DOT[1] * ringH, ry + RING_DOT[2] * ringH), 3.2 * S, C.white)
  -- echoes when the combo reaches a new tier
  for i = #fx.echoes, 1, -1 do
    local e = fx.echoes[i]
    e.age = e.age + dt
    if e.age > 0.7 then table.remove(fx.echoes, i)
    else
      local t = e.age / 0.7
      drawRing(rx, ry, ringH, 0, 1, withA(comboColor(e.tier), 0.8 * (1 - t)), 2.4 * S * (1 - t) + 0.5, 1 + easeOut(t) * 0.55)
    end
  end

  -----------------------------------------------------------------------
  local x0 = x + 128 * S
  local right = x + w - 16 * S

  -- header: logo · OVERTAKE · PB
  local lw = drawLogo(x0, y + 14 * S, 20 * S, IA)
  text('OVERTAKE', 13 * S, x0 + lw + 9 * S, y + 17 * S, A(C.grey), fontBold)
  fx.pbPulse = math.max(0, fx.pbPulse - dt * 0.8)
  local pb = 'PB ' .. fmt(tonumber(stored.allTimeBest) or 0)
  local pbS = (14 + 4 * fx.pbPulse) * S
  text(pb, pbS, right - textW(pb, pbS), y + 16 * S - 2 * fx.pbPulse * S, A(fx.pbPulse > 0 and C.yellow or C.grey))

  -- score
  displayScore = approach(displayScore, run.score, 14, dt)
  if math.abs(displayScore - run.score) < 1 then displayScore = run.score end
  scorePulse = math.max(0, scorePulse - dt * 3)
  local scoreSize = (50 + 8 * scorePulse) * S
  local scoreStr = fmt(displayScore)
  text(scoreStr, scoreSize, x0, y + 42 * S - 4 * scorePulse * S, A(run.active and C.white or C.grey), fontBlack)
  text('PTS', 14 * S, x0 + textW(scoreStr, scoreSize, fontBlack) + 6 * S, y + 42 * S + scoreSize - 27 * S, A(C.grey), fontBold)

  -- combo badge (slanted)
  comboPulse = math.max(0, comboPulse - dt * 3)
  local bw, bh, sk = 98 * S, 52 * S, 12 * S
  local bx, by = right - bw - sk, y + 44 * S
  para(bx, by, bx + bw, by + bh, sk, A(C.panel2))
  para(bx + sk * (1 - 4 * S / bh), by, bx + bw + sk * (1 - 4 * S / bh), by + 4 * S, sk * 4 * S / bh, A(cc))
  local comboStr = 'x' .. string.format('%d', math.floor(run.combo))
  local cs = (34 + 10 * comboPulse) * S
  local cw = textW(comboStr, cs, fontBlack)
  text(comboStr, cs, bx + sk / 2 + (bw - cw) / 2, by + (bh - cs * 1.2) / 2 + 2 * S, A(cc), fontBlack)
  text('COMBO', 11 * S, bx + bw - textW('COMBO', 11 * S, fontReg), by + bh + 3 * S, A(C.grey), fontReg)

  -- speed: slanted segments like shift lights
  local n, gap = 26, 3 * S
  local sy, sh = y + 116 * S, 10 * S
  local segW = (right - x0 - (n - 1) * gap) / n
  local lit = math.floor(sat(speed / 260) * n + 0.5)
  local okSpeed = speed >= CFG.MIN_SPEED
  for i = 0, n - 1 do
    local sx = x0 + i * (segW + gap)
    local col = C.dark
    if i < lit then col = okSpeed and (i >= n - 6 and C.white or C.yellow) or C.red end
    para(sx, sy, sx + segW, sy + sh, 3 * S, A(col))
  end
  local mX = x0 + (right - x0) * (CFG.MIN_SPEED / 260)
  ui.drawTriangleFilled(vec2(mX - 4 * S, sy + sh + 7 * S), vec2(mX + 4 * S, sy + sh + 7 * S), vec2(mX, sy + sh + 2 * S), A(C.white))
  text(string.format('%d', math.floor(speed)), 16 * S, x0, sy + sh + 6 * S, A(okSpeed and C.white or C.red), fontBlack)
  text('KM/H', 11 * S, x0 + textW(string.format('%d', math.floor(speed)), 16 * S, fontBlack) + 4 * S, sy + sh + 10 * S, A(C.grey), fontReg)

  -- status line
  local line, lc = '', C.grey
  if run.active and run.slowTimer > 0 then
    line = string.format('BELOW %d KM/H  ·  BANKING IN %.1fs', CFG.MIN_SPEED, math.max(0, CFG.BANK_DELAY - run.slowTimer))
    lc = C.orange
  elseif status.t > 0 then
    line, lc = status.text, status.color
  elseif not run.active then
    line = 'REACH ' .. CFG.MIN_SPEED .. ' KM/H TO START A RUN'
  else
    line = 'SESSION BEST ' .. fmt(sessionBest) .. '  ·  PASSES ' .. run.passes
  end
  local lw2 = textW(line, 13 * S, fontReg)
  text(line, 13 * S, right - lw2, sy + sh + 8 * S, A(lc), fontReg)
  status.t = math.max(0, status.t - dt)

  -- checkered strip along the bottom, rolling with your speed
  checkerOffset = checkerOffset + dt * speed / 3.6 * 3 * S
  checker(x, y + h - 10 * S, x + w, 5 * S, 2, run.active and 1 or 0.55)

  -- near-miss light streaks
  ui.pushClipRect(vec2(x, y), vec2(x + w, y + h), true)
  for i = #fx.streaks, 1, -1 do
    local s = fx.streaks[i]
    s.age = s.age + dt
    local t = s.age / 0.35
    if t > 1 then table.remove(fx.streaks, i)
    elseif t > 0 then
      local len = s.len * w * 0.6
      local sx1 = x + (t * 1.6 - 0.3) * w
      local sy1 = y + 10 * S + s.y * (h - 30 * S)
      ui.drawLine(vec2(sx1, sy1), vec2(sx1 - len, sy1 + len * 0.1), withA(C.yellow, 0.75 * (1 - t)), 2.2 * S)
    end
  end
  ui.popClipRect()

  -- intro wipe: a yellow slash sweeps across as a run starts
  if fx.intro < 0.5 then
    local t = easeInOut(fx.intro / 0.5)
    local wx = x - 40 * S + (w + 80 * S) * t
    ui.pushClipRect(vec2(x, y), vec2(x + w, y + h), true)
    para(wx, y, wx + 26 * S, y + h, 22 * S, withA(C.yellow, 0.95))
    ui.popClipRect()
  end

  -- big stamp: RUN LOST / BANKED / CRASHED
  if fx.stamp then
    local st = fx.stamp
    st.age = st.age + dt
    if st.age > 1.6 then fx.stamp = nil
    else
      local a = sat(st.age / 0.06) * sat((1.6 - st.age) / 0.3)
      local sc = 1.5 - 0.5 * easeOut(st.age / 0.18)
      local ts = 34 * S
      local tw = textW(st.text, ts, fontBlack)
      local cx, cy = x + w / 2 + 40 * S, y + h / 2 - 8 * S
      ui.beginScale()
      para(cx - tw / 2 - 22 * S, cy - 26 * S, cx + tw / 2 + 18 * S, cy + 26 * S, 14 * S, withA(st.color, 0.95 * a))
      text(st.text, ts, cx - tw / 2 + 2 * S, cy - ts * 0.62, withA(C.black, a), fontBlack)
      ui.endScale(sc)
    end
  end

  -- popups (right of the panel)
  local popX = x + w + 14 * S
  if popX + 300 * S > screen.x then popX = x - 314 * S end
  for i, p in ipairs(popups) do
    p.age = p.age + dt
    local a = sat(1 - (p.age - 2.2) / 0.6) * sat(p.age * 8)
    local slide = (1 - easeOut(p.age * 5)) * 40 * S
    local py = y + 6 * S + (i - 1) * 34 * S
    local size = (p.big and 26 or 21) * S
    local ptsStr = '+' .. fmt(p.points)
    if p.label == 'NEW PERSONAL BEST' or p.label == 'SESSION BEST' then ptsStr = fmt(p.points) end
    para(popX + slide, py + 3 * S, popX + slide + 5 * S, py + size + 1 * S, 4 * S, withA(p.color, a))
    text(ptsStr, size, popX + slide + 14 * S, py, withA(p.color, a), fontBlack)
    text(p.label, 14 * S, popX + slide + 22 * S + textW(ptsStr, size, fontBlack), py + size - 17 * S, withA(C.white, a * 0.9))
  end
  for i = #popups, 1, -1 do if popups[i].age > 2.8 then table.remove(popups, i) end end

  -- particles (from the combo badge)
  local ox, oy = bx + bw / 2, by + bh / 2
  for i = #particles, 1, -1 do
    local p = particles[i]
    p.life = p.life - dt
    if p.life <= 0 then
      table.remove(particles, i)
    else
      p.vy = p.vy + 260 * dt
      p.x, p.y = p.x + p.vx * dt, p.y + p.vy * dt
      local px1, py1 = ox + p.x * S, oy + p.y * S
      ui.drawLine(vec2(px1, py1), vec2(px1 - p.vx * 0.02 * S, py1 - p.vy * 0.02 * S), withA(p.color, sat(p.life * 2)), 2 * S)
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
  if t > 2.1 then milestone = nil; return end
  local inT, outT = easeOut(t / 0.32), easeInOut((t - 1.7) / 0.4)
  local bw, bh, sk = 560 * S, 96 * S, 30 * S
  local cx = screen.x / 2 + (1 - inT) * -(screen.x * 0.7) + outT * (screen.x * 0.7)
  local cy = screen.y * 0.1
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
  text('MILESTONE', 15 * S, x1 + sk + 26 * S, y1 + 10 * S, C.black, fontBold)
  local ns = 58 * S
  text(milestone.text, ns, x1 + sk * 0.5 + 24 * S, y1 + 24 * S, C.black, fontBlack)
  local nw = textW(milestone.text, ns, fontBlack)
  text('PTS', 18 * S, x1 + sk * 0.5 + 34 * S + nw, y1 + 24 * S + ns - 28 * S, C.black, fontBold)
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

  local w = 340 * S
  local rowH = 28 * S
  local h = 52 * S + rowH * (shown + (extraMe and 1 or 0)) + 14 * S
  local x = tonumber(stored.boardX) or -1
  local y = tonumber(stored.boardY) or -1
  if x < 0 then x = screen.x - w - 40 * S end
  if y < 0 then y = screen.y * 0.18 end
  x, y = clamp(x, 0, screen.x - w), clamp(y, 0, screen.y - h)
  panelRects.board = { x = x, y = y, w = w, h = h }

  rect(x, y, x + w, y + h, C.panel, 4 * S)
  rect(x, y, x + w, y + 4 * S, C.yellow)
  dragHint('board', x, y, w, h, S)
  -- header: mini emblem + title
  local eh = 30 * S
  drawRing(x + 14 * S, y + 12 * S, eh, 0, 1, C.yellow, 1.8 * S)
  text('LEADERBOARD', 17 * S, x + 14 * S + eh * RING_ASPECT + 10 * S, y + 17 * S, C.white, fontBlack)
  local sub = 'SESSION BEST'
  text(sub, 12 * S, x + w - 14 * S - textW(sub, 12 * S, fontReg), y + 20 * S, C.grey, fontReg)

  local function row(i, r, ry)
    if r.me then para(x + 6 * S, ry - 3 * S, x + w - 12 * S, ry + rowH - 4 * S, 6 * S, withA(C.yellow, 0.16)) end
    local rankC = i == 1 and C.yellow or (r.me and C.white or C.grey)
    text(tostring(i), 16 * S, x + 16 * S, ry, rankC, fontBlack)
    text(utf8Cut(r.name or '?', 16), 16 * S, x + 44 * S, ry, C.white, fontReg)
    local bestStr = fmt(r.best)
    text(bestStr, 16 * S, x + w - 16 * S - textW(bestStr, 16 * S, fontBlack), ry, i == 1 and C.yellow or C.white, fontBlack)
    if r.live and r.current > 0 then
      local liveStr = fmt(r.current)
      local lx = x + w - 16 * S - textW(bestStr, 16 * S, fontBlack) - 14 * S - textW(liveStr, 13 * S, fontReg)
      local pulse = 0.55 + 0.45 * math.sin(clock * 6)
      ui.drawCircleFilled(vec2(lx - 9 * S, ry + 10 * S), 3.5 * S, withA(C.red, pulse))
      text(liveStr, 13 * S, lx, ry + 2 * S, C.grey, fontReg)
    end
  end

  -- rows glide to their new place when the order changes
  local base = y + 52 * S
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
  stored.scale = ui.slider('##corsaScale', tonumber(stored.scale) or 1, 0.6, 2, 'HUD size: %.2f')
  if ui.button('Reset HUD positions') then
    stored.scoreX, stored.scoreY, stored.boardX, stored.boardY = -1, -1, -1, -1
  end
  if ui.button('Reset personal best') then stored.allTimeBest = 0 end
  ui.text('Tip: drag either panel with the mouse to move it.')
end)

sendScore(true)
