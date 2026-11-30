-- Mines one unit from its cursor: a serpentine walk over the sector on the band's walk layer.

local geom = require("common.geom")
local log = require("common.log")

local miner = {}

local T, nav, service

miner.REPORT_EVERY = 16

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
  local col, row = geom.cellOffset(i, width(u))
  return { x = u.sector.x1 + col, y = u.band.walkY, z = u.sector.z1 + row }
end

function miner.cellOf(u, p)
  local s = u.sector
  if not p or p.y ~= u.band.walkY or p.x < s.x1 or p.x > s.x2 or p.z < s.z1 or p.z > s.z2 then return nil end
  return geom.cellIndex(p.x - s.x1, p.z - s.z1, width(u))
end

-- Direct first; then over the top layer or under the bottom layer of the band (6.4).
local function reach(u, i)
  local target = miner.cellPos(u, i)
  if geom.samePos(T.S.pose, target) then return true end
  local detours = { 0 }
  if u.band.digUp then detours[#detours + 1] = 1 end
  if u.band.digDown then detours[#detours + 1] = -1 end
  local last
  for _, dy in ipairs(detours) do
    local via = { x = target.x, y = target.y + dy, z = target.z }
    local ok, why, detail = nav.axis("y", via.y, IN_SECTOR)
    if ok then ok, why, detail = nav.goTo(via, "xz", IN_SECTOR) end
    if ok then ok, why, detail = nav.axis("y", target.y, IN_SECTOR) end
    if ok then return true end
    if FATAL[why] then return false, why, detail end
    last = detail or why
  end
  return false, "skip", last
end

local function digCell(u)
  local skipped = false
  local sides = {}
  if u.band.digUp then sides[#sides + 1] = "up" end
  if u.band.digDown then sides[#sides + 1] = "down" end
  for _, side in ipairs(sides) do
    local state, detail = nav.clear(side)
    if state == "no_tool" or state == "no_permission" then return "fatal", state, detail end
    if state ~= "clear" then skipped = true end
  end
  return skipped and "skipped" or "ok"
end

local function addSkip(u, i)
  local list = T.S.skipped
  list[#list + 1] = i
  log.warn("%s: cell %d skipped", u.unit, i)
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
    local why, detail
    ok, why, detail = nav.travel(entry, {
      sector = T.currentSector(),
      interrupt = function() return T.travelInterrupt(u) end,
    })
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
    local ok, rwhy, detail = reach(u, i)
    if ok then
      local res, code, d2 = digCell(u)
      if res == "fatal" then return "fault", T.codeFor(code), d2 end
      if res == "skipped" then addSkip(u, i) end
    elseif rwhy == "skip" then
      addSkip(u, i)
    else
      return "fault", T.codeFor(rwhy), detail or rwhy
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
