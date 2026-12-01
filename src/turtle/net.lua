-- Turtle network: hub discovery, HELLO, heartbeat, queued reports, hub commands.

local proto = require("common.proto")
local client = require("common.client")
local log = require("common.log")

local net = {}

local T
local c
local lastTick

local function contact()
  T.S.runSinceContact = 0
  lastTick = os.clock()
end

-- Commands are acknowledged at once; the worker acts on them at its next safe point.
local CMD = {}

function CMD.pause() T.ctl.paused = true end
function CMD.resume()
  T.ctl.paused = false
  T.ctl.recall = false
  T.ctl.resume = true
end
function CMD.recall() T.ctl.recall = true end
function CMD.abort() T.ctl.recall = true end
function CMD.move(msg) T.ctl.move = { site = msg.site, dim = msg.dim } end
function CMD.reboot() T.ctl.reboot = true end
function CMD.release() T.ctl.release = true end
function CMD.relocate() T.ctl.relocate = true end
-- Without a siteCfg the turtle has no WELCOME yet, and the WELCOME brings the list.
function CMD.ores(msg)
  if T.S.siteCfg and type(msg.ores) == "table" then
    T.S.siteCfg.playerOres = msg.ores
    T.orePatterns = nil
    T.save()
  end
end
function CMD.update(msg)
  if msg.ref and not proto.safeRef(msg.ref) then
    log.warn("ignored unsafe update ref")
    return
  end
  c:markTried(msg.ref)
  T.ctl.update = msg.ref or "-"
end

local handlers = {}

function handlers.CMD(cl, msg)
  cl:ack(msg)
  local fn = CMD[msg.cmd]
  if fn then
    log.info("CMD %s", tostring(msg.cmd))
    fn(msg)
  end
  os.queueEvent("ccquarry_ctl")
end

function handlers.REVOKE(cl, msg)
  log.warn("REVOKE %s", tostring(msg.unit))
  T.ctl.revoke = msg.unit or true
  os.queueEvent("ccquarry_ctl")
end

function handlers.YIELD(cl, msg)
  T.ctl.yield = msg.move or "park"
  os.queueEvent("ccquarry_ctl")
end

function net.init(rt)
  T = rt
  c = client.new({
    name = T.cfg.name,
    key = T.cfg.key,
    role = "turtle",
    handlers = handlers,
    onContact = contact,
    onCatchUp = function(cv)
      log.info("hub runs %s: catching up", cv:sub(1, 7))
      T.ctl.update = cv
      os.queueEvent("ccquarry_ctl")
    end,
  })
  local ok, err = c:open()
  if not ok then error("CCQuarry turtle needs an ender modem: " .. tostring(err), 0) end
  net.client = c
  lastTick = os.clock()
  return c
end

function net.connected()
  return c.connected == true
end

function net.send(t, payload)
  return c:send(t, payload)
end

function net.request(t, payload, opts)
  local reply, err = c:request(t, payload, opts)
  if not reply then net.welcomed = false end
  return reply, err
end

function net.statusPayload()
  local S = T.S
  return {
    label = os.getComputerLabel(),
    state = S.state,
    dim = S.pose and S.pose.dim,
    dimVerified = T.dimVerified == true,
    site = S.site,
    pose = S.pose,
    fuel = turtle.getFuelLevel(),
    fuelLimit = turtle.getFuelLimit(),
    freeSlots = T.freeSlots(),
    enderChests = T.enderChests == true,
    heldUnit = S.unit and S.unit.unit,
    cursor = S.unit and S.unit.cursor,
    fault = S.fault,
  }
end

-- Moved-turtle RELEASEs go first, so the hub frees the old unit before it places the turtle.
function net.hello()
  if not c.hubId and not c:discover() then return nil end
  local S = T.S
  for i = #(S.releaseQueue or {}), 1, -1 do
    local r = S.releaseQueue[i]
    if c:request("RELEASE", r) then table.remove(S.releaseQueue, i) end
  end
  local payload = net.statusPayload()
  payload.done = S.doneQueue
  local reply = c:request("HELLO", payload)
  if not reply or reply.t ~= "WELCOME" then return nil end
  net.welcomed = true
  T.applyWelcome(reply)
  return reply
end

function net.beat()
  os.queueEvent("ccquarry_beat")
end

function net.fault(code, message, extra)
  local payload = { code = code, message = message, pose = T.S.pose }
  for k, v in pairs(extra or {}) do payload[k] = v end
  return net.request("FAULT", payload)
end

function net.receiveLoop()
  c:receiveLoop()
end

function net.heartbeatLoop()
  while true do
    local interval = (T.timeouts and T.timeouts.heartbeat) or 5
    local timer = os.startTimer(interval)
    while true do
      local ev, a = os.pullEvent()
      if ev == "ccquarry_beat" or ev == "timer" and a == timer then break end
    end
    if T.ready and net.welcomed then c:send("HEARTBEAT", net.statusPayload()) end
  end
end

-- Without the hub the turtle keeps its unit and says HELLO every 10 s until it hears back.
function net.helloLoop()
  while true do
    sleep(10)
    if T.ready and not net.welcomed then net.hello() end
  end
end

-- runSinceContact grows only while this turtle runs, so a turtle frozen in an unloaded
-- chunk does not self-park the moment it wakes up.
function net.clockLoop()
  while true do
    sleep(1)
    local now = os.clock()
    T.S.runSinceContact = (T.S.runSinceContact or 0) + (now - lastTick)
    lastTick = now
  end
end

return net
