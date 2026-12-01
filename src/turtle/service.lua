-- Unload and refuel: in place with two ender chests, or at a dock as a fallback.

local geom = require("common.geom")
local log = require("common.log")

local service = {}

local T, nav, net

local CHEST = "enderstorage:ender_chest"
local FUEL_ITEMS = { ["minecraft:coal"] = true, ["minecraft:charcoal"] = true, ["minecraft:coal_block"] = true }
local MINING_SLOTS = 14

service.STORAGE_RETRY = 60
service.DOCK_RETRY = 30
service.MOVE_FUEL = 2000

local SIDES = {
  up = {
    place = turtle.placeUp, drop = turtle.dropUp, suck = turtle.suckUp, dig = turtle.digUp,
    inspect = turtle.inspectUp, detect = turtle.detectUp,
  },
  down = {
    place = turtle.placeDown, drop = turtle.dropDown, suck = turtle.suckDown, dig = turtle.digDown,
    inspect = turtle.inspectDown, detect = turtle.detectDown,
  },
}

function service.init(rt, navModule, netModule)
  T, nav, net = rt, navModule, netModule
end

local function cfg()
  return T.S.siteCfg or {}
end

local function slots()
  local e = cfg().enderChests or {}
  return e.outputSlot or 15, e.fuelSlot or 16
end

function service.freeSlots()
  local n = 0
  for i = 1, MINING_SLOTS do
    if turtle.getItemCount(i) == 0 then n = n + 1 end
  end
  return n
end

local function isChest(slot)
  local d = turtle.getItemDetail(slot)
  return d ~= nil and d.name == CHEST
end

function service.hasChests()
  local out, fuel = slots()
  return isChest(out) and isChest(fuel)
end

local function fuelLimit()
  local l = turtle.getFuelLimit()
  if l == "unlimited" then return math.huge end
  return l
end

-- Refuel target (8.5): enough for the unit twice over plus the reserve, never above the limit.
function service.target(estimate)
  local reserve = cfg().fuelReserve or 200
  return math.min(fuelLimit(), (estimate or 1000) * 2 + reserve)
end

function service.estimate(unit)
  if not unit then return 1000 end
  local s = unit.sector
  local cells = (unit.cells or 64) - (unit.cursor or 0)
  local lanes = cfg().lanes
  local depth = lanes and math.max(0, lanes.T - unit.band.walkY) or 64
  return cells + depth * 2 + 2 * ((s.x2 - s.x1 + 1) + (s.z2 - s.z1 + 1)) + 50
end

function service.routeCost(from, to)
  local lanes = cfg().lanes
  if not lanes then return geom.manhattan(from, to) end
  return math.abs(lanes.park - from.y) + math.abs(from.x - to.x) + math.abs(from.z - to.z) + math.abs(lanes.park - to.y)
end

function service.needs(unit)
  local unload = service.freeSlots() < (cfg().minFreeSlots or 1)
  local fuel = nav.fuel()
  if service.hasChests() then
    return unload, fuel < (cfg().refuelAt or 500)
  end
  local dock = cfg().docks and cfg().docks[1]
  if dock then
    return unload, fuel < service.routeCost(T.S.pose, dock) + (cfg().fuelReserve or 200)
  end
  return unload, false
end

-- Burns mined coal first when autoRefuel is on, so the fuel frequency lasts longer.
function service.burnMined(target)
  if cfg().autoRefuel == false then return end
  for i = 1, MINING_SLOTS do
    if nav.fuel() >= target then return end
    local d = turtle.getItemDetail(i)
    if d and FUEL_ITEMS[d.name] then
      turtle.select(i)
      while nav.fuel() < target and turtle.getItemCount(i) > 0 do
        if not turtle.refuel(1) then break end
      end
    end
  end
  turtle.select(1)
end

local function dropJunkNames()
  local set = {}
  for _, name in ipairs(cfg().junk or {}) do set[name] = true end
  return set
end

function service.dropJunk(below)
  if not cfg().junkEnabled then return end
  local junk = dropJunkNames()
  for i = 1, MINING_SLOTS do
    local d = turtle.getItemDetail(i)
    if d and junk[d.name] then
      turtle.select(i)
      if below then turtle.dropDown() else turtle.dropUp() end
    end
  end
  turtle.select(1)
end

-- Ender chests ---------------------------------------------------------------------------------

local function report(kind, items, fuelBefore)
  net.send("SERVICED", { kind = kind, items = items, fuelDrawn = math.max(0, nav.fuel() - fuelBefore), fuel = turtle.getFuelLevel() })
end

-- Finds a side the chest can go on: up first, which is open air inside the turtle's own sector.
local function prepareSide()
  for _, name in ipairs({ "up", "down" }) do
    local side = SIDES[name]
    if not side.detect() then return name end
    local present, info = side.inspect()
    if present and not nav.isTurtle(info.name) and not nav.isProtected(info.name) then
      local state = nav.clear(name)
      if state == "clear" then return name end
    end
  end
  return nil
end

local function placeChest(slot)
  local sideName = prepareSide()
  if not sideName then return nil, "NO_PERMISSION", "no free side for the ender chest" end
  local side = SIDES[sideName]
  T.S.service = { chest = slot, step = "placing", side = sideName }
  T.save()
  turtle.select(slot)
  local ok, err = side.place()
  if not ok then
    T.S.service = nil
    T.save()
    err = tostring(err)
    if err:find("protected") then return nil, "NO_PERMISSION", err end
    return nil, "CHEST_LOST", "cannot place the ender chest: " .. err
  end
  T.S.service.step = "placed"
  T.save()
  return side
end

local function pickUpChest(slot)
  local side = SIDES[T.S.service.side]
  turtle.select(slot)
  local ok, err = side.dig()
  if turtle.getItemCount(slot) == 0 then
    for i = 1, 16 do
      if i ~= slot and isChest(i) then
        local out, fuel = slots()
        if i ~= out and i ~= fuel then
          turtle.select(i)
          turtle.transferTo(slot)
          break
        end
      end
    end
  end
  T.S.service = nil
  T.save()
  turtle.select(1)
  if not isChest(slot) then
    if err and tostring(err):find("protected") then return false, "NO_PERMISSION", tostring(err) end
    return false, "CHEST_LOST", "ender chest did not return to slot " .. slot
  end
  return true
end

-- A reboot with an ender chest out finds it from the journal and digs it back first.
function service.recover()
  local sv = T.S.service
  if not sv then return true end
  local side = SIDES[sv.side or "up"]
  local present, info = side.inspect()
  if turtle.getItemCount(sv.chest) == 0 and present and info.name == CHEST then
    log.info("service journal: digging back the ender chest of slot %d", sv.chest)
    return pickUpChest(sv.chest)
  end
  T.S.service = nil
  T.save()
  return isChest(sv.chest)
end

local function unloadInPlace()
  local out = slots()
  local fuelBefore = nav.fuel()
  local waits = 0
  while true do
    local side, code, msg = placeChest(out)
    if not side then return false, code, msg end
    local moved, left = 0, 0
    for i = 1, MINING_SLOTS do
      local n = turtle.getItemCount(i)
      if n > 0 then
        turtle.select(i)
        side.drop()
        local after = turtle.getItemCount(i)
        moved = moved + (n - after)
        left = left + after
      end
    end
    local ok, pcode, pmsg = pickUpChest(out)
    if not ok then return false, pcode, pmsg end
    if left == 0 then
      report("unload", moved, fuelBefore)
      if T.S.fault and T.S.fault.code == "STORAGE_FULL" then T.clearFault() end
      return true
    end
    -- Main storage is full: every turtle shares it, so wait in place and try again.
    waits = waits + 1
    if waits == 1 then
      T.reportFault("STORAGE_FULL", "output frequency refuses items", { keepState = true })
    end
    if T.waitInterruptible(service.STORAGE_RETRY) then return false, "interrupted" end
  end
end

local function refuelInPlace(target)
  local _, fuelSlot = slots()
  local fuelBefore = nav.fuel()
  service.burnMined(target)
  if nav.fuel() >= target then return true end
  local free
  for i = 1, MINING_SLOTS do
    if turtle.getItemCount(i) == 0 then
      free = i
      break
    end
  end
  if not free then return true end
  local side, code, msg = placeChest(fuelSlot)
  if not side then return false, code, msg end
  local empty = false
  while nav.fuel() < target do
    turtle.select(free)
    if not side.suck() then
      empty = true
      break
    end
    while nav.fuel() < target and turtle.getItemCount(free) > 0 do
      if not turtle.refuel(1) then break end
    end
    if turtle.getItemCount(free) > 0 and not turtle.refuel(0) then
      -- Not fuel: send it on to storage with the next unload.
      break
    end
  end
  turtle.select(free)
  if turtle.getItemCount(free) > 0 then side.drop() end
  local ok, pcode, pmsg = pickUpChest(fuelSlot)
  if not ok then return false, pcode, pmsg end
  report("refuel", 0, fuelBefore)
  if empty and nav.fuel() < (cfg().fuelReserve or 200) then
    return false, "NO_FUEL_IN_STORAGE", "fuel frequency is empty"
  end
  return true
end

function service.inPlace(unit, opts)
  opts = opts or {}
  local unload, refuel = service.needs(unit)
  if opts.force or unload or opts.unload then
    if service.freeSlots() < MINING_SLOTS then
      local ok, code, msg = unloadInPlace()
      if not ok then return false, code, msg end
    end
  end
  if opts.force or refuel or opts.refuelTo then
    local target = opts.refuelTo or service.target(service.estimate(unit))
    while true do
      local ok, code, msg = refuelInPlace(target)
      if ok then break end
      if code ~= "NO_FUEL_IN_STORAGE" then return false, code, msg end
      T.reportFault(code, msg, { keepState = true })
      if T.waitInterruptible(service.STORAGE_RETRY) then return false, "interrupted" end
    end
    if T.S.fault and T.S.fault.code == "NO_FUEL_IN_STORAGE" then T.clearFault() end
  end
  return true
end

-- Docks ----------------------------------------------------------------------------------------

local function dockUnload()
  local fuelBefore = nav.fuel()
  local moved, left = 0, 0
  for i = 1, MINING_SLOTS do
    local n = turtle.getItemCount(i)
    if n > 0 then
      turtle.select(i)
      turtle.dropDown()
      local after = turtle.getItemCount(i)
      moved = moved + (n - after)
      left = left + after
    end
  end
  turtle.select(1)
  if moved > 0 then report("unload", moved, fuelBefore) end
  return left == 0
end

local function dockRefuel(target)
  local fuelBefore = nav.fuel()
  service.burnMined(target)
  local free
  for i = 1, MINING_SLOTS do
    if turtle.getItemCount(i) == 0 then
      free = i
      break
    end
  end
  if not free then return nav.fuel() >= target end
  while nav.fuel() < target do
    turtle.select(free)
    if not turtle.suck() then break end
    while nav.fuel() < target and turtle.getItemCount(free) > 0 do
      if not turtle.refuel(1) then break end
    end
    if turtle.getItemCount(free) > 0 then
      turtle.drop()
      break
    end
  end
  turtle.select(1)
  report("refuel", 0, fuelBefore)
  return nav.fuel() >= target
end

local function hover()
  local lanes = cfg().lanes
  if not lanes then return end
  local p = T.S.pose
  nav.travel({ x = p.x, y = lanes.park, z = p.z }, { sector = T.currentSector() })
end

-- Waits for a dock lease, hovering in the Park layer. Returns the grant, or nil and a fault.
function service.claimDock()
  while true do
    local reply = net.request("DOCK_REQUEST", { pose = T.S.pose })
    if reply and reply.t == "DOCK_GRANT" then return reply end
    if reply and reply.noDocks then return nil, "NO_DOCK", "no ender chests and no docks in this site" end
    hover()
    if T.waitInterruptible(5) then return nil, "interrupted" end
  end
end

function service.goToDock(grant)
  T.setState("RETURN")
  local dock = grant.pos
  local ok, why, detail = nav.travel({ x = dock.x, y = dock.y, z = dock.z }, { sector = T.currentSector() })
  if not ok then return false, T.codeFor(why), detail or why end
  T.setState("DOCK")
  nav.face(dock.facing)
  return true
end

-- minFuel is what the turtle needs to get back to work.
function service.serveAtDock(unit, returnTo)
  while not dockUnload() do
    T.reportFault("DOCK_FULL", "dock output chest refuses items", { keepState = true })
    if T.waitInterruptible(service.DOCK_RETRY) then break end
  end
  local target = service.target(service.estimate(unit))
  local minFuel = (returnTo and service.routeCost(T.S.pose, returnTo) or 0) + (cfg().fuelReserve or 200)
  while not dockRefuel(target) and nav.fuel() < minFuel do
    T.reportFault("NO_FUEL_AT_DOCK", "dock fuel chest is empty", { keepState = true })
    if T.waitInterruptible(service.DOCK_RETRY) then break end
  end
  T.clearFault()
end

-- Fallback service (8.3).
function service.viaDock(unit, returnTo)
  local lanes = cfg().lanes
  local grant, code, msg = service.claimDock()
  if not grant then return false, code, msg end
  local ok, why, detail = service.goToDock(grant)
  if not ok then return false, why, detail end
  service.serveAtDock(unit, returnTo)
  if lanes then nav.axis("y", lanes.park) end
  net.request("DOCK_RELEASE", { dock = grant.dock })
  if returnTo then
    T.setState("TRAVEL")
    ok, why, detail = nav.travel(returnTo, { sector = unit and T.sectorOf(unit) })
    -- Bedrock can block the shaft above the walk layer. Inside the sector, the miner goes over it.
    local onBedrock = why == "bedrock" and unit and geom.inRect(T.S.pose.x, T.S.pose.z, unit.sector)
    if not ok and not onBedrock then return false, T.codeFor(why), detail or why end
  end
  return true
end

-- Runs whichever service path the turtle has. returnTo is where to come back to after a dock.
function service.run(unit, returnTo, opts)
  if service.hasChests() then
    T.setState("SERVICE")
    local ok, code, msg = service.inPlace(unit, opts)
    return ok, code, msg
  end
  return service.viaDock(unit, returnTo)
end

-- Before travel: a turtle never leaves its sector without fuel for the route plus the reserve.
function service.ensureTravelFuel(unit, cost)
  local need = cost + (cfg().fuelReserve or 200)
  if nav.fuel() >= need then return true end
  service.burnMined(need)
  if nav.fuel() >= need then return true end
  if service.hasChests() then
    return service.inPlace(unit, { refuelTo = math.min(fuelLimit(), math.max(need, service.target(service.estimate(unit)))) })
  end
  return true
end

return service
