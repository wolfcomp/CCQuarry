local geom = require("common.geom")

return function(t)
  t.test("right turns follow the Minecraft facing order", function()
    t.eq(geom.right(0), 1)
    t.eq(geom.right(3), 0)
    t.eq(geom.left(0), 3)
    t.eq(geom.opposite(1), 3)
  end)

  t.test("shortest turns", function()
    t.eq(#geom.turns(0, 0), 0)
    t.eq(geom.turns(0, 1)[1], "right")
    t.eq(geom.turns(0, 3)[1], "left")
    t.eq(#geom.turns(0, 2), 2)
    t.eq(geom.turns(3, 0)[1], "right")
  end)

  t.test("facing from a move delta", function()
    t.eq(geom.facingOf(0, 1), 0)
    t.eq(geom.facingOf(-1, 0), 1)
    t.eq(geom.facingOf(0, -1), 2)
    t.eq(geom.facingOf(1, 0), 3)
    t.eq(geom.facingOf(0, 0), nil)
  end)

  t.test("ahead uses the facing direction", function()
    local p = geom.ahead({ x = 0, y = 5, z = 0, facing = 3 })
    t.eq(p.x, 1)
    t.eq(p.z, 0)
  end)

  t.test("serpentine cursor and cell are exact inverses", function()
    for w = 1, 9 do
      for d = 1, 6 do
        for i = 0, w * d - 1 do
          local col, row = geom.cellOffset(i, w)
          t.ok(col >= 0 and col < w and row >= 0 and row < d, "cell in footprint")
          t.eq(geom.cellIndex(col, row, w), i, ("index for w=%d i=%d"):format(w, i))
        end
      end
    end
  end)

  t.test("serpentine neighbours are adjacent", function()
    local w, d = 8, 8
    for i = 1, w * d - 1 do
      local c1, r1 = geom.cellOffset(i - 1, w)
      local c2, r2 = geom.cellOffset(i, w)
      t.eq(math.abs(c1 - c2) + math.abs(r1 - r2), 1, "step " .. i)
    end
  end)

  t.test("serpentine matches the design picture", function()
    local order = {}
    for i = 0, 11 do
      local col, row = geom.cellOffset(i, 4)
      order[#order + 1] = col .. ":" .. row
    end
    t.eq(table.concat(order, " "), "0:0 1:0 2:0 3:0 3:1 2:1 1:1 0:1 0:2 1:2 2:2 3:2")
  end)

  t.test("reversed walk is the serpentine backwards and its own inverse", function()
    for w = 1, 9 do
      for d = 1, 6 do
        local n = w * d
        for i = 0, n - 1 do
          local col, row = geom.walkOffset(i, w, n, true)
          local fc, fr = geom.cellOffset(n - 1 - i, w)
          t.eq(col .. ":" .. row, fc .. ":" .. fr, ("w=%d d=%d i=%d"):format(w, d, i))
          t.eq(geom.walkIndex(col, row, w, n, true), i, ("index for w=%d d=%d i=%d"):format(w, d, i))
        end
      end
    end
  end)

  t.test("each band starts in the column where the band above stops", function()
    for _, size in ipairs({ { 8, 8 }, { 4, 3 }, { 5, 2 }, { 1, 7 } }) do
      local w, n = size[1], size[1] * size[2]
      for _, reverse in ipairs({ false, true }) do
        local ec, er = geom.walkOffset(n - 1, w, n, reverse)
        local sc, sr = geom.walkOffset(0, w, n, not reverse)
        t.eq(sc .. ":" .. sr, ec .. ":" .. er, ("%dx%d after reverse=%s"):format(size[1], size[2], tostring(reverse)))
      end
    end
  end)

  t.test("chunk coordinates floor toward negative infinity", function()
    local cx, cz = geom.chunkOf(-1, -17)
    t.eq(cx, -1)
    t.eq(cz, -2)
    cx, cz = geom.chunkOf(15, 16)
    t.eq(cx, 0)
    t.eq(cz, 1)
  end)

  t.test("box distance is 0 inside", function()
    local min, max = { x = 0, y = 0, z = 0 }, { x = 10, y = 10, z = 10 }
    t.eq(geom.boxDistance({ x = 5, y = 5, z = 5 }, min, max), 0)
    t.eq(geom.boxDistance({ x = 12, y = 5, z = -3 }, min, max), 5)
  end)

  t.test("normBox orders the corners", function()
    local min, max = geom.normBox({ x = 159, y = -60, z = -145 }, { x = 96, y = 70, z = -208 })
    t.eq(min.x, 96)
    t.eq(min.y, -60)
    t.eq(min.z, -208)
    t.eq(max.x, 159)
    t.eq(max.y, 70)
    t.eq(max.z, -145)
  end)
end
