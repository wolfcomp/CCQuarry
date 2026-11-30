-- Scheduler: eligibility rules (5.3), leases counted in live seconds, dock queues. No CC APIs.

local geom = require("common.geom")
local plan = require("hub.plan")

local sched = {}

-- A queued turtle asks again every few seconds; one that stops asking leaves the queue.
sched.DOCK_QUEUE_TIMEOUT = 30

local function eligible(region, s)
  return not plan.sectorDone(region, s) and s.h == nil and not s.f
end

local function entryOf(region, s)
  return { x = s.x1, y = plan.band(region, s.d).walkY, z = s.z1 }
end

function sched.holding(p, turtleId)
  for _, site in ipairs(p.sites) do
    for _, region in ipairs(site.regions) do
      for _, s in ipairs(region.sectors) do
        if s.h == turtleId then return site, region, s end
      end
    end
  end
  return nil
end

-- Rules 3 to 7 of 5.3: sector exclusivity, top-down order (only the current band of a sector
-- is ever eligible), affinity, region priority, then nearest with the shallowest band.
function sched.pick(site, turtle, chunkSet)
  local last = turtle.lastSector
  if last and last.site == site.name then
    local r = plan.region(site, last.region)
    local s = r and plan.sector(r, last.i)
    if s and eligible(r, s) then return r, s end
  end

  local pos = turtle.pose
  local best, bestRegion, bestKey
  local outside = false
  for ri, region in ipairs(site.regions) do
    for _, s in ipairs(region.sectors) do
      if eligible(region, s) then
        local entry = entryOf(region, s)
        if chunkSet and pos and not plan.routeInside(chunkSet, pos, entry) then
          outside = true
        else
          -- After a recheck every sector is PENDING and nearest-first scatters the turtles, so a
          -- swept region gives its sectors out row by row from the min corner.
          local key = {
            region.priority,
            region.sweep and 0 or 1,
            region.sweep and s.i or (pos and geom.manhattan(pos, entry) or 0),
            s.d,
            ri,
            s.i,
          }
          local better = not bestKey
          if bestKey then
            for k = 1, #key do
              if key[k] ~= bestKey[k] then
                better = key[k] < bestKey[k]
                break
              end
            end
          end
          if better then best, bestRegion, bestKey = s, region, key end
        end
      end
    end
  end
  if best then return bestRegion, best end
  if outside then return nil, "outside_claims" end
  if plan.siteComplete(site) then return nil, "site_finished" end
  return nil, "all_leased"
end

local function isShaft(region, sx, sz, x, z)
  return (x - region.min.x) % sx == 0 and (z - region.min.z) % sz == 0
end

-- Where a turtle outside the chunk list enters the site: the nearest region cell, searched in
-- growing rings so it is never a sector shaft (parked turtles wait above those) and never a
-- cell in occupied ("x,z" of other turtles that wait or enter at the Park layer).
function sched.entryPoint(p, site, pos, occupied)
  local bestRegion, bx, bz, bestD
  for _, r in ipairs(site.regions) do
    local x = math.max(r.min.x, math.min(r.max.x, pos.x))
    local z = math.max(r.min.z, math.min(r.max.z, pos.z))
    local d = math.abs(x - pos.x) + math.abs(z - pos.z)
    if not bestD or d < bestD then bestRegion, bx, bz, bestD = r, x, z, d end
  end
  if not bestRegion then return nil end
  local r = bestRegion
  local reach = math.max(r.max.x - r.min.x, r.max.z - r.min.z)
  for ring = 0, reach do
    for dx = -ring, ring do
      for dz = -ring, ring do
        if math.max(math.abs(dx), math.abs(dz)) == ring then
          local x, z = bx + dx, bz + dz
          if x >= r.min.x and x <= r.max.x and z >= r.min.z and z <= r.max.z
            and not isShaft(r, p.sector.x, p.sector.z, x, z) and not (occupied and occupied[x .. "," .. z]) then
            return { x = x, z = z }
          end
        end
      end
    end
  end
  return { x = bx, z = bz }
end

-- ctx: { live = site is LIVE, gate = code versions differ, chunkSet = allowed chunks }
function sched.request(p, site, turtle, ctx)
  if not site then return nil, "no_site_in_dimension" end
  if not turtle.dimVerified then return nil, "dim_unverified" end
  if ctx.gate then return nil, "code_mismatch" end
  if p.finished or site.finished then return nil, "site_finished" end
  if p.paused or site.paused or turtle.paused or turtle.recalled then return nil, "paused" end
  if not ctx.live then return nil, "site_suspended" end

  -- A turtle that asks again while it holds a lease lost the ASSIGN; give it the same unit.
  local hs, hr, held = sched.holding(p, turtle.id)
  if held then
    if hs == site then return plan.unitPayload(hs, hr, held) end
    sched.release(p, plan.currentUnitId(hs, hr, held), turtle.id)
  end

  local region, s = sched.pick(site, turtle, ctx.chunkSet)
  if not region then
    if s == "site_finished" then site.finished = plan.siteComplete(site) end
    return nil, s
  end
  s.h = turtle.id
  s.u = 0
  return plan.unitPayload(site, region, s)
end

local function current(p, id)
  local site, region, s, b = plan.findUnit(p, id)
  if not site or b ~= s.d then return nil end
  return site, region, s
end

function sched.renew(p, id, turtleId)
  local _, _, s = current(p, id)
  if s and s.h == turtleId then
    s.u = 0
    return true
  end
  return false
end

function sched.progress(p, id, turtleId, cursor, skipped)
  local _, _, s = current(p, id)
  if not s or s.h ~= turtleId then return "revoked" end
  if type(cursor) == "number" and cursor > s.c then s.c = math.min(cursor, plan.sectorArea(s)) end
  if type(skipped) == "number" then s.sk = s.sk + skipped end
  s.u = 0
  return "ok"
end

local function advance(region, s)
  s.d = s.d + 1
  if region.bedrock and s.d == plan.bandCount(region) - 1 then s.d = s.d + 1 end
  s.c = 0
  s.h = nil
  s.u = 0
  s.f = nil
end

-- A unit that went back to PENDING but was not taken yet is still correct work to finish.
-- bedrock from the last band ends that band in every sector of the region; the fifth return
-- value lists the leases this takes from other turtles.
function sched.done(p, id, turtleId, skipped, bedrock)
  local site, region, s = current(p, id)
  if not s then return false, "stale" end
  if s.h ~= nil and s.h ~= turtleId then return false, "not_holder" end
  if type(skipped) == "number" then s.sk = s.sk + skipped end
  local last = plan.bandCount(region) - 1
  local floor = bedrock and s.d == last
  advance(region, s)
  local revoked = {}
  if floor then
    region.bedrock = true
    for _, o in ipairs(region.sectors) do
      if o.d == last then
        if o.h then revoked[#revoked + 1] = { turtle = o.h, unit = plan.unitId(site.name, region.name, o.i, o.d) } end
        advance(region, o)
      end
    end
  end
  if region.sweep then
    local open = false
    for _, o in ipairs(region.sectors) do
      if not plan.sectorDone(region, o) then open = true end
    end
    if not open then region.sweep = nil end
  end
  return true, site, region, s, revoked
end

function sched.release(p, id, turtleId, cursor)
  local _, _, s = current(p, id)
  if not s then return false end
  if s.h ~= nil and s.h ~= turtleId then return false end
  if type(cursor) == "number" and cursor > s.c then s.c = math.min(cursor, plan.sectorArea(s)) end
  s.h = nil
  s.u = 0
  return true
end

function sched.fail(p, id, turtleId)
  local _, _, s = current(p, id)
  if not s or (s.h ~= nil and s.h ~= turtleId) then return false end
  s.f = true
  s.h = nil
  s.u = 0
  return true
end

function sched.retry(p, id)
  local _, _, s = current(p, id)
  if not s then return false, "no such current unit" end
  if not s.f then return false, "unit is not FAILED" end
  s.f = nil
  return true
end

-- All bands of the region are PENDING again. Empty cells cost one move and no dig, so a turtle
-- only digs where blocks are left. region.bedrock stays, because the last band ends again at
-- the same bedrock. Returns the leases this takes from turtles.
local function resetSector(site, region, s, revoked)
  if s.h then revoked[#revoked + 1] = { turtle = s.h, unit = plan.currentUnitId(site, region, s) } end
  s.d, s.c, s.h, s.u, s.f, s.sk = 0, 0, nil, 0, nil, 0
end

function sched.recheck(site, region)
  local revoked = {}
  for _, s in ipairs(region.sectors) do resetSector(site, region, s, revoked) end
  region.sweep = true
  site.finished = false
  return revoked
end

-- All bands of one sector are PENDING again. turtleId, if given, loses any other lease, so that
-- turtle is free to take this sector next.
function sched.recheckSector(p, site, region, s, turtleId)
  local revoked = {}
  resetSector(site, region, s, revoked)
  if turtleId then
    local hs, hr, held = sched.holding(p, turtleId)
    if held then
      local unit = plan.currentUnitId(hs, hr, held)
      revoked[#revoked + 1] = { turtle = turtleId, unit = unit }
      sched.release(p, unit, turtleId)
    end
  end
  site.finished = false
  return revoked
end

-- Returns "held" when the turtle may keep mining its unit, "revoked" when it must drop it.
function sched.reconcile(p, turtleId, heldUnit, cursor)
  if heldUnit then
    local _, _, s = current(p, heldUnit)
    if s and not s.f and (s.h == turtleId or s.h == nil) then
      s.h = turtleId
      s.u = 0
      if type(cursor) == "number" and cursor > s.c then s.c = math.min(cursor, plan.sectorArea(s)) end
      -- Any other lease the hub still has for this turtle is stale.
      for _, site in ipairs(p.sites) do
        for _, region in ipairs(site.regions) do
          for _, o in ipairs(region.sectors) do
            if o.h == turtleId and o ~= s then
              o.h = nil
              o.u = 0
            end
          end
        end
      end
      return "held"
    end
    local hs, hr, hsec = sched.holding(p, turtleId)
    if hsec then sched.release(p, plan.currentUnitId(hs, hr, hsec), turtleId) end
    return "revoked"
  end
  local hs, hr, hsec = sched.holding(p, turtleId)
  if hsec then sched.release(p, plan.currentUnitId(hs, hr, hsec), turtleId) end
  return nil
end

-- Advances the lease clocks of one LIVE site; returns the expired leases.
function sched.tick(site, dt, leaseTimeout)
  local expired = {}
  for _, region in ipairs(site.regions) do
    for _, s in ipairs(region.sectors) do
      if s.h then
        s.u = s.u + dt
        if s.u > leaseTimeout then
          expired[#expired + 1] = { turtle = s.h, unit = plan.currentUnitId(site, region, s) }
          s.h = nil
          s.u = 0
        end
      end
    end
  end
  return expired
end

function sched.forget(p, turtleId)
  for _, site in ipairs(p.sites) do
    for _, region in ipairs(site.regions) do
      for _, s in ipairs(region.sectors) do
        if s.h == turtleId then
          s.h = nil
          s.u = 0
        end
      end
    end
    for _, d in ipairs(site.docks) do
      if d.holder == turtleId then
        d.holder = nil
        d.u = 0
      end
    end
    for i = #site.dockQueue, 1, -1 do
      if site.dockQueue[i].id == turtleId then table.remove(site.dockQueue, i) end
    end
  end
end

-- Docks -----------------------------------------------------------------------------------

local function queueIndex(site, turtleId)
  for i, e in ipairs(site.dockQueue) do
    if e.id == turtleId then return i end
  end
  return nil
end

local function dockPos(d)
  return { x = d.x, y = d.y, z = d.z, facing = d.facing }
end

function sched.dockRequest(site, turtleId)
  for i, d in ipairs(site.docks) do
    if d.holder == turtleId then
      d.u = 0
      return { dock = i, pos = dockPos(d) }
    end
  end
  if #site.docks == 0 then return nil, "no_docks" end
  local qi = queueIndex(site, turtleId)
  if qi == nil and #site.dockQueue == 0 or qi == 1 then
    for i, d in ipairs(site.docks) do
      if not d.holder then
        d.holder = turtleId
        d.u = 0
        if qi then table.remove(site.dockQueue, 1) end
        return { dock = i, pos = dockPos(d) }
      end
    end
  end
  if qi then
    site.dockQueue[qi].u = 0
  else
    site.dockQueue[#site.dockQueue + 1] = { id = turtleId, u = 0 }
    qi = #site.dockQueue
  end
  return { wait = qi }
end

function sched.dockRelease(site, turtleId, dockIdx)
  local d = site.docks[dockIdx or 0]
  if d and d.holder == turtleId then
    d.holder = nil
    d.u = 0
    return true
  end
  for _, o in ipairs(site.docks) do
    if o.holder == turtleId then
      o.holder = nil
      o.u = 0
      return true
    end
  end
  return false
end

-- Dock leases expire after silence, so any message from the holder renews them.
function sched.dockRenew(site, turtleId)
  for _, d in ipairs(site.docks) do
    if d.holder == turtleId then d.u = 0 end
  end
end

function sched.dockTick(site, dt, timeout)
  local expired = {}
  for i, d in ipairs(site.docks) do
    if d.holder then
      d.u = d.u + dt
      if d.u > timeout then
        expired[#expired + 1] = { turtle = d.holder, dock = i }
        d.holder = nil
        d.u = 0
      end
    end
  end
  for i = #site.dockQueue, 1, -1 do
    local e = site.dockQueue[i]
    e.u = e.u + dt
    if e.u > sched.DOCK_QUEUE_TIMEOUT then table.remove(site.dockQueue, i) end
  end
  return expired
end

return sched
