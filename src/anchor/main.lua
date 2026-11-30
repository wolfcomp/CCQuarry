-- CCQuarry anchor: GPS host, dimension probe replies and site heartbeat.
package.path = "/ccquarry/src/?.lua;" .. package.path

local proto = require("common.proto")
local config = require("common.config")
local client = require("common.client")
local log = require("common.log")

local DIM_SETTING = "ccquarry.anchor_dim"
local BEAT_EVERY = 10
local HELLO_EVERY = 300

log.configure({ path = "/ccquarry/anchor.log", echo = true })

local cfg = config.load(config.ANCHOR_PATH, config.REMOTE_DEFAULTS)
if not cfg.site or not cfg.pos then error("anchor.cfg needs site and pos: run install.lua anchor <site> <x> <y> <z>", 0) end

local dim = cfg.dim or settings.get(DIM_SETTING)
local pending = { update = nil, reboot = false }

local c
c = client.new({
  name = cfg.name,
  key = cfg.key,
  role = "anchor",
  handlers = {
    CMD = function(cl, msg)
      cl:ack(msg)
      if msg.cmd == "update" then
        if msg.ref and not proto.safeRef(msg.ref) then return end
        cl:markTried(msg.ref)
        pending.update = msg.ref or "-"
      elseif msg.cmd == "reboot" then
        pending.reboot = true
      end
      os.queueEvent("ccquarry_ctl")
    end,
  },
  onCatchUp = function(cv)
    pending.update = cv
    os.queueEvent("ccquarry_ctl")
  end,
})

local modem = assert(c:open())
modem.open(gps.CHANNEL_GPS)
modem.open(cfg.probeChannel)

-- Same reply as the stock gps host, so gps.locate() works unchanged.
local function modemLoop()
  while true do
    local _, _, channel, replyChannel, msg = os.pullEvent("modem_message")
    if channel == gps.CHANNEL_GPS and msg == "PING" then
      modem.transmit(replyChannel, gps.CHANNEL_GPS, { cfg.pos.x, cfg.pos.y, cfg.pos.z })
    elseif channel == cfg.probeChannel and type(msg) == "table" and msg.t == "DIM_PROBE"
      and msg.q == cfg.name and msg.key == cfg.key and dim then
      modem.transmit(replyChannel, cfg.probeChannel, {
        t = "DIM_REPLY",
        nonce = msg.nonce,
        dim = dim,
        site = cfg.site,
        pos = cfg.pos,
      })
    end
  end
end

local function hello()
  local reply = c:request("ANCHOR_HELLO", { dim = cfg.dim, site = cfg.site, pos = cfg.pos })
  if not reply then return false end
  if reply.ok == false then
    log.error("hub refused this anchor: %s", tostring(reply.error))
    return false
  end
  if reply.dim and reply.dim ~= dim then
    dim = reply.dim
    settings.set(DIM_SETTING, dim)
    settings.save()
    log.info("dimension %s (from site %s)", dim, cfg.site)
  end
  return true
end

local function hubLoop()
  local registered = false
  local lastHello = -math.huge
  while true do
    if not registered or os.clock() - lastHello > HELLO_EVERY then
      registered = hello()
      lastHello = os.clock()
    else
      c:send("ANCHOR_BEAT", { dim = dim, site = cfg.site })
    end
    sleep(registered and BEAT_EVERY or 10)
  end
end

local function controlLoop()
  while true do
    os.pullEvent("ccquarry_ctl")
    if pending.reboot then os.reboot() end
    if pending.update then
      local ref = pending.update ~= "-" and pending.update or nil
      pending.update = nil
      log.info("updating to %s", ref or "branch tip")
      local changed, err = c:runUpdate(ref)
      if changed == nil then
        log.error("update failed: %s", tostring(err))
        c:send("FAULT", { code = "UPDATE_FAILED", message = tostring(err) })
      elseif changed > 0 then
        os.reboot()
      end
    end
  end
end

term.clear()
term.setCursorPos(1, 1)
print(("CCQuarry anchor for %s/%s at %d %d %d"):format(cfg.name, cfg.site, cfg.pos.x, cfg.pos.y, cfg.pos.z))
print("Dimension: " .. tostring(dim or "unknown until the hub answers"))
parallel.waitForAny(modemLoop, hubLoop, controlLoop, function() c:receiveLoop() end)
