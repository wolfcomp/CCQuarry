-- Dimension probe, GPS fix, facing check and ender chest slot check.

local geom = require("common.geom")
local log = require("common.log")

local locate = {}

locate.TRIES = 5
locate.REPLY_WAIT = 2

local CHEST = "enderstorage:ender_chest"

-- Ender modem messages from another dimension arrive with a nil distance, so only replies
-- with a distance come from this turtle's own dimension (4.2). rednet_message has no
-- distance, which is why this uses the raw modem.
function locate.probe(T)
  local modem = peripheral.find("modem", function(_, m) return m.isWireless() end)
  if not modem then return nil, false, "no modem" end
  local channel = T.cfg.probeChannel or 6470
  local replyChannel = channel + 1
  modem.open(replyChannel)
  for _ = 1, locate.TRIES do
    local nonce = math.random(1, 2 ^ 30)
    modem.transmit(channel, replyChannel, { t = "DIM_PROBE", q = T.cfg.name, key = T.cfg.key, nonce = nonce })
    local timer = os.startTimer(locate.REPLY_WAIT)
    local seen, site, count = {}, nil, 0
    while true do
      local ev = { os.pullEvent() }
      if ev[1] == "timer" and ev[2] == timer then break end
      if ev[1] == "modem_message" and ev[3] == replyChannel then
        local m, distance = ev[5], ev[6]
        if type(m) == "table" and m.t == "DIM_REPLY" and m.nonce == nonce and type(distance) == "number"
          and type(m.dim) == "string" then
          if not seen[m.dim] then count = count + 1 end
          seen[m.dim] = true
          site = m.site
        end
      end
    end
    if count == 1 then
      modem.close(replyChannel)
      return next(seen), true, site
    end
    if count > 1 then log.warn("anchors in this dimension disagree on the dimension id") end
  end
  modem.close(replyChannel)
  return nil, false
end

function locate.gps()
  for _ = 1, locate.TRIES do
    local x, y, z = gps.locate(2)
    if x then return { x = math.floor(x + 0.5), y = math.floor(y + 0.5), z = math.floor(z + 0.5) } end
  end
  return nil
end

local function tryStep(T, nav, allowDig)
  if turtle.detect() then
    if not allowDig then return false end
    local state = nav.clear("forward")
    if state ~= "clear" then return false end
  end
  local before = locate.gps()
  if not before then return false end
  T.S.pending = { op = "facing" }
  T.save()
  if not turtle.forward() then
    T.S.pending = nil
    T.save()
    return false
  end
  local after = locate.gps()
  if not turtle.back() and after then
    T.S.pose.x, T.S.pose.y, T.S.pose.z = after.x, after.y, after.z
  end
  T.S.pending = nil
  T.save()
  if not after then return false end
  return true, geom.facingOf(after.x - before.x, after.z - before.z)
end

-- Facing at first boot: step forward, locate again, compare, step back. Free cells are tried
-- in all four directions before the turtle digs anything.
function locate.facing(T, nav)
  for _, allowDig in ipairs({ false, true }) do
    for turn = 0, 3 do
      local ok, f = tryStep(T, nav, allowDig)
      if ok and f then
        T.S.pose.facing = f
        T.save()
        return f
      end
      turtle.turnRight()
    end
  end
  return nil
end

function locate.enderChests(T)
  local slots = (T.S.siteCfg and T.S.siteCfg.enderChests) or { outputSlot = 15, fuelSlot = 16 }
  local function isChest(slot)
    local d = turtle.getItemDetail(slot)
    return d ~= nil and d.name == CHEST
  end
  return isChest(slots.outputSlot) and isChest(slots.fuelSlot)
end

return locate
