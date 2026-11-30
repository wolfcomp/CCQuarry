-- Turtle and viewer records, and turtle liveness counted in live seconds of the turtle's site.

local registry = {}

local POSE_FIELDS = { "label", "dim", "dimVerified", "pose", "fuel", "fuelLimit", "freeSlots", "enderChests", "state" }

function registry.new()
  return { turtles = {}, viewers = {} }
end

function registry.turtle(r, id)
  local t = r.turtles[id]
  if not t then
    t = {
      id = id,
      label = nil,
      site = nil,
      liveness = "OK",
      silent = 0,
      totals = { mined = 0, services = 0, items = 0, fuelDrawn = 0, faults = 0, moves = 0 },
    }
    r.turtles[id] = t
  end
  return t
end

function registry.get(r, id)
  return r.turtles[id]
end

local function copyFields(t, msg)
  for _, k in ipairs(POSE_FIELDS) do
    if msg[k] ~= nil then t[k] = msg[k] end
  end
  t.unit = msg.heldUnit
  t.cursor = msg.cursor
  t.cv = msg.cv
end

function registry.heard(r, id, now)
  local t = r.turtles[id]
  if not t then return nil end
  t.silent = 0
  t.liveness = "OK"
  t.lastSeen = now
  return t
end

function registry.hello(r, id, msg, now)
  local t = registry.turtle(r, id)
  copyFields(t, msg)
  t.blockedAt = nil
  if msg.fault then t.fault = msg.fault else t.fault = nil end
  registry.heard(r, id, now)
  return t
end

function registry.heartbeat(r, id, msg, now)
  local t = r.turtles[id]
  if not t then return nil end
  copyFields(t, msg)
  if msg.fault ~= nil then t.fault = msg.fault or nil end
  if msg.state ~= "FAULT" and msg.state ~= "SERVICE" and not msg.fault then t.fault = nil end
  registry.heard(r, id, now)
  return t
end

-- liveDt(siteName) returns the live seconds that passed for that site, or nil for wall time.
function registry.tick(r, liveDt, wallDt, staleAfter, lostAfter)
  local changes = {}
  for id, t in pairs(r.turtles) do
    local dt = t.site and liveDt(t.site) or wallDt
    t.silent = (t.silent or 0) + dt
    local nextState = "OK"
    if t.silent >= lostAfter then
      nextState = "LOST"
    elseif t.silent >= staleAfter then
      nextState = "STALE"
    end
    if nextState ~= t.liveness then
      changes[#changes + 1] = { id = id, from = t.liveness, to = nextState }
      t.liveness = nextState
    end
  end
  return changes
end

function registry.resetForBoot(r)
  for _, t in pairs(r.turtles) do
    t.liveness = "STALE"
    t.silent = math.max(t.silent or 0, 20)
  end
end

function registry.forget(r, id)
  r.turtles[id] = nil
  r.viewers[id] = nil
end

function registry.list(r, siteName)
  local out = {}
  for _, t in pairs(r.turtles) do
    if siteName == nil or t.site == siteName then out[#out + 1] = t end
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

-- Turtles that count for a site's throughput: present and able to work.
function registry.working(r, siteName)
  local n, idle = 0, 0
  for _, t in pairs(r.turtles) do
    if t.site == siteName and t.liveness ~= "LOST" and t.state ~= "PICKUP" and t.state ~= "FAULT" then
      n = n + 1
      if t.state == "IDLE" or t.state == "PARK" then idle = idle + 1 end
    end
  end
  return n, idle
end

function registry.counts(r)
  local c = { total = 0, ok = 0, fault = 0, pickup = 0, stale = 0, lost = 0 }
  for _, t in pairs(r.turtles) do
    c.total = c.total + 1
    if t.liveness == "LOST" then
      c.lost = c.lost + 1
    elseif t.liveness == "STALE" then
      c.stale = c.stale + 1
    elseif t.state == "FAULT" or t.fault then
      c.fault = c.fault + 1
    elseif t.state == "PICKUP" then
      c.pickup = c.pickup + 1
    else
      c.ok = c.ok + 1
    end
  end
  return c
end

function registry.viewer(r, id, cv, now)
  local v = r.viewers[id] or { id = id }
  v.cv = cv
  v.lastSeen = now
  r.viewers[id] = v
  return v
end

return registry
