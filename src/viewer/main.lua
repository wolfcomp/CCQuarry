-- CCQuarry viewer: read-only snapshot display for pocket and desktop computers.
package.path = "/ccquarry/src/?.lua;" .. package.path

local proto = require("common.proto")
local config = require("common.config")
local client = require("common.client")
local log = require("common.log")

log.configure({ path = "/ccquarry/viewer.log", echo = false })

local cfg = config.load(config.VIEWER_PATH, config.REMOTE_DEFAULTS)
local snap, snapAt
local pending = {}
local message

local c = client.new({
  name = cfg.name,
  key = cfg.key,
  role = "viewer",
  protocols = { [proto.PROTOCOL] = true, [proto.VIEW] = true },
  handlers = {
    SNAPSHOT = function(_, msg)
      snap = msg.snap
      snapAt = os.clock()
      os.queueEvent("ccquarry_draw")
    end,
    CMD = function(cl, msg)
      cl:ack(msg)
      if msg.cmd == "update" and (not msg.ref or proto.safeRef(msg.ref)) then
        cl:markTried(msg.ref)
        pending.update = msg.ref or "-"
        os.queueEvent("ccquarry_ctl")
      end
    end,
  },
  onCatchUp = function(cv)
    pending.update = cv
    os.queueEvent("ccquarry_ctl")
  end,
})
assert(c:open())

local function pct(f) return ("%.0f%%"):format((f or 0) * 100) end

local function eta(m)
  if not m then return "--" end
  if m == math.huge then return "inf" end
  m = math.floor(m + 0.5)
  if m >= 60 then return ("%dh%02d"):format(math.floor(m / 60), m % 60) end
  return m .. "m"
end

local function fit(text, n)
  text = tostring(text)
  if #text > n then return text:sub(1, n) end
  return text .. (" "):rep(n - #text)
end

local function color(col)
  if term.isColour() then term.setTextColor(col) end
end

local function draw()
  local w, h = term.getSize()
  term.setBackgroundColor(colors.black)
  term.clear()
  term.setCursorPos(1, 1)
  color(colors.cyan)
  if not snap then
    print("CCQuarry " .. cfg.name)
    color(colors.lightGray)
    print("Waiting for the hub...")
    return
  end
  print(fit(("%s %s %s"):format(cfg.name, snap.paused and "Paused" or "Running", pct(snap.progress)), w))
  if snapAt and os.clock() - snapAt > 15 then
    color(colors.yellow)
    print(fit("No snapshot for " .. math.floor(os.clock() - snapAt) .. "s", w))
  end
  if snap.alerts and #snap.alerts > 0 then
    color(colors.red)
    print(fit("ALERT " .. table.concat(snap.alerts, ", "), w))
  end
  for _, s in ipairs(snap.sites or {}) do
    color(s.state == "LIVE" and colors.lime or colors.yellow)
    print(fit(("%s %s %d %s %s"):format(s.name, s.state:sub(1, 4), s.turtles, pct(s.progress), eta(s.eta)), w))
  end
  if snap.hints and snap.hints[1] then
    color(colors.yellow)
    local hint = snap.hints[1]
    print(fit(("Hint: %s -> %s"):format(hint.from, hint.to), w))
  end
  color(colors.white)
  local _, y = term.getCursorPos()
  local room = h - y - (cfg.opKey and 1 or 0)
  for i, t in ipairs(snap.turtles or {}) do
    if i > room then break end
    local fuel = t.fuel and t.fuelLimit and t.fuelLimit > 0 and math.floor(t.fuel * 100 / t.fuelLimit) .. "%" or "--"
    local state = t.fault or (t.liveness ~= "OK" and t.liveness) or t.state or "?"
    color((t.fault or t.liveness == "LOST") and colors.red or colors.white)
    print(fit(("%d %s %s"):format(t.id, fit(state, 8), fuel), w))
  end
  if cfg.opKey then
    term.setCursorPos(1, h)
    color(colors.lightGray)
    term.write(fit(message or "p pause  r resume  c recall", w))
  end
end

local KEYS = { [keys.p] = "pause", [keys.r] = "resume", [keys.c] = "recall" }

local function inputLoop()
  while true do
    local _, key = os.pullEvent("key")
    local action = cfg.opKey and KEYS[key]
    if action then
      local reply = c:request("OP", { action = action, opKey = cfg.opKey })
      message = reply and (reply.text or reply.error) or "no reply from the hub"
      draw()
    end
  end
end

local function drawLoop()
  draw()
  while true do
    local timer = os.startTimer(5)
    repeat
      local ev, a = os.pullEvent()
    until ev == "ccquarry_draw" or ev == "timer" and a == timer
    draw()
  end
end

local function helloLoop()
  while true do
    c:request("VIEW_HELLO", {})
    sleep(60)
  end
end

local function controlLoop()
  while true do
    os.pullEvent("ccquarry_ctl")
    if pending.update then
      local ref = pending.update ~= "-" and pending.update or nil
      pending.update = nil
      local changed, err = c:runUpdate(ref)
      if changed == nil then
        log.error("update failed: %s", tostring(err))
      elseif changed > 0 then
        -- The startup wrapper starts the viewer again on the new files.
        _G.ccquarryRestart = true
        return
      end
    end
  end
end

parallel.waitForAny(drawLoop, inputLoop, helloLoop, controlLoop, function() c:receiveLoop() end)
term.clear()
term.setCursorPos(1, 1)
