local plan = require("hub.plan")
local sched = require("hub.scheduler")
local sites = require("hub.sites")
local dims = require("common.dims")

local LIMITS = dims.merge(nil)

-- Two regions: "a" is 16x16 (4 sectors) with 2 bands, "b" is 8x8 with priority 2.
local function world()
  local p = plan.new("main", { x = 8, z = 8 })
  plan.addSite(p, "ow", "minecraft:overworld")
  plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 15, y = 5, z = 15 }, "a", 1, LIMITS)
  plan.addRegion(p, "ow", { x = 32, y = 0, z = 0 }, { x = 39, y = 5, z = 7 }, "b", 2, LIMITS)
  return p, plan.site(p, "ow")
end

local function turtle(id, x, z)
  return { id = id, dimVerified = true, pose = { x = x or 0, y = 20, z = z or 0 } }
end

local LIVE = { live = true }

return function(t)
  t.test("a turtle gets the nearest unit of the best priority", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1, 12, 12), LIVE)
    t.eq(a.unit, "ow/a/s3/b0")
    t.eq(a.cursor, 0)
    t.eq(a.band.walkY, 4)
  end)

  t.test("at most one lease per sector", function()
    local p, site = world()
    local seen = {}
    for id = 1, 4 do
      local a = sched.request(p, site, turtle(id), LIVE)
      t.ok(a, "unit for turtle " .. id)
      local _, _, s = plan.parseUnitId(a.unit)
      t.no(seen[s], "sector " .. s .. " given twice")
      seen[s] = true
    end
    local _, reason = sched.request(p, site, turtle(5), LIVE)
    t.ok(_ ~= nil, "lower priority region still has work")
    local _, reason2 = sched.request(p, site, turtle(6), LIVE)
    t.eq(reason2, "all_leased")
  end)

  t.test("bands open top-down and affinity keeps the sector", function()
    local p, site = world()
    local tt = turtle(1)
    local a = sched.request(p, site, tt, LIVE)
    t.eq(a.unit, "ow/a/s0/b0")
    local other = sched.request(p, site, turtle(2), LIVE)
    t.ok(other.unit ~= "ow/a/s0/b1", "band 1 is BLOCKED while band 0 runs")
    local ok, s2, r2, sec = sched.done(p, a.unit, 1)
    t.ok(ok, "done")
    tt.lastSector = { site = "ow", region = r2.name, i = sec.i }
    tt.pose = { x = 15, y = 0, z = 15 }
    local nxt = sched.request(p, site, tt, LIVE)
    t.eq(nxt.unit, "ow/a/s0/b1")
  end)

  t.test("a lost ASSIGN gets the same unit again", function()
    local p, site = world()
    local a1 = sched.request(p, site, turtle(1), LIVE)
    local a2 = sched.request(p, site, turtle(1), LIVE)
    t.eq(a2.unit, a1.unit)
  end)

  t.test("rules before the eligibility rules", function()
    local p, site = world()
    t.eq(select(2, sched.request(p, nil, turtle(1), LIVE)), "no_site_in_dimension")
    local unverified = turtle(1)
    unverified.dimVerified = false
    t.eq(select(2, sched.request(p, site, unverified, LIVE)), "dim_unverified")
    t.eq(select(2, sched.request(p, site, turtle(1), { live = true, gate = true })), "code_mismatch")
    t.eq(select(2, sched.request(p, site, turtle(1), { live = false })), "site_suspended")
    site.paused = true
    t.eq(select(2, sched.request(p, site, turtle(1), LIVE)), "paused")
  end)

  t.test("progress renews the lease and keeps the cursor", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    sched.tick(site, 500, 600)
    t.eq(sched.progress(p, a.unit, 1, 41), "ok")
    t.eq(#sched.tick(site, 500, 600), 0, "renewed lease survives")
    t.eq(sched.progress(p, a.unit, 2, 50), "revoked", "not the holder")
    local _, _, s = plan.findUnit(p, a.unit)
    t.eq(s.c, 41)
  end)

  t.test("an expired lease goes back to PENDING with its cursor", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    sched.progress(p, a.unit, 1, 20)
    local expired = sched.tick(site, 601, 600)
    t.eq(#expired, 1)
    t.eq(expired[1].turtle, 1)
    local _, r, s = plan.findUnit(p, a.unit)
    t.eq(plan.unitStatus(r, s, 0), "PENDING")
    t.eq(s.c, 20)
    local b = sched.request(p, site, turtle(2), LIVE)
    t.eq(b.unit, a.unit)
    t.eq(b.cursor, 20)
  end)

  t.test("a suspended site keeps every lease", function()
    local p, site = world()
    local st = sites.new()
    local now = 0
    sites.heard(st, "ow", now)
    sites.update(st, { "ow" }, now, 30)
    local a = sched.request(p, site, turtle(1), LIVE)
    -- One hour of wall time with the site unloaded: the lease clock only runs while LIVE.
    for _ = 1, 3600 do
      now = now + 1
      sites.update(st, { "ow" }, now, 30)
      if sites.isLive(st, "ow") then sched.tick(site, 1, 600) end
    end
    t.eq(sites.get(st, "ow").state, "SUSPENDED")
    local _, _, s = plan.findUnit(p, a.unit)
    t.eq(s.h, 1, "lease intact")
  end)

  t.test("reconcile on HELLO", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    t.eq(sched.reconcile(p, 1, a.unit, 30), "held")
    local _, _, s = plan.findUnit(p, a.unit)
    t.eq(s.c, 30)
    sched.tick(site, 601, 600)
    sched.request(p, site, turtle(2), LIVE)
    t.eq(sched.reconcile(p, 1, a.unit, 40), "revoked")
    t.eq(s.h, 2, "the new holder keeps it")
    t.eq(s.c, 30, "the old turtle's cursor is ignored")
  end)

  t.test("a turtle with no memory of its unit releases it", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    t.eq(sched.reconcile(p, 1, nil, nil), nil)
    local _, _, s = plan.findUnit(p, a.unit)
    t.eq(s.h, nil)
  end)

  t.test("done from a non-holder or for an old band is refused", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    t.no(sched.done(p, a.unit, 2), "other turtle")
    t.ok(sched.done(p, a.unit, 1), "holder")
    t.no(sched.done(p, a.unit, 1), "already done")
  end)

  t.test("bedrock in the last band ends that band in every sector of the region", function()
    local p, site = world()
    local r = plan.region(site, "a")
    local s0, s1, s2, s3 = r.sectors[1], r.sectors[2], r.sectors[3], r.sectors[4]
    s0.d, s0.h = 1, 1
    s1.d, s1.h, s1.c = 1, 2, 9
    s2.d, s2.h = 0, 3
    s3.d = 1
    local ok, _, _, _, revoked = sched.done(p, "ow/a/s0/b1", 1, nil, true)
    t.ok(ok, "done")
    t.ok(r.bedrock, "region flagged")
    t.eq(#revoked, 1)
    t.eq(revoked[1].turtle, 2)
    t.eq(revoked[1].unit, "ow/a/s1/b1")
    for _, s in ipairs({ s0, s1, s3 }) do t.ok(plan.sectorDone(r, s), "sector " .. s.i .. " done") end
    t.eq(s1.h, nil)
    t.eq(s2.h, 3, "a sector above the last band keeps its lease")
    t.ok(sched.done(p, "ow/a/s2/b0", 3), "upper band done")
    t.ok(plan.sectorDone(r, s2), "the last band is not mined after the flag")
    t.no(plan.region(site, "b").bedrock, "other regions keep their last band")
  end)

  t.test("bedrock from an upper band changes nothing", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    local ok, _, r, s, revoked = sched.done(p, a.unit, 1, nil, true)
    t.ok(ok, "done")
    t.no(r.bedrock, "region not flagged")
    t.eq(#revoked, 0)
    t.eq(s.d, 1)
  end)

  t.test("recheck makes every band of the region PENDING again", function()
    local p, site = world()
    local r = plan.region(site, "a")
    for _, s in ipairs(r.sectors) do s.d, s.sk = plan.bandCount(r), 2 end
    local s1 = r.sectors[2]
    s1.d, s1.c, s1.h = 1, 30, 7
    site.finished = true
    local revoked = sched.recheck(site, r)
    t.eq(#revoked, 1)
    t.eq(revoked[1].turtle, 7)
    t.eq(revoked[1].unit, "ow/a/s1/b1")
    for _, s in ipairs(r.sectors) do
      t.ok(s.d == 0 and s.c == 0 and s.h == nil and s.sk == 0, "sector " .. s.i .. " reset")
    end
    t.no(site.finished, "site open again")
    t.eq(sched.progress(p, "ow/a/s1/b1", 7, 40), "revoked", "the old holder is told to stop")
    t.eq(sched.request(p, site, turtle(1), LIVE).unit, "ow/a/s0/b0")
  end)

  t.test("a sector recheck resets one sector and frees the turtle for it", function()
    local p, site = world()
    local r = plan.region(site, "a")
    for _, s in ipairs(r.sectors) do s.d, s.sk = plan.bandCount(r), 2 end
    local s1, s3 = r.sectors[2], r.sectors[4]
    s1.f = true
    s3.d, s3.c, s3.h = 1, 12, 7
    site.finished = true
    local revoked = sched.recheckSector(p, site, r, s1, 7)
    t.eq(#revoked, 1)
    t.eq(revoked[1].unit, "ow/a/s3/b1", "the other lease of the turtle")
    t.ok(s1.d == 0 and s1.c == 0 and s1.sk == 0 and not s1.f, "sector reset")
    t.eq(s3.d, 1, "other sectors keep their bands")
    t.eq(s3.c, 12, "the released sector keeps its cursor")
    t.eq(s3.h, nil, "the released sector is free")
    t.no(r.sweep, "no sweep for one sector")
    t.no(site.finished, "site open again")
    local tt = turtle(7, 12, 12)
    tt.lastSector = { site = "ow", region = "a", i = 1 }
    t.eq(sched.request(p, site, tt, LIVE).unit, "ow/a/s1/b0")
  end)

  t.test("after a recheck the region gives out sectors from its min corner", function()
    local p, site = world()
    local r = plan.region(site, "a")
    for _, s in ipairs(r.sectors) do s.d = plan.bandCount(r) end
    sched.recheck(site, r)
    -- Turtles near the far corner still get the sectors in corner order, one each.
    local want = { "ow/a/s0/b0", "ow/a/s1/b0", "ow/a/s2/b0", "ow/a/s3/b0" }
    for id = 1, 4 do
      t.eq(sched.request(p, site, turtle(id, 15, 15), LIVE).unit, want[id])
    end
    for id = 1, 4 do
      local unit = want[id]
      local ok, _, _, sec = sched.done(p, unit, id)
      t.ok(ok, "done " .. unit)
      sched.done(p, plan.unitId("ow", "a", sec.i, 1), nil)
    end
    t.no(r.sweep, "the sweep ends when the region is done again")
    t.eq(sched.request(p, site, turtle(9, 12, 12), LIVE).unit, "ow/b/s0/b0")
  end)

  t.test("failed units wait for the operator", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    t.ok(sched.fail(p, a.unit, 1), "fail")
    local _, r, s = plan.findUnit(p, a.unit)
    t.eq(plan.unitStatus(r, s, 0), "FAILED")
    for id = 2, 8 do
      local b = sched.request(p, site, turtle(id), LIVE)
      t.ok(not b or b.unit ~= a.unit, "failed unit not leased")
    end
    t.ok(sched.retry(p, a.unit), "retry")
    t.eq(plan.unitStatus(r, s, 0), "PENDING")
  end)

  t.test("release keeps the cursor", function()
    local p, site = world()
    local a = sched.request(p, site, turtle(1), LIVE)
    t.ok(sched.release(p, a.unit, 1, 17), "release")
    local _, _, s = plan.findUnit(p, a.unit)
    t.eq(s.h, nil)
    t.eq(s.c, 17)
  end)

  t.test("site finishes when every sector is done", function()
    local p, site = world()
    for _, r in ipairs(site.regions) do
      for _, s in ipairs(r.sectors) do s.d = plan.bandCount(r) end
    end
    t.eq(select(2, sched.request(p, site, turtle(1), LIVE)), "site_finished")
    t.ok(site.finished, "flagged finished")
  end)

  t.test("units outside the claimed chunks are skipped", function()
    local p, site = world()
    local set = plan.chunkSet(site)
    local _, reason = sched.request(p, site, turtle(1, 500, 500), { live = true, chunkSet = set })
    t.eq(reason, "outside_claims")
    local a = sched.request(p, site, turtle(2, 4, 4), { live = true, chunkSet = set })
    t.ok(a, "inside the claims")
  end)

  t.test("a turtle outside the claims gets the nearest free entry cell", function()
    local p, site = world()
    local e = sched.entryPoint(p, site, { x = 40, y = 70, z = 40 }, {})
    t.eq(e.x, 39)
    t.eq(e.z, 7)
    local set = plan.chunkSet(site)
    t.ok(plan.routeInside(set, { x = e.x, z = e.z }, { x = 0, z = 0 }), "routes from the entry cell are inside")
    local taken = sched.entryPoint(p, site, { x = 40, y = 70, z = 40 }, { ["39,7"] = true })
    t.ok(taken.x ~= 39 or taken.z ~= 7, "an occupied cell is not used twice")
    local corner = sched.entryPoint(p, site, { x = -9, y = 70, z = -9 }, {})
    t.ok(not (corner.x == 0 and corner.z == 0), "a sector shaft is never an entry cell")
    t.ok(corner.x >= 0 and corner.x <= 15 and corner.z >= 0 and corner.z <= 15, "inside the region")
  end)

  t.test("dock queue", function()
    local p, site = world()
    plan.addDock(p, "ow", { x = 0, y = 10, z = -5 }, 0)
    t.eq(sched.dockRequest(site, 1).dock, 1)
    t.eq(sched.dockRequest(site, 1).dock, 1, "same turtle again")
    t.eq(sched.dockRequest(site, 2).wait, 1)
    t.eq(sched.dockRequest(site, 3).wait, 2)
    t.ok(sched.dockRelease(site, 1, 1), "release")
    t.eq(sched.dockRequest(site, 3).wait, 2, "queue order holds")
    t.eq(sched.dockRequest(site, 2).dock, 1, "head of queue gets it")
    t.eq(#sched.dockTick(site, 25, 120), 0)
    t.eq(#site.dockQueue, 1)
    t.eq(#sched.dockTick(site, 100, 120), 1, "silent dock lease expires")
    t.eq(#site.dockQueue, 0, "a turtle that stops asking leaves the queue")
  end)

  t.test("no docks", function()
    local p, site = world()
    local res, err = sched.dockRequest(site, 1)
    t.eq(res, nil)
    t.eq(err, "no_docks")
  end)

  t.test("forget releases leases and docks", function()
    local p, site = world()
    plan.addDock(p, "ow", { x = 0, y = 10, z = -5 }, 0)
    local a = sched.request(p, site, turtle(1), LIVE)
    sched.dockRequest(site, 1)
    sched.forget(p, 1)
    local _, _, s = plan.findUnit(p, a.unit)
    t.eq(s.h, nil)
    t.eq(site.docks[1].holder, nil)
  end)
end
