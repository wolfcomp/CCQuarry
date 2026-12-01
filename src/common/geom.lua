-- Geometry helpers shared by hub and turtle. No CC APIs, so tests run on desktop Lua.

local geom = {}

-- Minecraft facing order (south, west, north, east), so a right turn is +1.
geom.DIRS = {
  [0] = { x = 0, z = 1 },
  [1] = { x = -1, z = 0 },
  [2] = { x = 0, z = -1 },
  [3] = { x = 1, z = 0 },
}

geom.FACING_NAMES = { [0] = "+Z", [1] = "-X", [2] = "-Z", [3] = "+X" }

function geom.right(f) return (f + 1) % 4 end
function geom.left(f) return (f + 3) % 4 end
function geom.opposite(f) return (f + 2) % 4 end

function geom.facingOf(dx, dz)
  if dx > 0 then return 3 end
  if dx < 0 then return 1 end
  if dz > 0 then return 0 end
  if dz < 0 then return 2 end
  return nil
end

-- Shortest list of turns from one facing to another.
function geom.turns(from, to)
  local diff = (to - from) % 4
  if diff == 0 then return {} end
  if diff == 1 then return { "right" } end
  if diff == 3 then return { "left" } end
  return { "right", "right" }
end

function geom.copy(p)
  if not p then return nil end
  return { dim = p.dim, x = p.x, y = p.y, z = p.z, facing = p.facing }
end

function geom.samePos(a, b)
  return a ~= nil and b ~= nil and a.x == b.x and a.y == b.y and a.z == b.z
end

function geom.ahead(p, f)
  local d = geom.DIRS[f or p.facing]
  return { x = p.x + d.x, y = p.y, z = p.z + d.z }
end

function geom.manhattan(a, b)
  return math.abs(a.x - b.x) + math.abs((a.y or 0) - (b.y or 0)) + math.abs(a.z - b.z)
end

function geom.normBox(a, b)
  return { x = math.min(a.x, b.x), y = math.min(a.y, b.y), z = math.min(a.z, b.z) },
    { x = math.max(a.x, b.x), y = math.max(a.y, b.y), z = math.max(a.z, b.z) }
end

function geom.inRect(x, z, r)
  return x >= r.x1 and x <= r.x2 and z >= r.z1 and z <= r.z2
end

-- Distance from a point to the nearest point of a box, 0 inside.
function geom.boxDistance(p, min, max)
  local function axis(v, lo, hi)
    if v < lo then return lo - v end
    if v > hi then return v - hi end
    return 0
  end
  return axis(p.x, min.x, max.x) + axis(p.y, min.y, max.y) + axis(p.z, min.z, max.z)
end

-- Serpentine (boustrophedon) order over a w-wide footprint. The cursor is the only
-- progress state, so these two must stay exact inverses of each other.
function geom.cellOffset(i, w)
  local row = math.floor(i / w)
  local col = i % w
  if row % 2 == 1 then col = w - 1 - col end
  return col, row
end

function geom.cellIndex(col, row, w)
  if row % 2 == 1 then col = w - 1 - col end
  return row * w + col
end

-- A reversed band starts at the cell where the band above stops, so the turtle only goes down
-- between two bands.
function geom.walkOffset(i, w, cells, reverse)
  if reverse then i = cells - 1 - i end
  return geom.cellOffset(i, w)
end

function geom.walkIndex(col, row, w, cells, reverse)
  local i = geom.cellIndex(col, row, w)
  if reverse then i = cells - 1 - i end
  return i
end

function geom.chunkOf(x, z)
  return math.floor(x / 16), math.floor(z / 16)
end

function geom.chunkKey(cx, cz)
  return cx .. "," .. cz
end

return geom
