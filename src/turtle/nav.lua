-- Pose tracking, journaled moves, digging rules, lane routing and collision backoff.

local geom = require("common.geom")
local log = require("common.log")

local nav = {}

local T

local MOVE = { forward = turtle.forward, up = turtle.up, down = turtle.down, back = turtle.back }
local DETECT = { forward = turtle.detect, up = turtle.detectUp, down = turtle.detectDown }
local INSPECT = { forward = turtle.inspect, up = turtle.inspectUp, down = turtle.inspectDown }
local DIG = { forward = turtle.dig, up = turtle.digUp, down = turtle.digDown }
local ATTACK = { forward = turtle.attack, up = turtle.attackUp, down = turtle.attackDown }

local TURTLES = { ["computercraft:turtle_normal"] = true, ["computercraft:turtle_advanced"] = true }
local BEDROCK = "minecraft:bedrock"

nav.STUCK_SECONDS = 60
nav.BLOCKED_TRIES = 10
nav.REPORT_AFTER = 3

nav.dug = 0

function nav.init(rt)
  T = rt
end

local function pose() return T.S.pose end

local function compile(globs)
  local list = {}
  for _, p in ipairs(globs) do
    list[#list + 1] = "^" .. p:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0"):gsub("%*", ".*") .. "$"
  end
  return list
end

local function patterns()
  if not T.protectPatterns then
    T.protectPatterns = compile((T.S.siteCfg and T.S.siteCfg.protect) or T.defaultProtect or {})
  end
  return T.protectPatterns
end

local function orePatterns()
  if not T.orePatterns then T.orePatterns = compile((T.S.siteCfg and T.S.siteCfg.playerOres) or {}) end
  return T.orePatterns
end

local function matchesAny(list, name)
  for _, pat in ipairs(list) do
    if name:match(pat) then return true end
  end
  return false
end

function nav.isTurtle(name)
  return TURTLES[name] == true
end

-- The turtle's own ender chest is the only protected block it may dig, and only while the
-- service journal says it placed it.
function nav.isProtected(name)
  return matchesAny(patterns(), name)
end

function nav.isPlayerOre(name)
  return matchesAny(orePatterns(), name)
end

local DIR_DY = { up = 1, down = -1 }

-- Returns the block position, or nil when the facing is not known yet (facing check at boot).
local function blockAt(dir)
  local p = pose()
  if not p or not p.x then return nil end
  if DIR_DY[dir] then return { x = p.x, y = p.y + DIR_DY[dir], z = p.z } end
  if p.facing == nil then return nil end
  return geom.ahead(p, p.facing)
end

-- The list waits in the state file until a PROGRESS, UNIT_DONE or FAULT reply arrives.
local function noteOre(at, name)
  local list = T.S.ores
  for _, o in ipairs(list) do
    if o.x == at.x and o.y == at.y and o.z == at.z then return end
  end
  list[#list + 1] = { x = at.x, y = at.y, z = at.z, name = name }
  log.info("player ore %s at %d %d %d left in place", name, at.x, at.y, at.z)
  T.save()
end

function nav.fuel()
  local f = turtle.getFuelLevel()
  if f == "unlimited" then return math.huge end
  return f
end

-- Pause holds the turtle between two moves; updates and reboots still run while it waits.
function nav.safePoint()
  while T.ctl.paused do
    T.idleChecks()
    if not T.ctl.paused then break end
    os.pullEvent()
  end
end

-- Returns "clear", "turtle", "protected", "player_ore", "bedrock", "undiggable", "no_tool" or
-- "no_permission".
function nav.clear(dir)
  for i = 1, 32 do
    if not DETECT[dir]() then return "clear" end
    local present, info = INSPECT[dir]()
    if present then
      if nav.isTurtle(info.name) then return "turtle" end
      if nav.isProtected(info.name) then return "protected", info.name end
      if nav.isPlayerOre(info.name) then
        local at = blockAt(dir)
        if not at then return "player_ore", info.name end
        noteOre(at, info.name)
        return "player_ore", ("%s at %d %d %d"):format(info.name, at.x, at.y, at.z)
      end
      if info.name == BEDROCK then return "bedrock", info.name end
    end
    local ok, err = DIG[dir]()
    if ok then
      nav.dug = nav.dug + 1
      -- Falling gravel and sand refill the cell a moment later.
      if i > 1 then sleep(0.2) end
    else
      err = tostring(err)
      if err:find("[Nn]o tool") then return "no_tool", err end
      if err:find("protected") then return "no_permission", present and info.name or err end
      if err:find("Nothing to dig") then return "clear" end
      return "undiggable", present and info.name or err
    end
  end
  return "clear"
end

local function applyMove(p, dir)
  local n = geom.copy(p)
  if dir == "up" then
    n.y = n.y + 1
  elseif dir == "down" then
    n.y = n.y - 1
  else
    local d = geom.DIRS[n.facing]
    local s = dir == "back" and -1 or 1
    n.x = n.x + d.x * s
    n.z = n.z + d.z * s
  end
  return n
end

-- One journaled move. A successful move always costs exactly 1 fuel, which is how a reboot
-- between the move and the save finds out whether it happened.
local function rawMove(dir)
  local S = T.S
  S.pending = { op = dir, fuelBefore = turtle.getFuelLevel(), from = geom.copy(S.pose) }
  T.save()
  local ok, err = MOVE[dir]()
  if ok then S.pose = applyMove(S.pose, dir) end
  S.pending = nil
  T.save()
  return ok, err
end

function nav.recover()
  local S = T.S
  local p = S.pending
  if not p then return end
  if p.op == "forward" or p.op == "up" or p.op == "down" or p.op == "back" then
    local fuel = turtle.getFuelLevel()
    if fuel ~= "unlimited" and p.fuelBefore ~= "unlimited" and p.from then
      if fuel == p.fuelBefore - 1 then
        S.pose = applyMove(p.from, p.op)
      else
        S.pose = geom.copy(p.from)
      end
    end
  else
    -- Turns cost no fuel, so the facing check after boot settles a pending turn.
    if S.pose then S.pose.facing = nil end
  end
  S.pending = nil
  T.save()
end

function nav.turn(right)
  local S = T.S
  S.pending = { op = "turn" }
  T.save()
  if right then turtle.turnRight() else turtle.turnLeft() end
  if S.pose.facing then
    S.pose.facing = right and geom.right(S.pose.facing) or geom.left(S.pose.facing)
  end
  S.pending = nil
  T.save()
end

function nav.face(f)
  for _, t in ipairs(geom.turns(pose().facing, f)) do nav.turn(t == "right") end
end

-- Returns true, or false and a reason. opts.maxTries (default BLOCKED_TRIES) bounds waits
-- for another turtle; opts.noDig never digs.
function nav.move(dir, opts)
  opts = opts or {}
  nav.safePoint()
  local start = os.clock()
  local tries = 0
  while true do
    if nav.fuel() < 1 then return false, "no_fuel" end
    local state, detail = "clear", nil
    if opts.noDig then
      if DETECT[dir] and DETECT[dir]() then state = "undiggable" end
    elseif dir ~= "back" then
      state, detail = nav.clear(dir)
    end
    if state == "turtle" then
      tries = tries + 1
      if tries == nav.REPORT_AFTER and T.onBlocked then T.onBlocked(dir) end
      if os.clock() - start > nav.STUCK_SECONDS then return false, "stuck" end
      if tries >= (opts.maxTries or nav.BLOCKED_TRIES) then return false, "blocked" end
      sleep(0.5 + math.random() * 1.5)
      if T.ctl.yield and T.doYield then
        T.doYield()
        return false, "blocked"
      end
    elseif state == "clear" then
      local ok, err = rawMove(dir)
      if ok then return true end
      err = tostring(err)
      if err:find("fuel") then return false, "no_fuel" end
      -- An unloaded chunk or the world edge never clears, so waiting would not help.
      if err:find("world") then return false, "unloaded", err end
      -- Mobs and dropped entities block moves without a block in the way.
      if ATTACK[dir] then ATTACK[dir]() end
      tries = tries + 1
      if os.clock() - start > nav.STUCK_SECONDS then return false, "stuck" end
      if opts.noDig and tries >= 3 then return false, "undiggable" end
      sleep(0.3)
    else
      return false, state, detail
    end
  end
end

function nav.forward(opts) return nav.move("forward", opts) end
function nav.up(opts) return nav.move("up", opts) end
function nav.down(opts) return nav.move("down", opts) end

function nav.back()
  return nav.move("back", { noDig = true })
end

-- Moves along one axis to the target coordinate.
function nav.axis(axis, value, opts)
  local p = pose()
  if axis == "y" then
    while p.y ~= value do
      local ok, why, detail = nav.move(value > p.y and "up" or "down", opts)
      if not ok then return false, why, detail end
      p = pose()
    end
    return true
  end
  local delta = value - p[axis]
  if delta == 0 then return true end
  local f = axis == "x" and (delta > 0 and 3 or 1) or (delta > 0 and 0 or 2)
  nav.face(f)
  while pose()[axis] ~= value do
    if opts and opts.interrupt then
      local why = opts.interrupt()
      if why then return false, why end
    end
    local ok, why, detail = nav.move("forward", opts)
    if not ok then return false, why, detail end
  end
  return true
end

-- order is a string of axes, for example "xzy".
function nav.goTo(target, order, opts)
  for axis in (order or "xzy"):gmatch(".") do
    local ok, why, detail = nav.axis(axis, target[axis], opts)
    if not ok then return false, why, detail end
  end
  return true
end

local function inRect(p, r)
  return r and p.x >= r.x1 and p.x <= r.x2 and p.z >= r.z1 and p.z <= r.z2
end

-- A block that stays in the walk layer can stand between the turtle and the shaft. The layers
-- above the walk layer up to the region top are mined. The layer below can be outside the
-- region, so do not use it. Bedrock can be more than one layer high.
local LEFT_IN_PLACE = { protected = true, player_ore = true, undiggable = true, bedrock = true }

nav.CLIMB_STEPS = 64

local function column(p) return p.x .. "," .. p.z end

-- Bedrock can hang over the turtle. The turtle then searches the layer inside the rect for a
-- column that is open above, and backs up from dead ends.
local function climbOne(rect, opts)
  local seen, trail = {}, {}
  for _ = 1, nav.CLIMB_STEPS do
    local ok, why, detail = nav.move("up", opts)
    if ok or not LEFT_IN_PLACE[why] then return ok, why, detail end
    local p = geom.copy(pose())
    seen[column(p)] = true
    local stepped = false
    for f = 0, 3 do
      local a = geom.ahead(p, f)
      if inRect(a, rect) and not seen[column(a)] then
        seen[column(a)] = true
        nav.face(f)
        if nav.forward(opts) then
          trail[#trail + 1] = p
          stepped = true
          break
        end
      end
    end
    if not stepped then
      local back = table.remove(trail)
      if not back then return false, why, detail end
      ok, why, detail = nav.goTo(back, "xz", opts)
      if not ok then return false, why, detail end
    end
  end
  return false, "stuck", "no open column above"
end

-- Moves to layer y. On the way up, the turtle steps aside inside the rect under bedrock.
function nav.toLayer(rect, y, opts)
  while pose().y < y do
    local ok, why, detail = climbOne(rect, opts)
    if not ok then return false, why, detail end
  end
  return nav.axis("y", y, opts)
end

local function toShaft(sector, opts)
  local top = math.max(pose().y + 1, sector.top or pose().y + 1)
  while true do
    local ok, why, detail = nav.goTo({ x = sector.x1, y = pose().y, z = sector.z1 }, "xz", opts)
    if ok or not LEFT_IN_PLACE[why] or pose().y >= top then return ok, why, detail end
    ok, why, detail = climbOne(sector, opts)
    if not ok then return false, why, detail end
  end
end

-- Bedrock can also be in the shaft column above the turtle. Under the region top, the turtle
-- climbs beside it and comes back to the shaft.
local function upShaft(sector, y, opts)
  local top = sector.top or pose().y
  while true do
    local ok, why, detail = toShaft(sector, opts)
    if not ok then return false, why, detail end
    ok, why, detail = nav.axis("y", y, opts)
    if ok or not LEFT_IN_PLACE[why] or pose().y >= top then return ok, why, detail end
    ok, why, detail = climbOne(sector, opts)
    if not ok then return false, why, detail end
  end
end

-- Lane routing (7.1): up or down to the X layer for the direction, along X, to the Z layer,
-- along Z, then vertical to the target. opts.sector is the sector the turtle stands in; it
-- leaves through that sector's shaft at the min corner. opts.interrupt can stop the trip.
local function laneTrip(target, opts)
  local lanes = T.S.siteCfg and T.S.siteCfg.lanes
  local p = pose()
  local sector = opts.sector

  if sector and inRect(p, sector) and p.y <= (sector.top or p.y) + 1 then
    if inRect(target, sector) and target.y <= (sector.top or target.y) + 1 then
      -- A reversed band starts under the cell where the band above stops. The way through the
      -- shaft would dig a tunnel across the unmined walk layer to that cell.
      if p.x == target.x and p.z == target.z and target.y < p.y then
        local ok, why, detail = nav.axis("y", target.y, opts)
        if ok or why == "bedrock" or not LEFT_IN_PLACE[why] then return ok, why, detail end
      end
      -- Same sector, forward band: the walk layer is mined up to the cursor, and X then Z from
      -- the shaft only crosses mined cells.
      local ok, why, detail = toShaft(sector, opts)
      if not ok then return false, why, detail end
      ok, why, detail = nav.axis("y", target.y, opts)
      if not ok then return false, why, detail end
      return nav.goTo(target, "xz", opts)
    end
    if lanes and p.y < lanes.T then
      local ok, why, detail = upShaft(sector, lanes.T, opts)
      if not ok then return false, why, detail end
    end
  end

  if not lanes then return nav.goTo(target, "yxz", opts) end

  p = pose()
  if p.x ~= target.x then
    local layer = target.x > p.x and lanes.L0 or lanes.L1
    local ok, why, detail = nav.axis("y", layer, opts)
    if not ok then return false, why, detail end
    ok, why, detail = nav.axis("x", target.x, opts)
    if not ok then return false, why, detail end
  end
  p = pose()
  if p.z ~= target.z then
    local layer = target.z > p.z and lanes.L2 or lanes.L3
    local ok, why, detail = nav.axis("y", layer, opts)
    if not ok then return false, why, detail end
    ok, why, detail = nav.axis("z", target.z, opts)
    if not ok then return false, why, detail end
  end
  return nav.axis("y", target.y, opts)
end

-- After 10 tries against another turtle, step back one cell and plan a fresh route; after
-- 60 s in total, give up with "stuck".
function nav.travel(target, opts)
  opts = opts or {}
  local start = os.clock()
  while true do
    local ok, why, detail = laneTrip(target, opts)
    if ok then return true end
    if why ~= "blocked" then return false, why, detail end
    if os.clock() - start > nav.STUCK_SECONDS then return false, "stuck" end
    if not nav.back() then nav.up() end
    sleep(math.random() * 2)
    if opts.sector and not inRect(pose(), opts.sector) then opts.sector = nil end
  end
end

-- YIELD: "park" climbs to the Park layer, "aside" steps out sideways.
function nav.yield(move)
  local lanes = T.S.siteCfg and T.S.siteCfg.lanes
  if move == "park" and lanes and pose().y < lanes.park then
    log.info("yield: up to the park layer")
    return nav.axis("y", lanes.park, { maxTries = 3 })
  end
  for _, right in ipairs({ true, false }) do
    nav.turn(right)
    if nav.forward({ maxTries = 2 }) then return true end
    nav.turn(not right)
  end
  return nav.up({ maxTries = 2 })
end

return nav
