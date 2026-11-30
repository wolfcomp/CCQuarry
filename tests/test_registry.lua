local registry = require("hub.registry")

return function(t)
  t.test("hello registers and heartbeat updates", function()
    local r = registry.new()
    local tr = registry.hello(r, 3, { label = "t-03", dim = "minecraft:overworld", dimVerified = true, state = "IDLE",
      fuel = 900, heldUnit = nil }, 0)
    t.eq(tr.label, "t-03")
    t.eq(tr.liveness, "OK")
    registry.heartbeat(r, 3, { state = "MINE", fuel = 800, heldUnit = "a/b/s0/b0", cursor = 5 }, 1)
    t.eq(tr.state, "MINE")
    t.eq(tr.unit, "a/b/s0/b0")
    t.eq(registry.heartbeat(r, 9, { state = "MINE" }, 1), nil, "unknown turtle")
  end)

  t.test("liveness counts live time of the turtle's site", function()
    local r = registry.new()
    local tr = registry.hello(r, 1, { state = "MINE" }, 0)
    tr.site = "end-1"
    local live = false
    local function dt(name) return live and 1 or 0 end
    for _ = 1, 300 do registry.tick(r, dt, 1, 20, 120) end
    t.eq(tr.liveness, "OK", "frozen with its site")
    live = true
    for _ = 1, 20 do registry.tick(r, dt, 1, 20, 120) end
    t.eq(tr.liveness, "STALE")
    for _ = 1, 100 do registry.tick(r, dt, 1, 20, 120) end
    t.eq(tr.liveness, "LOST")
    registry.heard(r, 1, 0)
    t.eq(tr.liveness, "OK")
  end)

  t.test("a hub boot marks every turtle STALE", function()
    local r = registry.new()
    registry.hello(r, 1, {}, 0)
    registry.resetForBoot(r)
    t.eq(r.turtles[1].liveness, "STALE")
  end)

  t.test("counts", function()
    local r = registry.new()
    registry.hello(r, 1, { state = "MINE" }, 0)
    registry.hello(r, 2, { state = "PICKUP" }, 0)
    registry.hello(r, 3, { state = "FAULT", fault = { code = "STUCK" } }, 0)
    local c = registry.counts(r)
    t.eq(c.total, 3)
    t.eq(c.ok, 1)
    t.eq(c.pickup, 1)
    t.eq(c.fault, 1)
  end)
end
