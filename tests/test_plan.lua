local plan = require("hub.plan")
local dims = require("common.dims")

local LIMITS = dims.merge(nil)

local function pit()
  local p = plan.new("main", { x = 8, z = 8 })
  plan.addSite(p, "ow", "minecraft:overworld")
  return p
end

return function(t)
  t.test("the design example region has 64 sectors x 44 bands", function()
    local p = pit()
    local r = assert(plan.addRegion(p, "ow", { x = 0, y = -60, z = 0 }, { x = 63, y = 70, z = 63 }, "a", 1, LIMITS))
    t.eq(#r.sectors, 64)
    t.eq(plan.bandCount(r), 44)
    t.eq(#r.sectors * plan.bandCount(r), 2816)
  end)

  t.test("bands are 3 layers from the top, the bottom one thinner", function()
    local p = pit()
    local r = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 7, y = 7, z = 7 }, "a", 1, LIMITS))
    t.eq(plan.bandCount(r), 3)
    local b0 = plan.band(r, 0)
    t.eq(b0.top, 7)
    t.eq(b0.bottom, 5)
    t.eq(b0.walkY, 6)
    t.ok(b0.digUp and b0.digDown, "3-layer band digs both ways")
    local b2 = plan.band(r, 2)
    t.eq(b2.top, 1)
    t.eq(b2.bottom, 0)
    t.eq(b2.layers, 2)
    t.eq(b2.walkY, 1)
    t.no(b2.digUp, "2-layer band skips digUp")
    t.ok(b2.digDown, "2-layer band digs down")
    local r1 = assert(plan.addRegion(p, "ow", { x = 20, y = 0, z = 0 }, { x = 27, y = 3, z = 7 }, "b", 1, LIMITS))
    local last = plan.band(r1, 1)
    t.eq(last.layers, 1)
    t.no(last.digUp or last.digDown, "1-layer band skips both")
    t.ok(last.last, "bottom band is flagged last")
    t.no(plan.band(r1, 0).last, "upper band is not last")
  end)

  t.test("every second band walks in reverse", function()
    local p = pit()
    local r = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 7, y = 11, z = 7 }, "a", 1, LIMITS))
    t.no(plan.band(r, 0).reverse, "band 0 forward")
    t.ok(plan.band(r, 1).reverse, "band 1 reversed")
    t.no(plan.band(r, 2).reverse, "band 2 forward")
    t.ok(plan.band(r, 3).reverse, "band 3 reversed")
  end)

  t.test("edge sectors are smaller", function()
    local p = pit()
    local r = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 9, y = 2, z = 3 }, "a", 1, LIMITS))
    t.eq(#r.sectors, 2)
    t.eq(plan.sectorArea(r.sectors[1]), 32)
    t.eq(plan.sectorArea(r.sectors[2]), 8)
  end)

  t.test("regions are clamped to the dimension", function()
    local p = pit()
    local r, info = plan.addRegion(p, "ow", { x = 0, y = -80, z = 0 }, { x = 7, y = 0, z = 7 }, "a", 1, LIMITS)
    t.eq(r.min.y, -64)
    t.ok(info.clamped, "clamped")
  end)

  t.test("lanes must fit under the ceiling", function()
    local p = pit()
    local r, err = plan.addRegion(p, "ow", { x = 0, y = 300, z = 0 }, { x = 7, y = 316, z = 7 }, "a", 1, LIMITS)
    t.eq(r, nil)
    t.ok(err:find("ceiling"), "ceiling message")
  end)

  t.test("a dimension with no limits is refused", function()
    local p = plan.new("main")
    plan.addSite(p, "n", "minecraft:the_nether")
    local r, err = plan.addRegion(p, "n", { x = 0, y = 0, z = 0 }, { x = 1, y = 1, z = 1 }, "a", 1, LIMITS)
    t.eq(r, nil)
    t.ok(err:find("no limits"), "limits message")
  end)

  t.test("travel base sits above the highest region", function()
    local p = pit()
    plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 7, y = 50, z = 7 }, "a", 1, LIMITS)
    plan.addRegion(p, "ow", { x = 20, y = 0, z = 0 }, { x = 27, y = 60, z = 7 }, "b", 1, LIMITS)
    local lanes = plan.lanes(plan.site(p, "ow"))
    t.eq(lanes.T, 62)
    t.eq(lanes.park, 66)
  end)

  t.test("unit ids round trip", function()
    local site, region, s, b = plan.parseUnitId("ow-north/north-pit/s12/b3")
    t.eq(site, "ow-north")
    t.eq(region, "north-pit")
    t.eq(s, 12)
    t.eq(b, 3)
    t.eq(plan.unitId("a", "b", 1, 2), "a/b/s1/b2")
    t.eq(plan.parseUnitId("bad"), nil)
  end)

  t.test("unit status follows the sector record", function()
    local p = pit()
    local r = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 7, y = 8, z = 7 }, "a", 1, LIMITS))
    local s = r.sectors[1]
    t.eq(plan.unitStatus(r, s, 0), "PENDING")
    t.eq(plan.unitStatus(r, s, 1), "BLOCKED")
    s.d = 1
    t.eq(plan.unitStatus(r, s, 0), "DONE")
    s.h = 4
    t.eq(plan.unitStatus(r, s, 1), "LEASED")
    s.h = nil
    s.f = true
    t.eq(plan.unitStatus(r, s, 1), "FAILED")
  end)

  t.test("remaining blocks and progress", function()
    local p = pit()
    local r = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 7, y = 5, z = 7 }, "a", 1, LIMITS))
    local site = plan.site(p, "ow")
    t.eq(plan.siteRemaining(site), 384)
    r.sectors[1].c = 10
    t.eq(plan.siteRemaining(site), 384 - 30)
    r.sectors[1].d = 1
    r.sectors[1].c = 0
    t.eq(plan.siteRemaining(site), 192)
    t.eq(plan.siteProgress(site), 0.5)
    t.eq(plan.sectorProgress(r, r.sectors[1]), 0.5)
    r.sectors[1].d = 2
    t.eq(plan.sectorProgress(r, r.sectors[1]), 1)
    t.ok(plan.siteComplete(site), "complete")
  end)

  t.test("an aligned 64x64 region needs 16 chunks, shifted by 8 it needs 25", function()
    local p = pit()
    plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 63, y = 10, z = 63 }, "a", 1, LIMITS)
    t.eq(#plan.chunkList(plan.site(p, "ow")), 16)
    local q = pit()
    plan.addRegion(q, "ow", { x = 8, y = 0, z = 8 }, { x = 71, y = 10, z = 71 }, "a", 1, LIMITS)
    t.eq(#plan.chunkList(plan.site(q, "ow")), 25)
  end)

  t.test("lanes to a dock are in the chunk list", function()
    local p = pit()
    plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 15, y = 10, z = 15 }, "a", 1, LIMITS)
    plan.addDock(p, "ow", { x = 40, y = 12, z = 40 }, 0)
    local site = plan.site(p, "ow")
    local _, set = plan.chunkList(site)
    t.ok(set["0,0"] and set["2,2"], "region and dock")
    t.ok(set["1,0"] and set["2,0"], "X lane at the region's z")
    t.ok(set["2,1"], "Z lane at the dock's x")
    t.ok(plan.routeInside(set, { x = 5, z = 5 }, { x = 40, z = 40 }), "region to dock")
    t.ok(plan.routeInside(set, { x = 40, z = 40 }, { x = 5, z = 5 }), "dock to region")
    t.no(plan.routeInside(set, { x = 200, z = 5 }, { x = 5, z = 5 }), "from outside")
  end)

  t.test("anchors add chunks but no lanes", function()
    local p = pit()
    plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 15, y = 10, z = 15 }, "a", 1, LIMITS)
    local list = plan.chunkList(plan.site(p, "ow"), { { x = 100, y = 90, z = 0 } })
    t.eq(#list, 2)
  end)

  t.test("names are validated and unique", function()
    local p = pit()
    t.eq(plan.addSite(p, "ow", "minecraft:overworld"), nil, "duplicate site")
    t.eq(plan.addSite(p, "a/b", "minecraft:overworld"), nil, "slash in name")
    plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 1, y = 1, z = 1 }, "a", 1, LIMITS)
    t.eq(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 1, y = 1, z = 1 }, "a", 1, LIMITS), nil, "duplicate region")
  end)

  t.test("chunk budget defaults to 30 and can be changed later", function()
    local p = pit()
    t.eq(plan.site(p, "ow").chunkBudget, 30)
    plan.addSite(p, "end-1", "minecraft:the_end", { chunkBudget = 12 })
    t.eq(plan.site(p, "end-1").chunkBudget, 12)
    t.ok(plan.setChunkBudget(p, "ow", "60"), "set")
    t.eq(plan.site(p, "ow").chunkBudget, 60)
    t.eq(plan.setChunkBudget(p, "ow", 0), nil, "zero")
    t.eq(plan.setChunkBudget(p, "ow", 2.5), nil, "fraction")
    t.eq(plan.setChunkBudget(p, "nope", 10), nil, "unknown site")
  end)

  t.test("a later region is cut around the first one it overlaps", function()
    local p = pit()
    local site = plan.site(p, "ow")
    local a = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 15, y = 5, z = 15 }, "a", 1, LIMITS))
    assert(plan.addRegion(p, "ow", { x = 8, y = 0, z = 0 }, { x = 23, y = 5, z = 15 }, "b", 2, LIMITS))
    t.eq(#plan.overlaps(site), 1)
    local changes = plan.separateRegions(p, "ow")
    t.eq(#changes, 1)
    t.eq(changes[1].from, "b")
    t.eq(changes[1].into[1], "b.1")
    t.ok(site.regions[1] == a, "the first region is kept as it is")
    local b1 = plan.region(site, "b.1")
    t.eq(b1.min.x, 16)
    t.eq(b1.max.x, 23)
    t.eq(b1.priority, 2)
    t.eq(plan.region(site, "b"), nil, "old name is gone")
    t.eq(#plan.overlaps(site), 0)
  end)

  t.test("separated regions cover every block once", function()
    local p = pit()
    local site = plan.site(p, "ow")
    local boxes = {
      { { x = 0, y = 0, z = 0 }, { x = 9, y = 9, z = 9 } },
      { { x = 5, y = -4, z = 3 }, { x = 14, y = 4, z = 6 } },
      { { x = 2, y = 2, z = 2 }, { x = 4, y = 4, z = 4 } },
      { { x = -3, y = 7, z = 8 }, { x = 12, y = 12, z = 12 } },
    }
    local union = {}
    for i, b in ipairs(boxes) do
      assert(plan.addRegion(p, "ow", b[1], b[2], "r" .. i, 1, LIMITS))
      for x = b[1].x, b[2].x do
        for y = b[1].y, b[2].y do
          for z = b[1].z, b[2].z do union[x .. "," .. y .. "," .. z] = true end
        end
      end
    end
    local changes = plan.separateRegions(p, "ow")
    t.eq(#plan.overlaps(site), 0)
    local seen, n = {}, 0
    for _, r in ipairs(site.regions) do
      for x = r.min.x, r.max.x do
        for y = r.min.y, r.max.y do
          for z = r.min.z, r.max.z do
            local k = x .. "," .. y .. "," .. z
            t.ok(union[k] and not seen[k], "block " .. k .. " once")
            seen[k] = true
            n = n + 1
          end
        end
      end
    end
    local want = 0
    for _ in pairs(union) do want = want + 1 end
    t.eq(n, want)
    local removed
    for _, c in ipairs(changes) do
      if c.from == "r3" then removed = #c.into == 0 end
    end
    t.ok(removed, "a region inside another one is removed")
  end)

  t.test("a cut keeps done bands and takes the leases of the old region", function()
    local p = pit()
    local site = plan.site(p, "ow")
    assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 7, y = 8, z = 7 }, "a", 1, LIMITS))
    local b = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 23, y = 8, z = 7 }, "b", 1, LIMITS))
    b.sectors[2].d = 2
    b.sectors[3].d = 1
    b.sectors[3].h = 7
    local changes, revoked = plan.separateRegions(p, "ow")
    t.eq(#changes, 1)
    t.eq(#revoked, 1)
    t.eq(revoked[1].turtle, 7)
    t.eq(revoked[1].unit, "ow/b/s2/b1")
    local b1 = plan.region(site, "b.1")
    t.eq(b1.min.x, 8)
    t.eq(b1.sectors[1].d, 2)
    t.eq(b1.sectors[2].d, 1)
    t.eq(b1.sectors[2].h, nil, "no lease on the new sector")
    t.eq(plan.findUnit(p, "ow/b/s2/b1"), nil, "old unit id is stale")
  end)

  t.test("regions with no overlap are not changed", function()
    local p = pit()
    local site = plan.site(p, "ow")
    local a = assert(plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 7, y = 5, z = 7 }, "a", 1, LIMITS))
    local b = assert(plan.addRegion(p, "ow", { x = 8, y = 0, z = 0 }, { x = 15, y = 5, z = 7 }, "b", 1, LIMITS))
    t.eq(#plan.separateRegions(p, "ow"), 0)
    t.ok(site.regions[1] == a and site.regions[2] == b, "same regions")
  end)

  t.test("docks need a valid facing", function()
    local p = pit()
    t.ok(plan.addDock(p, "ow", { x = 1, y = 2, z = 3 }, 2), "facing 2")
    t.eq(plan.addDock(p, "ow", { x = 1, y = 2, z = 3 }, 7), nil, "facing 7")
    t.eq(plan.pickup(plan.site(p, "ow")).dock, 1)
  end)

  t.test("player ore patterns are validated and unique", function()
    local p = pit()
    t.ok(plan.addPlayerOre(p, "allthemodium:*_ore"), "glob pattern")
    t.eq(plan.addPlayerOre(p, "allthemodium:*_ore"), nil, "duplicate")
    t.eq(plan.addPlayerOre(p, "no_namespace"), nil, "pattern with no namespace")
    t.eq(plan.addPlayerOre(p, "bad name:ore"), nil, "pattern with a space")
    t.eq(#p.playerOres, 1)
    t.ok(plan.removePlayerOre(p, "allthemodium:*_ore"), "remove")
    t.eq(plan.removePlayerOre(p, "allthemodium:*_ore"), nil, "remove twice")
    t.eq(#p.playerOres, 0)
  end)

  t.test("found player ores are stored once per position and can be cleared", function()
    local site = plan.site(pit(), "ow")
    local added = plan.recordOres(site, {
      { x = 1, y = 5, z = 2, name = "a:ore" },
      { x = 1, y = 5, z = 2, name = "a:ore" },
      { x = 3, y = 9, z = 0, name = "a:ore" },
      { x = "bad", y = 1, z = 1, name = "a:ore" },
    })
    t.eq(added, 2)
    t.eq(plan.recordOres(site, { { x = 1, y = 5, z = 2, name = "a:ore" } }), 0, "known ore")
    local list = plan.oreList(site)
    t.eq(#list, 2)
    t.eq(list[1].y, 9, "highest ore first")
    t.eq(plan.clearOres(site, { x = 7, y = 7, z = 7 }), 0, "unknown position")
    t.eq(plan.clearOres(site, { x = 1, y = 5, z = 2 }), 1)
    t.eq(plan.clearOres(site), 1, "clear the rest")
    t.eq(#plan.oreList(site), 0)
  end)

  t.test("found player ores stop at the limit", function()
    local site = plan.site(pit(), "ow")
    local old = plan.MAX_ORES
    plan.MAX_ORES = 2
    local added, dropped = plan.recordOres(site, {
      { x = 1, y = 1, z = 1, name = "a:ore" },
      { x = 2, y = 1, z = 1, name = "a:ore" },
      { x = 3, y = 1, z = 1, name = "a:ore" },
    })
    plan.MAX_ORES = old
    t.eq(added, 2)
    t.eq(dropped, 1)
  end)
end
