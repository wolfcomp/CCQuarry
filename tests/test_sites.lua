local sites = require("hub.sites")

return function(t)
  t.test("UNKNOWN until heard, LIVE, then SUSPENDED after silence", function()
    local st = sites.new()
    t.eq(#sites.update(st, { "a" }, 0, 30), 0)
    t.eq(sites.get(st, "a").state, "UNKNOWN")
    sites.heard(st, "a", 10)
    local c = sites.update(st, { "a" }, 11, 30)
    t.eq(c[1].to, "LIVE")
    sites.update(st, { "a" }, 39, 30)
    t.eq(sites.get(st, "a").state, "LIVE")
    c = sites.update(st, { "a" }, 41, 30)
    t.eq(c[1].to, "SUSPENDED")
    sites.heard(st, "a", 50)
    sites.update(st, { "a" }, 50, 30)
    t.ok(sites.isLive(st, "a"), "back to LIVE")
  end)

  t.test("a hub boot sets every site to UNKNOWN", function()
    local st = sites.new()
    sites.heard(st, "a", 0)
    sites.update(st, { "a" }, 0, 30)
    sites.resetForBoot(st)
    t.eq(sites.get(st, "a").state, "UNKNOWN")
    sites.update(st, { "a" }, 1, 30)
    t.eq(sites.get(st, "a").state, "UNKNOWN")
  end)

  t.test("live time only grows while LIVE", function()
    local st = sites.new()
    sites.advance(st, "a", 5)
    t.eq(sites.get(st, "a").liveTime, 0)
    sites.heard(st, "a", 0)
    sites.update(st, { "a" }, 0, 30)
    sites.advance(st, "a", 5)
    t.eq(sites.get(st, "a").liveTime, 5)
  end)

  t.test("anchors must match the site dimension", function()
    local st = sites.new()
    local site = { name = "end-1", dim = "minecraft:the_end" }
    local ok, err = sites.anchorHello(st, 5, site, { dim = "minecraft:overworld", pos = { x = 0, y = 0, z = 0 } }, 0)
    t.no(ok, "mismatch accepted")
    t.ok(err:find("the_end"), "message names the site dimension")
    t.ok(sites.anchorHello(st, 5, site, { pos = { x = 0, y = 0, z = 0 } }, 0), "no dim adopts the site's")
    t.eq(st.anchors[5].dim, "minecraft:the_end")
    t.eq(#sites.anchorsOf(st, "end-1"), 1)
    t.ok(sites.isLive(st, "end-1") == false, "hello alone does not change state before update")
  end)

  t.test("rates per turtle over a window of live time", function()
    local st = sites.new()
    sites.heard(st, "a", 0)
    sites.update(st, { "a" }, 0, 30)
    for i = 0, 10 do
      sites.get(st, "a").liveTime = i * 60
      sites.sample(st, "a", i * 200, 2)
    end
    t.eq(sites.siteRate(st, "a", 5), 200)
    t.eq(sites.turtleRate(st, "a", 5), 100)
  end)

  t.test("eta", function()
    t.eq(sites.eta(0, nil, 0), 0)
    t.eq(sites.eta(100, 10, 0), math.huge)
    t.eq(sites.eta(100, 10, 2), 5)
  end)

  t.test("hint moves a turtle to the slowest site", function()
    local h = sites.hint({
      { name = "ow-north", remaining = 13 * 1000 * 60, rate = 1000, turtles = 13, idle = 0 },
      { name = "end-1", remaining = 5 * 1000 * 580, rate = 1000, turtles = 5, idle = 0 },
    }, 1000)
    t.ok(h, "hint")
    t.eq(h.from, "ow-north")
    t.eq(h.to, "end-1")
    t.ok(h.after < h.before * 0.9, "more than 10% better")
  end)

  t.test("no hint when the gain is below 10%", function()
    local h = sites.hint({
      { name = "a", remaining = 1000, rate = 10, turtles = 10, idle = 0 },
      { name = "b", remaining = 1050, rate = 10, turtles = 10, idle = 0 },
    }, 10)
    t.eq(h, nil)
  end)

  t.test("a site with work and no turtles always gets a hint", function()
    local h = sites.hint({
      { name = "a", remaining = 1000, rate = 10, turtles = 3, idle = 0 },
      { name = "b", remaining = 1000, rate = nil, turtles = 0, idle = 0 },
    }, 10)
    t.ok(h, "hint")
    t.eq(h.to, "b")
  end)

  t.test("formatMinutes", function()
    t.eq(sites.formatMinutes(580), "9h40m")
    t.eq(sites.formatMinutes(5), "5m")
    t.eq(sites.formatMinutes(math.huge), "inf")
    t.eq(sites.formatMinutes(nil), "--")
  end)
end
