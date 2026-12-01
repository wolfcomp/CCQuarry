-- CCQuarry turtle: worker state machine (6.1).
package.path = "/ccquarry/src/?.lua;" .. package.path

local geom = require("common.geom")
local persist = require("common.persist")
local config = require("common.config")
local log = require("common.log")
local locate = require("turtle.locate")
local nav = require("turtle.nav")
local miner = require("turtle.miner")
local service = require("turtle.service")
local net = require("turtle.net")

local STATE_PATH = "/ccquarry/state"

log.configure({ path = "/ccquarry/turtle.log", echo = true })

local cfg = config.load(config.TURTLE_PATH, config.REMOTE_DEFAULTS)
local S = persist.load(STATE_PATH) or {}
S.doneQueue = S.doneQueue or {}
S.releaseQueue = S.releaseQueue or {}
S.skipped = S.skipped or {}
S.ores = S.ores or {}

local T = {
  S = S,
  cfg = cfg,
  ctl = {},
  ready = false,
  defaultProtect = config.HUB_DEFAULTS.protect,
  timeouts = S.timeouts,
}

T.INTERRUPTS = { recall = true, move = true, revoked = true, release = true }

local CODES = {
  no_fuel = "NO_FUEL",
  stuck = "STUCK",
  blocked = "STUCK",
  no_tool = "NO_TOOL",
  no_permission = "NO_PERMISSION",
  protected = "STUCK",
  player_ore = "STUCK",
  bedrock = "STUCK",
  undiggable = "STUCK",
  unloaded = "STUCK",
}

-- These stop work on the unit for good, so the hub marks the unit FAILED for the operator.
local FATAL_CODES = { STUCK = true, NO_TOOL = true, NO_PERMISSION = true }

function T.save()
  persist.save(STATE_PATH, S)
end

function T.setState(st)
  if S.state ~= st then
    S.state = st
    T.save()
    net.beat()
  end
end

function T.freeSlots() return service.freeSlots() end

function T.codeFor(why) return CODES[why] or tostring(why) end

function T.sectorOf(u)
  local s = u.sector
  return { x1 = s.x1, z1 = s.z1, x2 = s.x2, z2 = s.z2, top = u.regionTop }
end

-- After a REVOKE, the turtle can get a new unit while it is still in the pit of its last sector.
-- It must leave through that shaft, because bedrock can hang over the place where it stops.
function T.currentSector()
  local rect = S.unit and T.sectorOf(S.unit)
  local p = S.pose
  if S.lastRect and p and p.x and not (rect and geom.inRect(p.x, p.z, rect)) and geom.inRect(p.x, p.z, S.lastRect) then
    return S.lastRect
  end
  return rect or S.lastRect
end

function T.reportFault(code, message, opts)
  opts = opts or {}
  S.fault = { code = code, message = message }
  log.warn("FAULT %s: %s", code, tostring(message))
  if not opts.keepState then T.setState("FAULT") else T.save() end
  if net.welcomed then
    local ores = #S.ores > 0 and S.ores or nil
    local reply = net.fault(code, message, { unit = S.unit and S.unit.unit, fatal = opts.fatal, ores = ores })
    if reply and ores then
      S.ores = {}
      T.save()
    end
  end
  net.beat()
end

function T.clearFault()
  if S.fault then
    S.fault = nil
    T.save()
    net.beat()
  end
end

function T.onBlocked(dir)
  net.send("BLOCKED", { pose = S.pose, dir = dir })
end

function T.doYield()
  local move = T.ctl.yield
  T.ctl.yield = nil
  if move then nav.yield(move) end
end

-- Updates and reboots only run with no move and no ender chest in flight.
function T.idleChecks()
  if T.ctl.reboot then
    T.ctl.reboot = nil
    T.save()
    os.reboot()
  end
  -- The boot always takes the position from GPS. It does the facing check only when the
  -- facing is not known.
  if T.ctl.relocate and not S.pending and not S.service then
    T.ctl.relocate = nil
    if S.pose then S.pose.facing = nil end
    T.save()
    log.info("relocate: reboot for a new GPS fix and facing check")
    os.reboot()
  end
  if T.ctl.update and not S.pending and not S.service then
    local ref = T.ctl.update
    T.ctl.update = nil
    if ref == "-" then ref = nil end
    T.save()
    log.info("updating to %s", ref or "branch tip")
    local changed, err = net.client:runUpdate(ref)
    if changed == nil then
      log.error("update failed: %s", tostring(err))
      if net.welcomed then net.fault("UPDATE_FAILED", tostring(err)) end
    elseif changed > 0 then
      T.save()
      os.reboot()
    end
  end
  if T.ctl.yield then T.doYield() end
end

local function interrupted()
  local c = T.ctl
  return c.recall or c.move or (S.unit and (c.revoke or c.release))
end

-- Waits up to seconds; returns true when a command interrupts the wait. wake, if given, ends
-- the wait early without counting as an interrupt.
function T.wait(seconds, wake, ignoreInterrupts)
  local timer = os.startTimer(seconds)
  while true do
    T.idleChecks()
    if not ignoreInterrupts and interrupted() then
      os.cancelTimer(timer)
      return true
    end
    if wake and wake() then
      os.cancelTimer(timer)
      return false
    end
    local ev, a = os.pullEvent()
    if ev == "timer" and a == timer then return false end
  end
end

function T.waitInterruptible(seconds)
  return T.wait(seconds)
end

function T.travelInterrupt(u)
  local c = T.ctl
  if c.recall then return "recall" end
  if c.move then return "move" end
  if c.release then return "release" end
  if u and S.unit ~= u then return "revoked" end
  if c.revoke then
    local r = c.revoke
    c.revoke = nil
    if r == true or (u and r == u.unit) then return "revoked" end
  end
  return nil
end

-- Safe point between two cells (12.4): no move and no ender chest in flight.
function T.checkpoint(u)
  while T.ctl.paused do
    T.wait(5, function() return not T.ctl.paused end, true)
  end
  if T.ctl.revoke then
    local r = T.ctl.revoke
    T.ctl.revoke = nil
    if r == true or r == u.unit then return "revoked" end
  end
  if S.unit ~= u then return "revoked" end
  if T.ctl.release then
    T.ctl.release = nil
    return "release"
  end
  if T.ctl.recall then return "recall" end
  if T.ctl.move then return "move" end
  T.idleChecks()
  local leaseTimeout = (T.timeouts and T.timeouts.leaseTimeout) or 600
  if (S.runSinceContact or 0) >= leaseTimeout - 60 then
    log.warn("no hub reply for %d s of run time: self-park", math.floor(S.runSinceContact))
    return "selfpark"
  end
  return nil
end

local baseDug = 0

function T.progress(u)
  if not net.welcomed then return "ok" end
  local mined = nav.dug - baseDug
  local reply = net.request("PROGRESS", {
    unit = u.unit,
    cursor = u.cursor,
    blocksMined = mined,
    skipped = #S.skipped > 0 and S.skipped or nil,
    ores = #S.ores > 0 and S.ores or nil,
  })
  if not reply then return "ok" end
  baseDug = baseDug + mined
  S.skipped = {}
  S.ores = {}
  T.save()
  if reply.t == "REVOKE" then return "revoked" end
  return "ok"
end

local UNIT_FIELDS = { "unit", "site", "region", "sector", "band", "regionTop", "cursor", "cells", "leaseUntil" }

local function unitFrom(msg)
  local u = {}
  for _, k in ipairs(UNIT_FIELDS) do u[k] = msg[k] end
  u.cursor = u.cursor or 0
  return u
end

-- The miner holds a reference to S.unit, so a WELCOME updates it in place.
function T.applyWelcome(w)
  S.site = w.site
  S.siteCfg = w.siteCfg
  T.protectPatterns = nil
  T.orePatterns = nil
  T.timeouts = w.timeouts
  S.timeouts = w.timeouts
  if w.siteCfg then
    T.ctl.paused = w.siteCfg.paused or false
    if w.siteCfg.recalled then T.ctl.recall = true end
  end
  if w.leaseCheck == "revoked" and S.unit then
    log.warn("hub revoked %s", S.unit.unit)
    S.lastRect = T.sectorOf(S.unit)
    S.unit = nil
  elseif w.leaseCheck == "held" and w.unit and S.unit then
    local cursor = math.max(S.unit.cursor or 0, w.unit.cursor or 0)
    for _, k in ipairs(UNIT_FIELDS) do
      if w.unit[k] ~= nil then S.unit[k] = w.unit[k] end
    end
    S.unit.cursor = cursor
  end
  S.doneQueue = {}
  T.save()
end

-- Helpers --------------------------------------------------------------------------------------

local function lanes()
  return S.siteCfg and S.siteCfg.lanes
end

local function parkTarget()
  local l = lanes()
  if not l then return nil end
  local rect = T.currentSector()
  if rect then return { x = rect.x1, y = l.park, z = rect.z1 } end
  return { x = S.pose.x, y = l.park, z = S.pose.z }
end

local function leavePit()
  local target = parkTarget()
  if not target or geom.samePos(S.pose, target) then return true end
  local ok, why, detail = nav.travel(target, { sector = T.currentSector() })
  if not ok then log.warn("cannot reach the park layer: %s %s", tostring(why), tostring(detail)) end
  return ok, why, detail
end

local function releaseUnit(reason)
  local u = S.unit
  if not u then return end
  local payload = { unit = u.unit, cursor = u.cursor, reason = reason }
  if not (net.welcomed and net.request("RELEASE", payload)) then
    table.insert(S.releaseQueue, payload)
  end
  S.lastRect = T.sectorOf(u)
  S.unit = nil
  T.save()
end

local function doneUnit(u)
  local mined = nav.dug - baseDug
  local payload = {
    unit = u.unit,
    stats = { cells = u.cells },
    skipped = S.skipped,
    ores = #S.ores > 0 and S.ores or nil,
    blocksMined = mined,
    pose = S.pose,
  }
  S.lastRect = T.sectorOf(u)
  local reply = net.welcomed and net.request("UNIT_DONE", payload)
  baseDug = baseDug + mined
  S.skipped = {}
  S.ores = {}
  if reply then
    S.unit = reply.next and unitFrom(reply.next) or nil
  else
    table.insert(S.doneQueue, payload)
    S.unit = nil
  end
  T.save()
end

local function inRegionPit()
  local l = lanes()
  local rect = T.currentSector()
  return l and rect and S.pose.y < l.T and S.pose.x >= rect.x1 and S.pose.x <= rect.x2 and S.pose.z >= rect.z1
    and S.pose.z <= rect.z2
end

-- The trip uses the one-way lane layers like any other trip, so it cannot meet another turtle
-- head-on; it ends at the Park layer, where turtles wait.
local function enterClaims(enter)
  local l = lanes()
  if not l then
    T.wait(15)
    return "IDLE"
  end
  local target = { x = enter.x, y = l.park, z = enter.z }
  log.info("outside the claimed chunks: going to %d %d %d", target.x, target.y, target.z)
  T.setState("TRAVEL")
  local ok, code, msg = service.ensureTravelFuel(nil, service.routeCost(S.pose, target))
  if not ok then
    T.reportFault(code, msg)
    return "FAULT"
  end
  local why, detail
  ok, why, detail = nav.travel(target, { interrupt = function() return T.travelInterrupt(nil) end })
  if ok then return "IDLE" end
  if why == "recall" then return "PARK" end
  if why == "move" then return "MOVING" end
  if why == "release" then return "IDLE" end
  T.reportFault(T.codeFor(why), "cannot reach the claimed area: " .. tostring(detail or why))
  return "FAULT"
end

-- States ---------------------------------------------------------------------------------------

local states = {}

local NO_WORK_PARK = { site_finished = true, no_site_in_dimension = true }

function states.IDLE()
  T.setState("IDLE")
  if not S.unit then
    T.ctl.revoke = nil
    T.ctl.release = nil
  end
  if T.ctl.move then return "MOVING" end
  if T.ctl.recall then return "PARK" end
  if S.unit then return "WORK" end
  if not S.site then return "PARK" end
  if not net.welcomed then
    T.wait(5)
    return "IDLE"
  end
  T.idleChecks()
  local reply = net.request("REQUEST_WORK", { pose = S.pose })
  if not reply then return "IDLE" end
  if reply.t == "ASSIGN" then
    T.lastNoWork = nil
    S.unit = unitFrom(reply)
    T.save()
    log.info("ASSIGN %s cursor %d", S.unit.unit, S.unit.cursor)
    return "WORK"
  end
  if reply.t == "NO_WORK" then
    if reply.reason ~= T.lastNoWork then
      T.lastNoWork = reply.reason
      log.info("no work: %s, asking again in %d s", tostring(reply.reason), reply.retryIn or 15)
    end
    if reply.reason == "unregistered" then
      net.welcomed = false
      net.hello()
      return "IDLE"
    end
    if NO_WORK_PARK[reply.reason] then return "PARK" end
    if reply.reason == "outside_claims" and reply.enter then return enterClaims(reply.enter) end
    -- Waiting outside the pit keeps the sector shaft free for the next turtle.
    if inRegionPit() then leavePit() end
    T.wait(reply.retryIn or 15)
  end
  return "IDLE"
end

function states.WORK()
  local u = S.unit
  if not u then return "IDLE" end
  local result, code, msg = miner.run(u)
  if result == "done" then
    log.info("DONE %s", u.unit)
    doneUnit(u)
    return "IDLE"
  end
  if result == "revoked" then
    if S.unit == u then
      S.lastRect = T.sectorOf(u)
      S.unit = nil
      T.save()
    end
    return "IDLE"
  end
  if result == "release" then
    leavePit()
    releaseUnit("operator")
    return "IDLE"
  end
  if result == "recall" then
    leavePit()
    releaseUnit("recall")
    return "PARK"
  end
  if result == "move" then return "MOVING" end
  if result == "selfpark" then
    leavePit()
    S.selfParked = true
    net.welcomed = false
    T.save()
    return "PARK"
  end
  -- A fault on the way to the unit says nothing about the unit itself.
  T.reportFault(code or "STUCK", msg, { fatal = FATAL_CODES[code] and S.state == "MINE" })
  return "FAULT"
end

function states.PARK()
  T.setState("PARK")
  leavePit()
  local since = os.clock()
  while true do
    T.wait(5, function()
      return T.ctl.resume or T.ctl.move
    end, true)
    if T.ctl.move then return "MOVING" end
    if T.ctl.resume then
      T.ctl.resume = false
      T.ctl.recall = false
      return "IDLE"
    end
    if S.selfParked and net.welcomed and (S.runSinceContact or 0) < 60 then
      S.selfParked = nil
      T.save()
      return "IDLE"
    end
    -- New regions or sites may appear, so a parked turtle asks again now and then.
    if not T.ctl.recall and not S.selfParked and os.clock() - since > 60 then
      if not S.site then
        since = os.clock()
        net.hello()
      end
      if S.site then return "IDLE" end
    end
  end
end

function states.MOVING()
  local target = T.ctl.move
  T.ctl.move = nil
  local moveFuel = math.min(turtle.getFuelLimit() == "unlimited" and math.huge or turtle.getFuelLimit(), service.MOVE_FUEL)
  log.info("move to %s: unload, refuel, go to the pickup point", tostring(target and target.site))
  if S.unit and miner.cellOf(S.unit, S.pose) and service.hasChests() then
    T.setState("SERVICE")
    service.inPlace(S.unit, { unload = true, refuelTo = moveFuel })
  end
  leavePit()
  releaseUnit("move")
  if service.hasChests() and (service.freeSlots() < 14 or nav.fuel() < moveFuel) then
    T.setState("SERVICE")
    service.inPlace(nil, { unload = true, refuelTo = moveFuel })
  end
  -- The pickup dock is leased like any dock visit and kept while the turtle waits there, so a
  -- dock-only turtle never runs into it.
  if S.siteCfg and S.siteCfg.pickup then
    local grant, code = service.claimDock()
    if grant then
      local ok, why = service.goToDock(grant)
      if not ok then
        log.warn("cannot reach the pickup dock: %s", tostring(why))
      elseif not service.hasChests() then
        service.serveAtDock(nil, nil)
      end
    else
      log.warn("no pickup dock: %s; waiting here", tostring(code))
    end
  end
  S.moveTarget = target
  T.save()
  return "PICKUP"
end

function states.PICKUP()
  T.setState("PICKUP")
  while true do
    T.wait(10, function() return T.ctl.resume end, true)
    if T.ctl.resume then
      T.ctl.resume = false
      S.moveTarget = nil
      T.save()
      return "IDLE"
    end
  end
end

function states.FAULT()
  T.setState("FAULT")
  while true do
    T.wait(10, function() return T.ctl.resume end, true)
    if T.ctl.resume then
      T.ctl.resume = false
      T.ctl.recall = false
      T.clearFault()
      T.enderChests = service.hasChests()
      -- The hub may have marked the unit FAILED; HELLO asks before any more digging.
      net.hello()
      return "IDLE"
    end
  end
end

-- Boot -----------------------------------------------------------------------------------------

local function locateLoop()
  while true do
    local dim, verified = locate.probe(T)
    local pos = locate.gps()
    if verified and pos then return dim, pos end
    local code = not verified and "NO_ANCHOR" or "NO_GPS"
    T.dimVerified = false
    if pos then
      S.pose = S.pose or {}
      S.pose.x, S.pose.y, S.pose.z = pos.x, pos.y, pos.z
    end
    S.fault = { code = code, message = "retrying every 30 s" }
    T.save()
    log.warn("%s: retrying in 30 s", code)
    -- Registering anyway lets the operator see the fault on the monitor. No digging happens
    -- with an unverified dimension.
    if S.pose and S.pose.x then
      T.ready = true
      if net.welcomed or net.hello() then net.fault(code, "no same-dimension reply after 5 tries") end
      T.ready = false
    end
    sleep(30)
  end
end

local function boot()
  nav.recover()
  local resume = S.state
  if resume == "LOCATE" or resume == "REGISTER" or resume == nil then resume = S.resume end
  S.resume = resume
  -- Only RESUME clears a fault, and an update or chunk reload reboots a faulted turtle. The
  -- boot checks below write their own faults to S.fault, so keep the first fault here.
  if resume == "FAULT" and S.fault and not S.heldFault then S.heldFault = S.fault end
  T.setState("LOCATE")

  local dim, pos = locateLoop()
  T.dimVerified = true
  local old = S.pose
  local movedDim = old and old.dim and old.dim ~= dim
  local movedPos = old and not movedDim and old.x and (old.x ~= pos.x or old.y ~= pos.y or old.z ~= pos.z)

  if movedDim then
    -- Picked up by hand into another dimension (10.5): report the old unit, start fresh.
    log.warn("now in %s (was %s)", dim, tostring(old.dim))
    if S.unit then
      table.insert(S.releaseQueue, { unit = S.unit.unit, cursor = S.unit.cursor, reason = "moved" })
    end
    S.unit = nil
    S.pending = nil
    S.service = nil
    S.site = nil
    S.siteCfg = nil
    S.lastRect = nil
    resume = "IDLE"
  elseif movedPos then
    log.warn("GPS %d %d %d differs from the journal %d %d %d: GPS wins", pos.x, pos.y, pos.z, old.x, old.y, old.z)
    if resume == "PICKUP" then resume = "IDLE" end
  end
  S.pose = {
    dim = dim,
    x = pos.x,
    y = pos.y,
    z = pos.z,
    facing = (not movedDim and not movedPos and old and old.facing) or nil,
  }
  T.save()

  if not service.recover() then log.warn("ender chest journal: chest is missing") end

  while S.pose.facing == nil do
    if nav.fuel() < 1 then
      service.burnMined(100)
      if nav.fuel() < 1 and service.hasChests() then service.inPlace(nil, { refuelTo = 500 }) end
    end
    if nav.fuel() < 1 then
      S.fault = { code = "NO_FUEL", message = "no fuel for the facing check" }
    elseif not locate.facing(T, nav) then
      S.fault = { code = "STUCK", message = "facing check: no free direction" }
    end
    if S.pose.facing == nil then
      T.save()
      log.warn("%s, retrying in 30 s", S.fault.message)
      sleep(30)
    end
  end

  T.enderChests = locate.enderChests(T)
  -- A fault outside the FAULT state is old: the retry faults report again when they occur again.
  S.fault = S.heldFault
  S.heldFault = nil
  T.ready = true
  T.setState("REGISTER")
  while not net.hello() do sleep(10) end
  log.info("registered: site %s, unit %s", tostring(S.site), S.unit and S.unit.unit or "-")

  if S.fault then return "FAULT" end
  if resume == "PARK" or S.selfParked then return "PARK" end
  if resume == "PICKUP" then return "PICKUP" end
  if not S.site then return "PARK" end
  return "IDLE"
end

local function worker()
  local state = boot()
  while true do
    local fn = states[state]
    if not fn then error("unknown state " .. tostring(state)) end
    state = fn()
  end
end

math.randomseed(os.epoch("utc") + os.getComputerID())
nav.init(T)
net.init(T)
service.init(T, nav, net)
miner.init(T, nav, service)

parallel.waitForAny(worker, net.receiveLoop, net.heartbeatLoop, net.helloLoop, net.clockLoop)
