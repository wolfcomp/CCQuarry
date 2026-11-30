-- Site liveness, anchor registry, rates, ETAs and rebalance hints. No CC APIs.

local sites = {}

sites.SAMPLES = 16
sites.HINT_GAIN = 0.10

function sites.new()
  return { sites = {}, anchors = {} }
end

function sites.get(st, name)
  local rec = st.sites[name]
  if not rec then
    rec = { state = "UNKNOWN", lastHeard = nil, liveTime = 0, samples = {} }
    st.sites[name] = rec
  end
  return rec
end

-- After a hub boot nothing is known to be loaded, so lease clocks wait until a site speaks.
function sites.resetForBoot(st)
  for _, rec in pairs(st.sites) do
    rec.state = "UNKNOWN"
    rec.lastHeard = nil
  end
  for _, a in pairs(st.anchors) do a.lastSeen = nil end
end

function sites.heard(st, name, now)
  if not name then return end
  sites.get(st, name).lastHeard = now
end

function sites.isLive(st, name)
  return name ~= nil and sites.get(st, name).state == "LIVE"
end

-- now is wall seconds; returns the list of state changes.
function sites.update(st, names, now, suspendAfter)
  local changes = {}
  for _, name in ipairs(names) do
    local rec = sites.get(st, name)
    local nextState = rec.state
    if rec.lastHeard and now - rec.lastHeard < suspendAfter then
      nextState = "LIVE"
    elseif rec.state == "LIVE" then
      nextState = "SUSPENDED"
    end
    if nextState ~= rec.state then
      changes[#changes + 1] = { site = name, from = rec.state, to = nextState }
      rec.state = nextState
    end
  end
  return changes
end

function sites.advance(st, name, dt)
  local rec = sites.get(st, name)
  if rec.state == "LIVE" then rec.liveTime = rec.liveTime + dt end
end

-- Anchors -----------------------------------------------------------------------------------

-- An anchor with no dimension of its own adopts the site's dimension from the reply.
function sites.anchorHello(st, id, site, msg, now)
  if not site then return false, "no site " .. tostring(msg.site) end
  if msg.dim and msg.dim ~= site.dim then
    return false, ("anchor says %s but site %s is in %s"):format(msg.dim, site.name, site.dim)
  end
  st.anchors[id] = {
    id = id,
    site = site.name,
    dim = site.dim,
    pos = msg.pos,
    cv = msg.cv,
    lastSeen = now,
  }
  sites.heard(st, site.name, now)
  return true
end

function sites.anchorBeat(st, id, now)
  local a = st.anchors[id]
  if not a then return nil end
  a.lastSeen = now
  sites.heard(st, a.site, now)
  return a
end

function sites.anchorsOf(st, siteName)
  local out = {}
  for _, a in pairs(st.anchors) do
    if a.site == siteName then out[#out + 1] = a end
  end
  table.sort(out, function(a, b) return a.id < b.id end)
  return out
end

-- Rates and ETAs ------------------------------------------------------------------------------

-- Called once per minute with the site's cumulative mined block count and turtle count.
function sites.sample(st, name, mined, turtles)
  local rec = sites.get(st, name)
  rec.samples[#rec.samples + 1] = { t = rec.liveTime, mined = mined, turtles = turtles }
  while #rec.samples > sites.SAMPLES do table.remove(rec.samples, 1) end
end

local function window(rec, minutes)
  local last = rec.samples[#rec.samples]
  if not last then return nil end
  local first
  for i = #rec.samples - 1, 1, -1 do
    local s = rec.samples[i]
    first = s
    if last.t - s.t >= minutes * 60 then break end
  end
  if not first or last.t - first.t < 30 then return nil end
  return first, last
end

-- Blocks per live minute for the whole site.
function sites.siteRate(st, name, minutes)
  local first, last = window(sites.get(st, name), minutes)
  if not first then return nil end
  return (last.mined - first.mined) / ((last.t - first.t) / 60)
end

-- Blocks per live minute per turtle.
function sites.turtleRate(st, name, minutes)
  local rec = sites.get(st, name)
  local first, last = window(rec, minutes)
  if not first then return nil end
  local turtleMinutes, n = 0, 0
  for _, s in ipairs(rec.samples) do
    if s.t >= first.t then
      turtleMinutes = turtleMinutes + s.turtles
      n = n + 1
    end
  end
  local avg = n > 0 and turtleMinutes / n or 0
  if avg <= 0 then return nil end
  return (last.mined - first.mined) / ((last.t - first.t) / 60) / avg
end

-- eta in minutes; math.huge when work is left and nobody can do it.
function sites.eta(remaining, rate, turtles)
  if remaining <= 0 then return 0 end
  if not rate or rate <= 0 or turtles <= 0 then return math.huge end
  return remaining / (rate * turtles)
end

-- entries: { name, remaining, rate (per turtle, may be nil), turtles, idle }
-- fleetRate fills in for sites with no history.
function sites.hint(entries, fleetRate, gain)
  gain = gain or sites.HINT_GAIN
  if #entries < 2 then return nil end
  local function rateOf(e) return e.rate or fleetRate end
  local function etaWith(e, delta)
    return sites.eta(e.remaining, rateOf(e), e.turtles + delta)
  end

  local worst, worstEta
  local currentMax = 0
  for _, e in ipairs(entries) do
    local eta = etaWith(e, 0)
    if eta > currentMax then currentMax = eta end
    if e.remaining > 0 and (not worstEta or eta > worstEta) then worst, worstEta = e, eta end
  end
  if not worst or not fleetRate and not worst.rate then return nil end

  local best
  for _, from in ipairs(entries) do
    if from ~= worst and from.turtles > 0 then
      local newMax = 0
      for _, e in ipairs(entries) do
        local delta = (e == from and -1) or (e == worst and 1) or 0
        local eta = etaWith(e, delta)
        if eta > newMax then newMax = eta end
      end
      local improves
      if currentMax == math.huge then
        improves = newMax < math.huge
      else
        improves = newMax < currentMax * (1 - gain)
      end
      local priority = (from.idle or 0) > 0 and 0 or 1
      if improves and (not best or priority < best.priority or priority == best.priority and newMax < best.after) then
        best = { from = from.name, to = worst.name, before = currentMax, after = newMax, priority = priority }
      end
    end
  end
  if best then best.priority = nil end
  return best
end

function sites.formatMinutes(m)
  if not m then return "--" end
  if m == math.huge then return "inf" end
  m = math.floor(m + 0.5)
  if m >= 60 then return ("%dh%02dm"):format(math.floor(m / 60), m % 60) end
  return m .. "m"
end

return sites
