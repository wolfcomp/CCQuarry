-- CCQuarry hub: scheduler, registry and UI for every site of one quarry.
package.path = "/ccquarry/src/?.lua;" .. package.path

local proto = require("common.proto")
local geom = require("common.geom")
local dims = require("common.dims")
local persist = require("common.persist")
local config = require("common.config")
local log = require("common.log")
local plan = require("hub.plan")
local sched = require("hub.scheduler")
local sites = require("hub.sites")
local registry = require("hub.registry")
local ui = require("hub.ui")
local cli = require("hub.cli")

local STATE_PATH = "/ccquarry/hub.state"
local UPDATER_PATH = "/ccquarry/update.lua"
local VERSION_SETTING = "ccquarry.version"
local PENDING_PUSH_SETTING = "ccquarry.pending_push"
local ANCHOR_PUSH_TIMEOUT = 300

local RETRY_IN = {
  all_leased = 15,
  paused = 10,
  site_finished = 60,
  site_suspended = 10,
  code_mismatch = 30,
  dim_unverified = 30,
  no_site_in_dimension = 60,
  outside_claims = 2,
  unregistered = 2,
}

local QUARRY_ALERTS = { STORAGE_FULL = true, NO_FUEL_IN_STORAGE = true }

local function wall() return os.epoch("utc") / 1000 end

log.configure({ path = "/ccquarry/hub.log", echo = false })

local H = {
  dirty = true,
  saveAt = 0,
  hints = {},
  alerts = {},
  rates = {},
}

-- Boot -----------------------------------------------------------------------------------------

local cfg, hadCfg = config.load(config.HUB_PATH, config.HUB_DEFAULTS)
H.cfg = cfg
H.limits = dims.merge(cfg.dims)
H.cv = settings.get(VERSION_SETTING)

local function planFromConfig()
  local p = plan.new(cfg.name, cfg.sector)
  for _, sc in ipairs(cfg.sites or {}) do
    local site, err = plan.addSite(p, sc.name, sc.dim, sc)
    if not site then
      log.error("config site %s: %s", tostring(sc.name), err)
    else
      for _, d in ipairs(sc.docks or {}) do plan.addDock(p, site.name, d, d.facing) end
      for _, rc in ipairs(sc.regions or {}) do
        local region, rerr = plan.addRegion(p, site.name, rc.min, rc.max, rc.name, rc.priority, H.limits)
        if not region then log.error("config region %s/%s: %s", site.name, tostring(rc.name), rerr) end
      end
    end
  end
  return p
end

do
  local saved, from = persist.load(STATE_PATH)
  if saved and saved.plan then
    H.plan = saved.plan
    H.sites = saved.sites or sites.new()
    H.reg = saved.registry or registry.new()
    if from then log.warn("hub.state restored from %s copy", from) end
  else
    H.plan = planFromConfig()
    H.sites = sites.new()
    H.reg = registry.new()
  end
  sites.resetForBoot(H.sites)
  registry.resetForBoot(H.reg)
  -- hub.cfg gives only the first list. After that, the operator changes the list in hub.state.
  if not H.plan.playerOres then
    H.plan.playerOres = {}
    for _, pattern in ipairs(cfg.playerOres or {}) do plan.addPlayerOre(H.plan, pattern) end
  end
end

H.ctx = proto.context({ q = H.plan.name, key = cfg.key, cv = H.cv })
H.dedup = proto.dedup(8)
H.outbox = proto.pending(proto.RETRY_INTERVAL, proto.RETRY_COUNT)
H.chunkCache = {}

-- Persistence and helpers ----------------------------------------------------------------------

function H.save()
  local ok, err = persist.save(STATE_PATH, {
    version = 1,
    plan = H.plan,
    sites = H.sites,
    registry = H.reg,
  }, { backup = true })
  if not ok then log.error("save failed: %s", tostring(err)) end
  H.saveAt = wall()
end

function H.changed()
  H.dirty = true
end

function H.planChanged()
  H.chunkCache = {}
  H.dirty = true
  H.save()
end

function H.site(name)
  return name and plan.site(H.plan, name)
end

function H.anchorPoints(siteName)
  local pts = {}
  for _, a in ipairs(sites.anchorsOf(H.sites, siteName)) do
    if a.pos then pts[#pts + 1] = a.pos end
  end
  return pts
end

function H.chunkSet(site)
  if not site then return nil end
  local set = H.chunkCache[site.name]
  if not set then
    set = plan.chunkSet(site, H.anchorPoints(site.name))
    H.chunkCache[site.name] = set
  end
  return set
end

local function send(to, msg, protocol)
  rednet.send(to, msg, protocol or proto.PROTOCOL)
end

function H.command(to, cmd, payload)
  payload = payload or {}
  payload.cmd = cmd
  local msg = H.ctx:msg("CMD", payload)
  H.outbox:add(to, msg, wall(), function(e)
    log.warn("CMD %s to %d got no ACK", cmd, e.to)
  end)
  send(to, msg)
end

function H.siteConfig(site, t)
  if not site then return nil end
  local junk = site.junk or cfg.junk
  return {
    name = site.name,
    dim = site.dim,
    lanes = plan.lanes(site),
    docks = site.docks,
    pickup = plan.pickup(site),
    protect = cfg.protect,
    junk = junk,
    junkEnabled = cfg.junkEnabled and #junk > 0,
    playerOres = H.plan.playerOres,
    limits = dims.get(H.limits, site.dim),
    minFreeSlots = cfg.minFreeSlots,
    refuelAt = cfg.refuelAt,
    fuelReserve = cfg.fuelReserve,
    autoRefuel = cfg.autoRefuel,
    enderChests = cfg.enderChests,
    paused = H.plan.paused or site.paused or (t and t.paused) or false,
    recalled = t and t.recalled or false,
  }
end

local function nearestSite(dim, pose)
  local best, bestDist
  for _, s in ipairs(plan.sitesInDim(H.plan, dim)) do
    local dist = math.huge
    if pose then
      for _, r in ipairs(s.regions) do
        dist = math.min(dist, geom.boxDistance(pose, r.min, r.max))
      end
    end
    if not best or dist < bestDist then best, bestDist = s, dist end
  end
  return best
end

local function addMined(t, unitId, blocks)
  blocks = tonumber(blocks) or 0
  if blocks <= 0 then return end
  local site, region = plan.findUnit(H.plan, unitId)
  if site then site.mined = (site.mined or 0) + blocks end
  if region then region.mined = (region.mined or 0) + blocks end
  if t then t.totals.mined = t.totals.mined + blocks end
end

local function addOres(t, unitId, ores)
  if type(ores) ~= "table" or #ores == 0 then return end
  local site = plan.findUnit(H.plan, unitId) or H.site(t and t.site)
  if not site then return end
  local added, dropped = plan.recordOres(site, ores)
  if added > 0 then log.info("%d player ore(s) found in %s by %s", added, site.name, t and tostring(t.id) or "?") end
  if dropped > 0 then
    log.warn("%d player ore(s) in %s not stored: the limit is %d, quarry ores clear frees space", dropped, site.name,
      plan.MAX_ORES)
  end
  if added > 0 then H.save() end
end

function H.pushOres()
  for id in pairs(H.reg.turtles) do H.command(id, "ores", { ores = H.plan.playerOres }) end
end

local function assignReply(req, payload)
  payload.leaseUntil = cfg.leaseTimeout
  return H.ctx:reply(req, "ASSIGN", payload)
end

local function noWork(req, reason, enter)
  return H.ctx:reply(req, "NO_WORK", { reason = reason, retryIn = RETRY_IN[reason] or 15, enter = enter })
end

-- Cells at the Park layer that other turtles hold or are on their way to.
local function parkOccupied(site, exceptId)
  local lanes = plan.lanes(site)
  local occupied = {}
  for _, o in pairs(H.reg.turtles) do
    if o.id ~= exceptId and o.site == site.name then
      if o.pose and lanes and o.pose.y == lanes.park then occupied[o.pose.x .. "," .. o.pose.z] = true end
      if o.enter then occupied[o.enter.x .. "," .. o.enter.z] = true end
    end
  end
  return occupied
end

local function workFor(t, req)
  local site = H.site(t.site)
  local gate = proto.isCommit(H.cv) and t.cv ~= H.cv
  local payload, reason = sched.request(H.plan, site, t, {
    live = site and sites.isLive(H.sites, site.name),
    gate = gate,
    chunkSet = H.chunkSet(site),
  })
  local enter
  if payload then
    t.unit = payload.unit
    t.cursor = payload.cursor
    t.noWork = nil
    t.enter = nil
    log.info("ASSIGN %s to %d", payload.unit, t.id)
    H.save()
  else
    if reason ~= t.noWork then
      t.noWork = reason
      log.info("NO_WORK %s to %d", tostring(reason), t.id)
    end
    -- Work is only given on routes inside the chunk list, so a turtle outside it is sent the
    -- shortest way into the region first.
    if reason == "outside_claims" and t.pose then
      enter = sched.entryPoint(H.plan, site, t.pose, parkOccupied(site, t.id))
      t.enter = enter
    else
      t.enter = nil
    end
  end
  return payload, reason, enter
end

-- Push flow (12.4) ------------------------------------------------------------------------------

local function sendNextAnchor(siteName)
  local q = H.push.anchors[siteName]
  if not q then return end
  q.current = table.remove(q.queue, 1)
  if q.current then
    q.sentAt = wall()
    H.command(q.current, "update", { ref = H.push.ref })
  else
    H.push.anchors[siteName] = nil
  end
end

function H.startPush(ref)
  H.push = { ref = ref, anchors = {} }
  log.info("push of %s to the fleet", ref or "branch tip")
  for id in pairs(H.reg.turtles) do H.command(id, "update", { ref = ref }) end
  for id in pairs(H.reg.viewers) do H.command(id, "update", { ref = ref }) end
  for _, site in ipairs(H.plan.sites) do
    local ids = {}
    for _, a in ipairs(sites.anchorsOf(H.sites, site.name)) do ids[#ids + 1] = a.id end
    H.push.anchors[site.name] = { queue = ids }
    sendNextAnchor(site.name)
  end
end

local function pushTick(now)
  if not H.push then return end
  for siteName, q in pairs(H.push.anchors) do
    if q.current and now - q.sentAt > ANCHOR_PUSH_TIMEOUT then
      log.warn("anchor %d did not come back on the new code; moving on", q.current)
      sendNextAnchor(siteName)
    end
  end
end

local function loadUpdater()
  local fn, err = loadfile(UPDATER_PATH, nil, _ENV)
  if not fn then return nil, err end
  return fn
end

-- Hub terminal only: no rednet path leads here, so no remote can start a fleet update.
function H.update(ref)
  local updater, err = loadUpdater()
  if not updater then
    print("Cannot load " .. UPDATER_PATH .. ": " .. tostring(err))
    return
  end
  local resolved
  if ref then resolved = updater("ref", "--ref", ref) else resolved = updater("ref") end
  local useRef = resolved or ref
  local changed
  if useRef then changed = updater("--ref", useRef) else changed = updater() end
  if changed == nil then
    print("Hub update failed: nothing is pushed.")
    return
  end
  local pushRef = proto.isCommit(useRef) and useRef or nil
  if changed > 0 then
    settings.set(PENDING_PUSH_SETTING, pushRef or "-")
    settings.save()
    H.save()
    print("Hub updated. Restarting on the new code, then pushing.")
    sleep(1)
    os.reboot()
  end
  H.cv = settings.get(VERSION_SETTING)
  H.ctx.cv = H.cv
  H.startPush(pushRef)
end

-- Actions shared by the terminal and the monitor ----------------------------------------------

local function scope(target)
  local list = {}
  if target == nil then
    for _, t in pairs(H.reg.turtles) do list[#list + 1] = t end
    return list, "all"
  end
  local id = tonumber(target)
  if id then
    local t = H.reg.turtles[id]
    if t then list[1] = t end
    return list, "turtle"
  end
  for _, t in pairs(H.reg.turtles) do
    if t.site == target then list[#list + 1] = t end
  end
  return list, "site"
end

H.actions = {}

function H.actions.pause(target)
  local list, kind = scope(target)
  if kind == "all" then H.plan.paused = true end
  if kind == "site" then
    local s = H.site(target)
    if not s then return false, "no site or turtle " .. tostring(target) end
    s.paused = true
  end
  if kind == "turtle" and #list == 0 then return false, "no turtle " .. tostring(target) end
  for _, t in ipairs(list) do
    if kind == "turtle" then t.paused = true end
    H.command(t.id, "pause")
  end
  H.planChanged()
  return true, ("paused %d turtle(s)"):format(#list)
end

-- A pause of the quarry or of a site covers the target of a narrower resume. Without this the
-- target stays paused, so the wider pause goes down one level to everything except the target.
local function narrowQuarryPause()
  if not H.plan.paused then return end
  H.plan.paused = false
  for _, s in ipairs(H.plan.sites) do s.paused = true end
end

function H.actions.resume(target)
  local list, kind = scope(target)
  if kind == "all" then
    H.plan.paused = false
    for _, s in ipairs(H.plan.sites) do s.paused = false end
  end
  if kind == "site" then
    local s = H.site(target)
    if not s then return false, "no site or turtle " .. tostring(target) end
    narrowQuarryPause()
    s.paused = false
  end
  if kind == "turtle" and #list == 0 then return false, "no turtle " .. tostring(target) end
  if kind == "turtle" then
    narrowQuarryPause()
    local s = H.site(list[1].site)
    if s and s.paused then
      s.paused = false
      for _, o in pairs(H.reg.turtles) do
        if o.site == s.name and o ~= list[1] then o.paused = true end
      end
    end
  end
  for _, t in ipairs(list) do
    t.paused = false
    t.recalled = false
    t.fault = nil
    H.command(t.id, "resume")
  end
  H.planChanged()
  return true, ("resumed %d turtle(s)"):format(#list)
end

function H.actions.recall(target)
  local list, kind = scope(target)
  if kind == "site" and not H.site(target) then return false, "no site or turtle " .. tostring(target) end
  if kind == "turtle" and #list == 0 then return false, "no turtle " .. tostring(target) end
  for _, t in ipairs(list) do
    t.recalled = true
    H.command(t.id, "recall")
  end
  H.planChanged()
  return true, ("recalled %d turtle(s)"):format(#list)
end

function H.actions.abort(siteName)
  if siteName then
    local s = H.site(siteName)
    if not s then return false, "no site " .. siteName end
    s.finished = true
  else
    H.plan.finished = true
  end
  local list = scope(siteName)
  for _, t in ipairs(list) do H.command(t.id, "abort") end
  H.planChanged()
  return true, ("aborted %s, recalled %d turtle(s)"):format(siteName or "the quarry", #list)
end

function H.actions.move(id, siteName)
  id = tonumber(id)
  local t = id and H.reg.turtles[id]
  if not t then return false, "no turtle " .. tostring(id) end
  local target = H.site(siteName)
  if not target then return false, "no site " .. tostring(siteName) end
  if t.site == target.name then return false, "turtle " .. id .. " is already in " .. target.name end
  t.moveTarget = target.name
  H.command(id, "move", { site = target.name, dim = target.dim })
  H.planChanged()
  return true, ("turtle %d will go to its pickup point; carry it to %s (%s)"):format(id, target.name, dims.shortName(target.dim))
end

function H.actions.forget(id)
  id = tonumber(id)
  if not id or not H.reg.turtles[id] then return false, "no turtle " .. tostring(id) end
  sched.forget(H.plan, id)
  registry.forget(H.reg, id)
  H.outbox:dropTo(id)
  H.dedup:forget(id)
  H.planChanged()
  return true, "forgot turtle " .. id .. " and released its leases"
end

local function revokeAll(list)
  for _, e in ipairs(list) do
    send(e.turtle, H.ctx:msg("REVOKE", { unit = e.unit }))
    local t = H.reg.turtles[e.turtle]
    if t and t.unit == e.unit then t.unit = nil end
  end
  return #list
end

function H.actions.recheck(siteName, regionName)
  local site = H.site(siteName)
  if not site then return false, "no site " .. tostring(siteName) end
  local regions = site.regions
  if regionName then
    local r = plan.region(site, regionName)
    if not r then return false, "no region " .. regionName .. " in " .. site.name end
    regions = { r }
  end
  local revoked = 0
  for _, r in ipairs(regions) do
    revoked = revoked + revokeAll(sched.recheck(site, r))
  end
  log.info("recheck of %s%s: %d leases revoked", site.name, regionName and ("/" .. regionName) or "", revoked)
  H.planChanged()
  return true, ("recheck %s%s: every band is walked again"):format(site.name, regionName and ("/" .. regionName) or "")
end

-- turtleId, if given, gets the sector next through the lastSector affinity of the scheduler.
function H.actions.recheckSector(siteName, regionName, i, turtleId)
  local site = H.site(siteName)
  if not site then return false, "no site " .. tostring(siteName) end
  local r = plan.region(site, regionName or "")
  if not r then return false, "no region " .. tostring(regionName) .. " in " .. site.name end
  local s = plan.sector(r, tonumber(i) or -1)
  if not s then return false, ("no sector %s in %s/%s"):format(tostring(i), site.name, r.name) end
  local t = H.reg.turtles[tonumber(turtleId) or -1]
  local revoked = revokeAll(sched.recheckSector(H.plan, site, r, s, t and t.id))
  if t then t.lastSector = { site = site.name, region = r.name, i = s.i } end
  log.info("recheck of %s/%s/s%d for %s: %d leases revoked", site.name, r.name, s.i,
    t and ("turtle " .. t.id) or "any turtle", revoked)
  H.planChanged()
  return true, ("recheck %s/%s s%d: every band is walked again"):format(site.name, r.name, s.i)
end

function H.actions.layout(siteName)
  local site = H.site(siteName)
  if not site then return false, "no site " .. tostring(siteName) end
  local changes, revoked = plan.separateRegions(H.plan, site.name)
  if #changes == 0 then return true, "no regions of " .. site.name .. " overlap" end
  revokeAll(revoked)
  local parts = {}
  for _, c in ipairs(changes) do
    parts[#parts + 1] = c.from .. " -> " .. (#c.into > 0 and table.concat(c.into, ",") or "removed")
  end
  log.info("layout of %s: %s; %d leases revoked", site.name, table.concat(parts, "; "), #revoked)
  H.planChanged()
  return true, ("layout %s: %s"):format(site.name, table.concat(parts, "; "))
end

function H.actions.retry(unitId)
  local ok, err = sched.retry(H.plan, unitId)
  if not ok then return false, err end
  H.planChanged()
  return true, unitId .. " is PENDING again"
end

function H.actions.release(id)
  id = tonumber(id)
  if not id or not H.reg.turtles[id] then return false, "no turtle " .. tostring(id) end
  H.command(id, "release")
  return true, "turtle " .. id .. " will release its unit"
end

function H.actions.reboot(id)
  id = tonumber(id)
  if not id or not H.reg.turtles[id] then return false, "no turtle " .. tostring(id) end
  H.command(id, "reboot")
  return true, "turtle " .. id .. " will reboot"
end

function H.actions.relocate(id)
  id = tonumber(id)
  if not id or not H.reg.turtles[id] then return false, "no turtle " .. tostring(id) end
  H.command(id, "relocate")
  return true, "turtle " .. id .. " will reboot and take its position and facing from GPS"
end

-- Message handlers -----------------------------------------------------------------------------

local handlers = {}
-- Only these get a reply, so only these go through the reply cache.
local REQUESTS = {
  HELLO = true, REQUEST_WORK = true, PROGRESS = true, UNIT_DONE = true, RELEASE = true,
  DOCK_REQUEST = true, DOCK_RELEASE = true, FAULT = true, ANCHOR_HELLO = true, CV_QUERY = true,
  VIEW_HELLO = true, OP = true,
}

local function handleDone(id, t, d, now)
  addOres(t, d.unit, d.ores)
  local ok, site, region, s = sched.done(H.plan, d.unit, id, d.skipped and #d.skipped or nil)
  addMined(t, d.unit, d.blocksMined)
  if ok then
    log.info("DONE %s by %d", d.unit, id)
    if t then
      t.lastSector = { site = site.name, region = region.name, i = s.i }
      if t.unit == d.unit then t.unit = nil end
    end
    if plan.siteComplete(site) then
      site.finished = true
      log.info("site %s finished", site.name)
    end
  end
  return ok
end

function handlers.HELLO(id, msg, now)
  local t = registry.hello(H.reg, id, msg, now)
  for _, d in ipairs(msg.done or {}) do handleDone(id, t, d, now) end

  local site = H.site(t.site)
  if t.moveTarget then
    local target = H.site(t.moveTarget)
    if target and msg.dimVerified and target.dim == msg.dim then
      site = target
      t.moveTarget = nil
      t.totals.moves = t.totals.moves + 1
    end
  end
  if site and site.dim ~= msg.dim then site = nil end
  if not site and msg.dimVerified then site = nearestSite(msg.dim, msg.pose) end
  -- A turtle that left a site (moved to its pickup dock, then carried away) frees that dock.
  for _, s in ipairs(H.plan.sites) do
    if s ~= site then sched.dockRelease(s, id) end
  end
  t.site = site and site.name or nil

  local leaseCheck = sched.reconcile(H.plan, id, msg.heldUnit, msg.cursor)
  local unit
  if leaseCheck == "held" then
    local us, ur, usec = plan.findUnit(H.plan, msg.heldUnit)
    if us ~= site then
      sched.release(H.plan, msg.heldUnit, id, msg.cursor)
      leaseCheck = "revoked"
    else
      unit = plan.unitPayload(us, ur, usec)
    end
  end
  if leaseCheck ~= "held" then t.unit = nil end
  if site then sites.heard(H.sites, site.name, now) end
  log.info("HELLO %d (%s) in %s, site %s, lease %s", id, tostring(msg.label), dims.shortName(msg.dim),
    tostring(t.site), tostring(leaseCheck))
  H.save()
  H.changed()
  return H.ctx:reply(msg, "WELCOME", {
    site = t.site,
    siteCfg = H.siteConfig(site, t),
    timeouts = {
      heartbeat = cfg.heartbeat,
      leaseTimeout = cfg.leaseTimeout,
      staleAfter = cfg.staleAfter,
      lostAfter = cfg.lostAfter,
    },
    leaseCheck = leaseCheck,
    unit = unit,
    reason = not site and (msg.dimVerified and "no_site_in_dimension" or "dim_unverified") or nil,
  })
end

function handlers.HEARTBEAT(id, msg, now)
  local t = registry.heartbeat(H.reg, id, msg, now)
  if not t then return end
  if t.site then
    sites.heard(H.sites, t.site, now)
    local site = H.site(t.site)
    if site then sched.dockRenew(site, id) end
  end
  -- A REVOKE goes out once and can get lost. The turtle then digs on while the hub gives its
  -- sector to another turtle, so each heartbeat sends the REVOKE again. A turtle in FAULT does
  -- not move, and RESUME sends HELLO, which revokes the unit.
  if msg.heldUnit and not sched.renew(H.plan, msg.heldUnit, id) and msg.state ~= "FAULT" then
    if t.revoked ~= msg.heldUnit then
      t.revoked = msg.heldUnit
      log.warn("REVOKE %s to %d again: it is not the holder", msg.heldUnit, id)
    end
    send(id, H.ctx:msg("REVOKE", { unit = msg.heldUnit }))
  end
  H.changed()
end

function handlers.REQUEST_WORK(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  if not t then return noWork(msg, "unregistered") end
  if msg.pose then t.pose = msg.pose end
  t.cv = msg.cv
  if t.site then sites.heard(H.sites, t.site, now) end
  local payload, reason, enter = workFor(t, msg)
  H.changed()
  if payload then return assignReply(msg, payload) end
  return noWork(msg, reason, enter)
end

function handlers.PROGRESS(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  if t and t.site then sites.heard(H.sites, t.site, now) end
  addOres(t, msg.unit, msg.ores)
  local res = sched.progress(H.plan, msg.unit, id, msg.cursor, msg.skipped and #msg.skipped or nil)
  addMined(t, msg.unit, msg.blocksMined)
  if t then t.cursor = msg.cursor end
  H.changed()
  if res == "revoked" then return H.ctx:reply(msg, "REVOKE", { unit = msg.unit }) end
  return H.ctx:reply(msg, "ACK", {})
end

function handlers.UNIT_DONE(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  if t and t.site then sites.heard(H.sites, t.site, now) end
  handleDone(id, t, msg, now)
  local nextUnit
  if t then
    if msg.pose then t.pose = msg.pose end
    nextUnit = workFor(t, msg)
    if nextUnit then nextUnit.leaseUntil = cfg.leaseTimeout end
  end
  H.save()
  H.changed()
  return H.ctx:reply(msg, "ACK", { next = nextUnit })
end

function handlers.RELEASE(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  sched.release(H.plan, msg.unit, id, msg.cursor)
  if t and t.unit == msg.unit then t.unit = nil end
  log.info("RELEASE %s by %d (%s)", tostring(msg.unit), id, tostring(msg.reason))
  H.save()
  H.changed()
  return H.ctx:reply(msg, "ACK", {})
end

function handlers.SERVICED(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  if not t then return end
  t.totals.services = t.totals.services + 1
  t.totals.items = t.totals.items + (tonumber(msg.items) or 0)
  t.totals.fuelDrawn = t.totals.fuelDrawn + (tonumber(msg.fuelDrawn) or 0)
  if msg.fuel then t.fuel = msg.fuel end
  H.changed()
end

function handlers.DOCK_REQUEST(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  local site = t and H.site(t.site)
  if not site then return H.ctx:reply(msg, "DOCK_WAIT", { position = 0, noDocks = true }) end
  local res, err = sched.dockRequest(site, id)
  if not res then return H.ctx:reply(msg, "DOCK_WAIT", { position = 0, noDocks = err == "no_docks" }) end
  if res.dock then
    H.save()
    return H.ctx:reply(msg, "DOCK_GRANT", { dock = res.dock, pos = res.pos })
  end
  return H.ctx:reply(msg, "DOCK_WAIT", { position = res.wait })
end

function handlers.DOCK_RELEASE(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  local site = t and H.site(t.site)
  if site then sched.dockRelease(site, id, msg.dock) end
  H.save()
  return H.ctx:reply(msg, "ACK", {})
end

local DIR_DY = { up = 1, down = -1 }

function handlers.BLOCKED(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  if not t or not msg.pose then return end
  t.blockedAt = now
  local target
  if DIR_DY[msg.dir] then
    target = { x = msg.pose.x, y = msg.pose.y + DIR_DY[msg.dir], z = msg.pose.z }
  else
    target = geom.ahead(msg.pose, msg.pose.facing)
    target.y = msg.pose.y
  end
  local site = H.site(t.site)
  local lanes = site and plan.lanes(site)
  for _, o in pairs(H.reg.turtles) do
    if o.id ~= id and o.site == t.site and geom.samePos(o.pose, target) then
      local blocked = o.blockedAt and now - o.blockedAt < 10
      if o.state == "IDLE" or o.state == "PARK" or blocked then
        local move = (lanes and o.pose.y < lanes.park) and "park" or "aside"
        send(o.id, H.ctx:msg("YIELD", { move = move }))
        log.info("YIELD %s to %d (blocking %d)", move, o.id, id)
      end
      return
    end
  end
end

function handlers.FAULT(id, msg, now)
  local t = registry.heard(H.reg, id, now)
  if t then
    t.fault = { code = msg.code, message = msg.message, at = now }
    t.totals.faults = t.totals.faults + 1
    if msg.pose then t.pose = msg.pose end
  end
  addOres(t, msg.unit, msg.ores)
  if msg.fatal and msg.unit then
    sched.fail(H.plan, msg.unit, id)
    H.save()
  end
  log.warn("FAULT %d %s: %s", id, tostring(msg.code), tostring(msg.message))
  H.changed()
  return H.ctx:reply(msg, "ACK", {})
end

function handlers.ANCHOR_HELLO(id, msg, now)
  local site = H.site(msg.site)
  local ok, err = sites.anchorHello(H.sites, id, site, msg, now)
  if not ok then
    log.warn("anchor %d refused: %s", id, err)
    return H.ctx:reply(msg, "ACK", { ok = false, error = err })
  end
  H.chunkCache[site.name] = nil
  if H.push then
    local q = H.push.anchors[site.name]
    if q and q.current == id and (not H.push.ref or msg.cv == H.push.ref) then sendNextAnchor(site.name) end
  end
  H.changed()
  return H.ctx:reply(msg, "ACK", { ok = true, dim = site.dim })
end

function handlers.ANCHOR_BEAT(id, msg, now)
  local a = sites.anchorBeat(H.sites, id, now)
  if a then a.cv = msg.cv end
end

function handlers.CV_QUERY(id, msg)
  return H.ctx:reply(msg, "ACK", {})
end

function handlers.VIEW_HELLO(id, msg, now)
  registry.viewer(H.reg, id, msg.cv, now)
  return H.ctx:reply(msg, "ACK", {})
end

-- update is not in the viewer's command set, so no remote can start a fleet update.
local OP_ACTIONS = { pause = true, resume = true, recall = true }

function handlers.OP(id, msg)
  if not cfg.operatorKey or msg.opKey ~= cfg.operatorKey then
    return H.ctx:reply(msg, "ACK", { ok = false, error = "operator key refused" })
  end
  if not OP_ACTIONS[msg.action] then return H.ctx:reply(msg, "ACK", { ok = false, error = "unknown action" }) end
  local ok, text = H.actions[msg.action](msg.target)
  log.info("viewer %d: %s %s", id, msg.action, tostring(msg.target))
  return H.ctx:reply(msg, "ACK", { ok = ok, text = text })
end

function handlers.ACK(id, msg)
  if msg.re then H.outbox:resolve(msg.re) end
end

local function dispatch(id, msg)
  if not proto.allowed(id, cfg.whitelist) then return end
  local ok, how = proto.check(msg, H.plan.name, cfg.key)
  if not ok then return end
  local h = handlers[msg.t]
  if not h then return end
  if REQUESTS[msg.t] then
    local cached = H.dedup:get(id, msg.seq)
    if cached then
      send(id, cached)
      return
    end
  end
  local now = wall()
  local okCall, reply = pcall(h, id, msg, now)
  if not okCall then
    log.error("handler %s from %d: %s", msg.t, id, tostring(reply))
    return
  end
  if reply then
    if REQUESTS[msg.t] then H.dedup:put(id, msg.seq, reply) end
    send(id, reply)
  end
end

-- Loops ----------------------------------------------------------------------------------------

local function siteNames()
  local names = {}
  for _, s in ipairs(H.plan.sites) do names[#names + 1] = s.name end
  return names
end

local function computeAlerts()
  local alerts = {}
  local counts = {}
  for _, t in pairs(H.reg.turtles) do
    if t.fault and t.liveness ~= "LOST" and QUARRY_ALERTS[t.fault.code] then
      counts[t.fault.code] = (counts[t.fault.code] or 0) + 1
    end
  end
  for code, n in pairs(counts) do alerts[#alerts + 1] = ("%s (%d turtles)"):format(code, n) end
  table.sort(alerts)
  H.alerts = alerts
end

local function netLoop()
  while true do
    local id, msg, protocol = rednet.receive()
    if protocol == proto.PROTOCOL or protocol == proto.VIEW then dispatch(id, msg) end
  end
end

local function tickLoop()
  local last = wall()
  while true do
    sleep(1)
    local now = wall()
    local dt = math.min(now - last, 5)
    last = now
    local saveNow = false

    for _, c in ipairs(sites.update(H.sites, siteNames(), now, cfg.siteSuspendAfter)) do
      log.info("site %s: %s -> %s", c.site, c.from, c.to)
      H.changed()
    end
    for _, site in ipairs(H.plan.sites) do
      if sites.isLive(H.sites, site.name) then
        sites.advance(H.sites, site.name, dt)
        for _, e in ipairs(sched.tick(site, dt, cfg.leaseTimeout)) do
          log.warn("lease %s of %d expired", e.unit, e.turtle)
          send(e.turtle, H.ctx:msg("REVOKE", { unit = e.unit }))
          local t = H.reg.turtles[e.turtle]
          if t and t.unit == e.unit then t.unit = nil end
          saveNow = true
        end
        for _, e in ipairs(sched.dockTick(site, dt, cfg.dockLeaseTimeout)) do
          log.warn("dock %d lease of %d expired", e.dock, e.turtle)
          saveNow = true
        end
      end
    end
    for _, c in ipairs(registry.tick(H.reg, function(name)
      if not H.site(name) then return nil end
      return sites.isLive(H.sites, name) and dt or 0
    end, dt, cfg.staleAfter, cfg.lostAfter)) do
      log.info("turtle %d: %s -> %s", c.id, c.from, c.to)
      H.changed()
    end

    for _, e in ipairs((H.outbox:due(now))) do send(e.to, e.msg) end
    pushTick(now)
    computeAlerts()

    if saveNow or now - H.saveAt >= 5 then H.save() end
  end
end

local function planLoop()
  while true do
    sleep(60)
    local entries = {}
    local fleetSum, fleetN = 0, 0
    for _, site in ipairs(H.plan.sites) do
      local working, idle = registry.working(H.reg, site.name)
      sites.sample(H.sites, site.name, site.mined or 0, working)
      local rate15 = sites.turtleRate(H.sites, site.name, 15)
      local rate5 = sites.siteRate(H.sites, site.name, 5)
      local remaining = plan.siteRemaining(site)
      H.rates[site.name] = { rate5 = rate5, rate15 = rate15, remaining = remaining, turtles = working }
      if rate15 then
        fleetSum = fleetSum + rate15
        fleetN = fleetN + 1
      end
      if not site.finished then
        entries[#entries + 1] = { name = site.name, remaining = remaining, rate = rate15, turtles = working, idle = idle }
      end
    end
    local fleetRate = fleetN > 0 and fleetSum / fleetN or nil
    for name, r in pairs(H.rates) do
      r.eta = sites.eta(r.remaining, r.rate15 or fleetRate, r.turtles)
    end
    local hint = sites.hint(entries, fleetRate)
    H.hints = hint and { hint } or {}
    H.changed()
  end
end

local function uiLoop()
  while true do
    if H.dirty and H.monitor then
      H.dirty = false
      local ok, err = pcall(ui.draw, H)
      if not ok then log.error("ui: %s", tostring(err)) end
    end
    sleep(0.5)
  end
end

local function touchLoop()
  while true do
    local _, side, x, y = os.pullEvent("monitor_touch")
    if H.monitor and side == H.monitorSide then
      local ok, err = pcall(ui.touch, H, x, y)
      if not ok then log.error("touch: %s", tostring(err)) end
      H.dirty = true
    end
  end
end

local function snapshot()
  local snap = { sites = {}, turtles = {}, alerts = H.alerts, hints = H.hints, progress = plan.quarryProgress(H.plan) }
  for _, s in ipairs(H.plan.sites) do
    local r = H.rates[s.name] or {}
    snap.sites[#snap.sites + 1] = {
      name = s.name,
      dim = s.dim,
      state = sites.get(H.sites, s.name).state,
      progress = plan.siteProgress(s),
      eta = r.eta,
      turtles = #registry.list(H.reg, s.name),
      paused = s.paused,
      finished = s.finished,
    }
  end
  for _, t in ipairs(registry.list(H.reg)) do
    snap.turtles[#snap.turtles + 1] = {
      id = t.id,
      label = t.label,
      site = t.site,
      state = t.state,
      liveness = t.liveness,
      fuel = t.fuel,
      fuelLimit = t.fuelLimit,
      freeSlots = t.freeSlots,
      fault = t.fault and t.fault.code,
      unit = t.unit,
    }
  end
  snap.paused = H.plan.paused
  return snap
end

local function viewLoop()
  while true do
    rednet.broadcast(H.ctx:msg("SNAPSHOT", { snap = snapshot() }), proto.VIEW)
    sleep(5)
  end
end

local function inputLoop()
  cli.run(H)
end

-- Start ----------------------------------------------------------------------------------------

local modem = peripheral.find("modem", function(_, m) return m.isWireless() end)
if not modem then error("CCQuarry hub needs an ender modem", 0) end
H.modemSide = peripheral.getName(modem)
rednet.open(H.modemSide)
rednet.host(proto.PROTOCOL, "hub:" .. H.plan.name)

local mon = peripheral.find("monitor")
if mon then
  H.monitor = mon
  H.monitorSide = peripheral.getName(mon)
end

function H.rehost(newName)
  pcall(rednet.unhost, proto.PROTOCOL)
  rednet.host(proto.PROTOCOL, "hub:" .. newName)
  H.ctx.q = newName
end

if not hadCfg then log.warn("no %s found: using defaults (name main, key change-me)", config.HUB_PATH) end
log.info("hub %s up on %s, code %s", H.plan.name, H.modemSide, tostring(H.cv))

local pending = settings.get(PENDING_PUSH_SETTING)
if pending then
  settings.unset(PENDING_PUSH_SETTING)
  settings.save()
  H.startPush(pending ~= "-" and pending or nil)
end

H.save()
parallel.waitForAny(netLoop, tickLoop, planLoop, uiLoop, touchLoop, viewLoop, inputLoop)
rednet.unhost(proto.PROTOCOL)
H.save()
