--[[
  CORSA OVERTAKE  v1.1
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
  setStatus('RUN STARTED', C.yellow, 2)
end

local function endRun(reason)
  if not run.active then return end
  local final = math.floor(run.score)
  local banked = reason == 'banked' or (reason == 'crash' and CFG.CRASH_BANKS_SCORE)
  run.active = false

  if reason == 'crash' then
    crashFlash = 1
    if banked then
      setStatus('CRASHED  ·  BANKED ' .. fmt(final), C.red, 4)
    else
      setStatus('CRASHED  ·  RUN LOST (' .. fmt(final) .. ')', C.red, 4)
    end
  else
    setStatus('RUN BANKED  ·  ' .. fmt(final), C.green, 4)
  end

  if banked and final > 0 then
    local newSession = final > sessionBest
    if newSession then sessionBest = final end
    if final > (tonumber(stored.allTimeBest) or 0) then
      stored.allTimeBest = final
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
  run.combo = run.combo + comboAdd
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
local fontReg = ui.DWriteFont('Bahnschrift')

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

-- drag & drop state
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
  ui.drawRect(vec2(x - 2, y - 2), vec2(x + w + 2, y + h + 2), withA(C.yellow, 0.7 * a), 8 * S)
  local hint = drag.panel == name and 'MOVING' or 'DRAG TO MOVE'
  text(hint, 13 * S, x + 2, y - 19 * S, withA(C.yellow, a), fontReg)
end

local function drawScorePanel(S, dt, screen)
  local w, h = 410 * S, 158 * S
  local x = tonumber(stored.scoreX) or -1
  local y = tonumber(stored.scoreY) or -1
  if x < 0 then x = 40 * S end
  if y < 0 then y = screen.y * 0.18 end
  x, y = clamp(x, 0, screen.x - w), clamp(y, 0, screen.y - h)
  panelRects.score = { x = x, y = y, w = w, h = h }

  -- crash flash
  if crashFlash > 0 then rect(x - 6 * S, y - 6 * S, x + w + 6 * S, y + h + 6 * S, withA(C.red, 0.45 * crashFlash), 14 * S) end

  -- panel
  rect(x, y, x + w, y + h, C.panel, 10 * S)
  rect(x, y, x + 6 * S, y + h, C.yellow, 3 * S)
  dragHint('score', x, y, w, h, S)

  local px = x + 22 * S
  -- header
  text('CORSA', 15 * S, px, y + 11 * S, C.yellow)
  text('OVERTAKE', 15 * S, px + textW('CORSA ', 15 * S), y + 11 * S, C.white, fontReg)
  local pb = 'PB ' .. fmt(tonumber(stored.allTimeBest) or 0)
  text(pb, 15 * S, x + w - 16 * S - textW(pb, 15 * S), y + 11 * S, C.grey)

  -- score (rolling + pulse)
  displayScore = approach(displayScore, run.score, 14, dt)
  if math.abs(displayScore - run.score) < 1 then displayScore = run.score end
  scorePulse = math.max(0, scorePulse - dt * 3)
  local scoreSize = (46 + 8 * scorePulse) * S
  local scoreStr = fmt(displayScore)
  text(scoreStr, scoreSize, px, y + 36 * S - 4 * scorePulse * S, run.active and C.white or C.grey)
  text('PTS', 14 * S, px + textW(scoreStr, scoreSize) + 8 * S, y + 36 * S + scoreSize - 26 * S, C.grey, fontReg)

  -- combo badge
  comboPulse = math.max(0, comboPulse - dt * 3)
  local cc = comboColor(run.combo)
  local comboStr = 'x' .. string.format('%.0f', math.floor(run.combo))
  local cs = (34 + 10 * comboPulse) * S
  local bw = 96 * S
  local bx, by = x + w - bw - 16 * S, y + 36 * S
  rect(bx, by, bx + bw, by + 56 * S, C.panel2, 8 * S)
  rect(bx, by, bx + bw, by + 3 * S, cc, 2 * S)
  local cw = textW(comboStr, cs)
  text(comboStr, cs, bx + (bw - cw) / 2, by + (56 * S - cs) / 2 - 2 * S, cc)
  -- combo timer bar
  local tFrac = run.active and sat(run.comboTimer / CFG.COMBO_TIME) or 0
  rect(bx, by + 60 * S, bx + bw, by + 64 * S, C.dark, 2 * S)
  if tFrac > 0 then rect(bx, by + 60 * S, bx + bw * tFrac, by + 64 * S, cc, 2 * S) end

  -- speed bar
  local player = ac.getCar(0)
  local speed = player and player.speedKmh or 0
  local barX1, barX2, barY = px, x + w - 16 * S, y + 116 * S
  local maxShown = 260
  rect(barX1, barY, barX2, barY + 6 * S, C.dark, 3 * S)
  local sFrac = sat(speed / maxShown)
  local okSpeed = speed >= CFG.MIN_SPEED
  rect(barX1, barY, barX1 + (barX2 - barX1) * sFrac, barY + 6 * S, okSpeed and C.yellow or C.red, 3 * S)
  local mX = barX1 + (barX2 - barX1) * (CFG.MIN_SPEED / maxShown)
  ui.drawLine(vec2(mX, barY - 3 * S), vec2(mX, barY + 9 * S), C.white, 2 * S)
  text(string.format('%d', math.floor(speed)) .. ' KM/H', 14 * S, barX1, barY + 11 * S, okSpeed and C.white or C.red)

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
  local lw = textW(line, 13 * S, fontReg)
  text(line, 13 * S, barX2 - lw, barY + 12 * S, lc, fontReg)
  status.t = math.max(0, status.t - dt)

  -- popups (right of the panel)
  local popX = x + w + 14 * S
  if popX + 300 * S > screen.x then popX = x - 314 * S end
  for i, p in ipairs(popups) do
    p.age = p.age + dt
    local a = sat(1 - (p.age - 2.2) / 0.6) * sat(p.age * 8)
    local slide = (1 - sat(p.age * 6)) * 30 * S
    local py = y + 6 * S + (i - 1) * 34 * S
    local size = (p.big and 26 or 21) * S
    local ptsStr = '+' .. fmt(p.points)
    if p.label == 'NEW PERSONAL BEST' or p.label == 'SESSION BEST' then ptsStr = fmt(p.points) end
    text(ptsStr, size, popX + slide, py, withA(p.color, a))
    text(p.label, 14 * S, popX + slide + textW(ptsStr, size) + 8 * S, py + size - 17 * S, withA(C.white, a * 0.9))
  end
  for i = #popups, 1, -1 do if popups[i].age > 2.8 then table.remove(popups, i) end end

  -- particles (from the combo badge)
  local ox, oy = bx + bw / 2, by + 28 * S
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
end

local function drawMilestone(S, dt, screen)
  if not milestone then return end
  milestone.age = milestone.age + dt
  local t = milestone.age
  if t > 2.2 then milestone = nil; return end
  local a = sat(t * 6) * sat((2.2 - t) / 0.5)
  local sc = 0.6 + 0.4 * easeOutBack(sat(t * 3))
  local size = 64 * S * sc
  local w1 = textW(milestone.text, size)
  local cx, cy = screen.x / 2, screen.y * 0.22
  text('MILESTONE', 16 * S, cx - textW('MILESTONE', 16 * S) / 2, cy - 22 * S, withA(C.yellow, a))
  text(milestone.text, size, cx - w1 / 2, cy, withA(C.white, a))
end

local function drawBoard(S, screen)
  -- collect connected drivers
  local rows = {}
  local sim = ac.getSim()
  local me = { idx = 0, name = ac.getDriverName(0), best = sessionBest, current = run.active and math.floor(run.score) or 0, live = run.active, me = true }
  table.insert(rows, me)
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
  local h = 44 * S + rowH * (shown + (extraMe and 1 or 0)) + 8 * S
  local x = tonumber(stored.boardX) or -1
  local y = tonumber(stored.boardY) or -1
  if x < 0 then x = screen.x - w - 40 * S end
  if y < 0 then y = screen.y * 0.18 end
  x, y = clamp(x, 0, screen.x - w), clamp(y, 0, screen.y - h)
  panelRects.board = { x = x, y = y, w = w, h = h }

  rect(x, y, x + w, y + h, C.panel, 10 * S)
  rect(x, y, x + w, y + 3 * S, C.yellow, 2 * S)
  dragHint('board', x, y, w, h, S)
  text('LEADERBOARD', 15 * S, x + 14 * S, y + 12 * S, C.yellow)
  local sub = 'SESSION BEST'
  text(sub, 13 * S, x + w - 14 * S - textW(sub, 13 * S, fontReg), y + 13 * S, C.grey, fontReg)

  local function row(i, r, ry)
    if r.me then rect(x + 6 * S, ry - 3 * S, x + w - 6 * S, ry + rowH - 4 * S, withA(C.yellow, 0.16), 4 * S) end
    local rankC = i == 1 and C.yellow or (r.me and C.white or C.grey)
    text(tostring(i), 16 * S, x + 14 * S, ry, rankC)
    local name = utf8Cut(r.name or '?', 16)
    text(name, 16 * S, x + 42 * S, ry, C.white, fontReg)
    local bestStr = fmt(r.best)
    text(bestStr, 16 * S, x + w - 14 * S - textW(bestStr, 16 * S), ry, i == 1 and C.yellow or C.white)
    if r.live and r.current > 0 then
      local liveStr = fmt(r.current)
      local lx = x + w - 14 * S - textW(bestStr, 16 * S) - 14 * S - textW(liveStr, 13 * S, fontReg)
      ui.drawCircleFilled(vec2(lx - 9 * S, ry + 10 * S), 3.5 * S, C.red)
      text(liveStr, 13 * S, lx, ry + 2 * S, C.grey, fontReg)
    end
  end

  local ry = y + 44 * S
  for i = 1, shown do
    row(i, rows[i], ry)
    ry = ry + rowH
  end
  if extraMe then row(myRank, rows[myRank], ry) end
end

function script.drawUI()
  local uiState = ac.getUI()
  local screen = uiState.windowSize
  local dt = uiState.dt
  local S = clamp(tonumber(stored.scale) or 1, 0.6, 2)

  ui.beginTransparentWindow('corsaOvertakeHud', vec2(0, 0), screen, true)
  panelRects = {}
  if stored.showHud then drawScorePanel(S, dt, screen) end
  if stored.showBoard then drawBoard(S, screen) end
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
