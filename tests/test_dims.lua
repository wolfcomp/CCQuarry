local dims = require("common.dims")

return function(t)
  t.test("built-in limits", function()
    local lim = dims.merge(nil)
    t.eq(dims.get(lim, "minecraft:overworld").floor, -64)
    t.eq(dims.get(lim, "minecraft:overworld").ceiling, 319)
    t.eq(dims.get(lim, "minecraft:the_end").floor, 0)
    t.eq(dims.get(lim, "minecraft:the_end").ceiling, 255)
  end)

  t.test("config adds and overrides dimensions", function()
    local lim = dims.merge({
      ["mymod:mining_world"] = { floor = 0, ceiling = 200 },
      ["minecraft:the_end"] = { ceiling = 200 },
    })
    t.eq(dims.get(lim, "mymod:mining_world").ceiling, 200)
    t.eq(dims.get(lim, "minecraft:the_end").ceiling, 200)
    t.eq(dims.get(lim, "minecraft:the_end").floor, 0)
  end)

  t.test("a dimension without limits is unknown", function()
    t.eq(dims.get(dims.merge({ ["x:half"] = { floor = 0 } }), "x:half"), nil)
    t.eq(dims.get(dims.merge(nil), "minecraft:the_nether"), nil)
  end)

  t.test("clamp cuts y to the limits", function()
    local min, max, clamped = dims.clamp({ floor = -64, ceiling = 319 }, { x = 0, y = -80, z = 0 }, { x = 1, y = 10, z = 1 })
    t.eq(min.y, -64)
    t.eq(max.y, 10)
    t.ok(clamped, "clamped")
    local _, _, err = dims.clamp({ floor = 0, ceiling = 255 }, { x = 0, y = -20, z = 0 }, { x = 1, y = -5, z = 1 })
    t.ok(type(err) == "string", "error for an empty range")
  end)

  t.test("lanes must fit under the ceiling", function()
    t.ok(dims.lanesFit({ ceiling = 319 }, 315), "315..319 fits")
    t.no(dims.lanesFit({ ceiling = 319 }, 316), "316..320 does not fit")
  end)

  t.test("short names drop the minecraft namespace", function()
    t.eq(dims.shortName("minecraft:the_end"), "the_end")
    t.eq(dims.shortName("mymod:world"), "mymod:world")
  end)
end
