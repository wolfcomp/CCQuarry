-- Mines one unit from its cursor: a serpentine walk over the sector on the band's walk layer.

local geom = require("common.geom")
local log = require("common.log")
local locate = require("turtle.locate")

local miner = {}

local T, nav, service

miner.REPORT_EVERY = 16
miner.POSITION_TRIES = 3

local FATAL = { no_fuel = true, no_tool = true, no_permission = true, stuck = true }

-- A turtle inside its own sector is alone (sector exclusivity), so it waits for a stray
-- turtle until the stuck limit instead of rerouting.
local IN_SECTOR = { maxTries = math.huge }

function miner.init(rt, navModule, serviceModule)
  T, nav, service = rt, navModule, serviceModule
end

local function width(u)
  return u.sector.x2 - u.sector.x1 + 1
end

function miner.cellPos(u, i)
  local col, row = geom.walkOffset(i, width(u), u.cells, u.band.reverse)
  return { x = u.sector.x1 + col, y = u.band.walkY, z = u.sector.z1 + row }
end

function miner.cellOf(u, p)
  local s = u.sector
  if not p or p.y ~= u.band.walkY or p.x < s.x1 or p.x > s.x2 or p.z < s.z1 or p.z > s.z2 then return nil end
  return geom.walkIndex(p.x - s.x1, p.z - s.z1, width(u), u.cells, u.band.reverse)
end

-- Bedrock is up to 5 layers thick and has no fixed shape, so the walk layer can be in it.
miner.BEDROCK_LIFT = 5

-- Direct first; then over the top layer or under the bottom layer of the band (6.4). After
-- bedrock, also over the mined layers above the band, but not above the region top.
local function reach(u, i)
  local target = miner.cellPos(u, i)
  if geom.samePos(T.S.pose, target) then return true end
  local detours = { 0 }
  if u.band.digUp then detours[#detours + 1] = 1 end
  if u.band.digDown then detours[#detours + 1] = -1 end
  local last, bedrock
  local n = 1
  while detours[n] do
    local via = { x = target.x, y = target.y + detours[n], z = target.z }
    local ok, why, detail = nav.toLayer(u.sector, via.y, IN_SECTOR)
    if ok then ok, why, detail = nav.goTo(via, "xz", IN_SECTOR) end
    if ok then ok, why, detail = nav.axis("y", target.y, IN_SECTOR) end
    if ok then return true end
    if FATAL[why] then return false, why, detail end
    if why == "bedrock" then
      -- The blocks under bedrock are out of reach, so the cell is done where the turtle stops.
      local p = T.S.pose
      if p.x == target.x and p.z == target.z then
        if p.y >= u.band.bottom and p.y <= u.band.top then return true end
        return false, "bedrock", detail
      end
      if not bedrock then
        for dy = u.band.top - target.y + 1, miner.BEDROCK_LIFT do
          if target.y + dy <= u.regionTop then detours[#detours + 1] = dy end
        end
      end
      bedrock = true
    end
    last = detail or why
    n = n + 1
  end
  return false, bedrock and "bedrock" or "skipped", last
end

-- Bedrock can stop the turtle above or below the walk layer, so the sides come from the pose.
-- Returns "ok", "skipped", "no_tool" or "no_permission".
local function digCell(u)
  local skipped = false
  local y = T.S.pose.y
  local sides = {}
  if y < u.band.top then sides[#sides + 1] = "up" end
  if y > u.band.bottom then sides[#sides + 1] = "down" end
  for _, side in ipairs(sides) do
    local state, detail = nav.clear(side)
    if state == "no_tool" or state == "no_permission" then return state, detail end
    if state ~= "clear" and state ~= "bedrock" then skipped = true end
  end
  return skipped and "skipped" or "ok"
end

local function addSkip(u, i)
  local list = T.S.skipped
  list[#list + 1] = i
  log.warn("%s: cell %d skipped", u.unit, i)
end

-- The journal pose drifts when a move is counted wrong, and in a large region the turtle then
-- digs in the sector of another turtle. Two GPS fixes must agree before they replace the pose,
-- because a bad fix must not move a turtle that is in the correct cell.
local function checkPosition(u, where)
  local fix = locate.gps()
  if not fix then
    log.warn("%s: no GPS fix %s, the journal pose stays", u.unit, where)
    return true
  end
  local p = T.S.pose
  if geom.samePos(p, fix) then return true end
  local again = locate.gps()
  if not (again and geom.samePos(fix, again)) then
    log.warn("%s: GPS fixes %s do not agree, the journal pose stays", u.unit, where)
    return true
  end
  log.warn("%s: journal pose %d %d %d %s, GPS %d %d %d: GPS wins", u.unit, p.x, p.y, p.z, where, fix.x, fix.y, fix.z)
  p.x, p.y, p.z = fix.x, fix.y, fix.z
  T.save()
  return false
end

local function travelChecked(u, target, where)
  for try = 1, miner.POSITION_TRIES do
    local ok, why, detail = nav.travel(target, {
      sector = T.currentSector(),
      interrupt = function() return T.travelInterrupt(u) end,
    })
    -- Bedrock can block the shaft above the walk layer. Inside the sector, reach() goes over it.
    local onBedrock = why == "bedrock" and geom.inRect(T.S.pose.x, T.S.pose.z, u.sector)
    if not ok and not onBedrock then return false, why, detail end
    if checkPosition(u, where) then return true end
    if try == 2 then
      -- A second miss after a fresh route points at a wrong facing, which turns every move.
      T.S.pose.facing = nil
      T.save()
      if not locate.facing(T, nav) then return false, "stuck", "facing check failed after a GPS correction" end
    end
  end
  return false, "stuck", "GPS and the journal pose still disagree " .. where
end

-- Returns "done", an interrupt reason ("revoked", "release", "recall", "move", "selfpark"),
-- or "fault" with a fault code and message.
function miner.run(u)
  local S = T.S
  if not miner.cellOf(u, S.pose) then
    T.setState("TRAVEL")
    local entry = miner.cellPos(u, 0)
    local ok, code, msg = service.ensureTravelFuel(u, service.routeCost(S.pose, entry))
    if not ok then return "fault", code, msg end
    local lanes = S.siteCfg and S.siteCfg.lanes
    local inSector = lanes and geom.inRect(S.pose.x, S.pose.z, u.sector) and S.pose.y < lanes.T
    local why, detail
    -- The check above the shaft comes before any dig into the region.
    if lanes and not inSector then
      ok, why, detail = travelChecked(u, { x = entry.x, y = lanes.T, z = entry.z }, "above the sector")
    end
    if ok then ok, why, detail = travelChecked(u, entry, "at the sector entry") end
    if not ok then
      if T.INTERRUPTS[why] then return why end
      return "fault", T.codeFor(why), detail or why
    end
  end
  T.setState("MINE")

  local sinceReport = 0
  while u.cursor < u.cells do
    local why = T.checkpoint(u)
    if why then return why end

    local unload, refuel = service.needs(u)
    if unload or refuel then
      local ok, code, msg = service.run(u, geom.copy(S.pose))
      T.setState("MINE")
      if not ok and code ~= "interrupted" then return "fault", code, msg end
      if not ok then
        why = T.checkpoint(u)
        if why then return why end
      end
    end

    local i = u.cursor
    local ok, res, detail = reach(u, i)
    if ok then res, detail = digCell(u) end
    -- The operator cannot clear bedrock, so a cell in bedrock is never a skipped cell.
    if res == "skipped" then
      addSkip(u, i)
    elseif res ~= "ok" and res ~= "bedrock" then
      return "fault", T.codeFor(res), detail or res
    end
    service.dropJunk(u.band.digDown)
    u.cursor = i + 1
    T.save()

    sinceReport = sinceReport + 1
    if sinceReport >= miner.REPORT_EVERY then
      sinceReport = 0
      if T.progress(u) == "revoked" then return "revoked" end
    end
  end
  return "done"
end

return miner
