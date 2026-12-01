-- Plan: sites, regions, sectors, bands, units and chunk lists. No CC APIs.
--
-- Units are not stored one by one. Bands of a sector finish strictly top-down and a sector has
-- at most one lease, so a sector record holds the count of DONE bands (d) and the state of the
-- one current band (cursor c, holder h, lease live seconds used u, failed f). This keeps
-- hub.state small enough for a computer's disk.

local geom = require("common.geom")
local dims = require("common.dims")

local plan = {}

local NAME_PATTERN = "^[%w_%-%.]+$"

function plan.new(name, sector)
  return {
    name = name or "main",
    sector = { x = sector and sector.x or 8, z = sector and sector.z or 8 },
    sites = {},
    paused = false,
    finished = false,
  }
end

function plan.validName(name)
  return type(name) == "string" and name:match(NAME_PATTERN) ~= nil
end

function plan.site(p, name)
  for _, s in ipairs(p.sites) do
    if s.name == name then return s end
  end
  return nil
end

function plan.region(site, name)
  for _, r in ipairs(site.regions) do
    if r.name == name then return r end
  end
  return nil
end

function plan.sitesInDim(p, dim)
  local out = {}
  for _, s in ipairs(p.sites) do
    if s.dim == dim then out[#out + 1] = s end
  end
  return out
end

function plan.addSite(p, name, dim, opts)
  opts = opts or {}
  if not plan.validName(name) then return nil, "site name may only use letters, digits, '_', '-' and '.'" end
  if type(dim) ~= "string" or dim == "" then return nil, "missing dimension id" end
  if plan.site(p, name) then return nil, "site " .. name .. " already exists" end
  local site = {
    name = name,
    dim = dim,
    travelBase = opts.travelBase,
    chunkBudget = opts.chunkBudget or 30,
    junk = opts.junk,
    docks = {},
    dockQueue = {},
    regions = {},
    paused = false,
    finished = false,
  }
  p.sites[#p.sites + 1] = site
  return site
end

function plan.setChunkBudget(p, siteName, chunks)
  local site = plan.site(p, siteName)
  if not site then return nil, "no site " .. tostring(siteName) end
  chunks = tonumber(chunks)
  if not chunks or chunks < 1 or chunks ~= math.floor(chunks) then return nil, "the chunk budget must be a whole number above 0" end
  site.chunkBudget = chunks
  return site
end

function plan.bandCount(region)
  return math.ceil((region.max.y - region.min.y + 1) / 3)
end

-- A 3-layer band is walked on its middle layer; a thinner bottom band on its top layer.
function plan.band(region, b)
  local top = region.max.y - 3 * b
  local bottom = math.max(region.min.y, top - 2)
  local layers = top - bottom + 1
  return {
    index = b,
    top = top,
    bottom = bottom,
    layers = layers,
    walkY = layers == 3 and top - 1 or top,
    digUp = layers == 3,
    digDown = layers >= 2,
    last = bottom == region.min.y,
  }
end

function plan.buildSectors(region, sx, sz)
  local w = region.max.x - region.min.x + 1
  local d = region.max.z - region.min.z + 1
  local cols, rows = math.ceil(w / sx), math.ceil(d / sz)
  region.cols, region.rows = cols, rows
  region.sectors = {}
  for r = 0, rows - 1 do
    for c = 0, cols - 1 do
      local x1 = region.min.x + c * sx
      local z1 = region.min.z + r * sz
      region.sectors[#region.sectors + 1] = {
        i = r * cols + c,
        x1 = x1,
        z1 = z1,
        x2 = math.min(x1 + sx - 1, region.max.x),
        z2 = math.min(z1 + sz - 1, region.max.z),
        d = 0,
        c = 0,
        h = nil,
        u = 0,
        f = nil,
        sk = 0,
      }
    end
  end
end

function plan.sector(region, i)
  return region.sectors[i + 1]
end

function plan.sectorArea(s)
  return (s.x2 - s.x1 + 1) * (s.z2 - s.z1 + 1)
end

function plan.sectorDone(region, s)
  return s.d >= plan.bandCount(region)
end

function plan.highestTop(site)
  local top
  for _, r in ipairs(site.regions) do
    if not top or r.max.y > top then top = r.max.y end
  end
  return top
end

function plan.travelBase(site)
  if site.travelBase then return site.travelBase end
  local top = plan.highestTop(site)
  return top and top + 2 or nil
end

function plan.lanes(site)
  local T = plan.travelBase(site)
  if not T then return nil end
  return { T = T, L0 = T, L1 = T + 1, L2 = T + 2, L3 = T + 3, park = T + 4 }
end

function plan.addRegion(p, siteName, c1, c2, name, priority, limits)
  local site = plan.site(p, siteName)
  if not site then return nil, "no site " .. tostring(siteName) end
  local lim = dims.get(limits, site.dim)
  if not lim then return nil, "no limits for dimension " .. site.dim .. ": add it to dims in hub.cfg" end
  local min, max = geom.normBox(c1, c2)
  local cmin, cmax, clamped = dims.clamp(lim, min, max)
  if not cmin then return nil, clamped end
  name = name or ("r" .. (#site.regions + 1))
  if not plan.validName(name) then return nil, "region name may only use letters, digits, '_', '-' and '.'" end
  if plan.region(site, name) then return nil, "region " .. name .. " already exists in " .. siteName end

  local T = site.travelBase
  if T then
    if T <= cmax.y then
      return nil, ("travelBase %d of site %s is not above the region top %d"):format(T, siteName, cmax.y)
    end
  else
    T = math.max(plan.highestTop(site) or cmax.y, cmax.y) + 2
  end
  local ok, err = dims.lanesFit(lim, T)
  if not ok then return nil, err end

  local region = {
    name = name,
    min = cmin,
    max = cmax,
    priority = tonumber(priority) or 1,
  }
  plan.buildSectors(region, p.sector.x, p.sector.z)
  site.regions[#site.regions + 1] = region
  site.finished = false
  return region, { clamped = clamped, travelBase = T }
end

function plan.removeRegion(p, siteName, name)
  local site = plan.site(p, siteName)
  if not site then return false, "no site " .. tostring(siteName) end
  for i, r in ipairs(site.regions) do
    if r.name == name then
      for _, s in ipairs(r.sectors) do
        if s.h then return false, "region has an active lease; recall its turtles first" end
      end
      table.remove(site.regions, i)
      return true
    end
  end
  return false, "no region " .. tostring(name)
end

local function boxesOverlap(a, b)
  return a.min.x <= b.max.x and b.min.x <= a.max.x and a.min.y <= b.max.y and b.min.y <= a.max.y
    and a.min.z <= b.max.z and b.min.z <= a.max.z
end

-- X and Z cuts come first, so the full-height pieces are as large as possible. A piece cut on Y
-- sits under or over the other region, and nothing makes that region go first.
local function subtractBox(a, b)
  if not boxesOverlap(a, b) then return { a } end
  local out = {}
  local lo, hi = geom.copy(a.min), geom.copy(a.max)
  for _, axis in ipairs({ "x", "z", "y" }) do
    if lo[axis] < b.min[axis] then
      local top = geom.copy(hi)
      top[axis] = b.min[axis] - 1
      out[#out + 1] = { min = geom.copy(lo), max = top }
      lo[axis] = b.min[axis]
    end
    if hi[axis] > b.max[axis] then
      local bottom = geom.copy(lo)
      bottom[axis] = b.max[axis] + 1
      out[#out + 1] = { min = bottom, max = geom.copy(hi) }
      hi[axis] = b.max[axis]
    end
  end
  return out
end

-- Returns the pairs { a, b } of regions in the site that share blocks.
function plan.overlaps(site)
  local out = {}
  for i, a in ipairs(site.regions) do
    for j = i + 1, #site.regions do
      local b = site.regions[j]
      if boxesOverlap(a, b) then out[#out + 1] = { a, b } end
    end
  end
  return out
end

-- Bands count from the region top, so a piece with the same top keeps the bands that are done
-- in all old sectors under its new sector.
local function carryProgress(old, piece)
  if piece.max.y ~= old.max.y then return end
  local bands = plan.bandCount(piece)
  for _, s in ipairs(piece.sectors) do
    local d
    for _, o in ipairs(old.sectors) do
      if o.x1 <= s.x2 and s.x1 <= o.x2 and o.z1 <= s.z2 and s.z1 <= o.z2 then
        d = math.min(d or o.d, o.d)
      end
    end
    s.d = math.min(d or 0, bands)
  end
end

-- The first region in the list keeps the shared blocks and each later region is cut into
-- cuboid pieces around them. Pieces get new names, so unit ids of the old region become stale
-- and a turtle that still holds one is revoked. Returns the changes ({ from, into = names })
-- and the leases this takes from turtles.
function plan.separateRegions(p, siteName)
  local site = plan.site(p, siteName)
  if not site then return nil, "no site " .. tostring(siteName) end
  local taken = {}
  for _, r in ipairs(site.regions) do taken[r.name] = true end
  local kept, changes, revoked = {}, {}, {}
  for _, r in ipairs(site.regions) do
    local pieces = { r }
    for _, k in ipairs(kept) do
      local cut = {}
      for _, box in ipairs(pieces) do
        for _, part in ipairs(subtractBox(box, k)) do cut[#cut + 1] = part end
      end
      pieces = cut
    end
    if #pieces == 1 and pieces[1] == r then
      kept[#kept + 1] = r
    else
      for _, s in ipairs(r.sectors) do
        if s.h then revoked[#revoked + 1] = { turtle = s.h, unit = plan.currentUnitId(site, r, s) } end
      end
      local names = {}
      for _, box in ipairs(pieces) do
        local n = 1
        while taken[r.name .. "." .. n] do n = n + 1 end
        local name = r.name .. "." .. n
        taken[name] = true
        local piece = {
          name = name,
          min = box.min,
          max = box.max,
          priority = r.priority,
          bedrock = r.bedrock and box.min.y == r.min.y or nil,
        }
        plan.buildSectors(piece, p.sector.x, p.sector.z)
        carryProgress(r, piece)
        kept[#kept + 1] = piece
        names[#names + 1] = name
      end
      changes[#changes + 1] = { from = r.name, into = names }
    end
  end
  site.regions = kept
  if #changes > 0 then site.finished = plan.siteComplete(site) end
  return changes, revoked
end

function plan.addDock(p, siteName, pos, facing)
  local site = plan.site(p, siteName)
  if not site then return nil, "no site " .. tostring(siteName) end
  facing = tonumber(facing)
  if not facing or facing < 0 or facing > 3 then return nil, "facing must be 0..3 (0=+Z 1=-X 2=-Z 3=+X)" end
  local dock = { x = pos.x, y = pos.y, z = pos.z, facing = facing, holder = nil, u = 0 }
  site.docks[#site.docks + 1] = dock
  return dock, #site.docks
end

function plan.pickup(site)
  local d = site.docks[1]
  if d then return { x = d.x, y = d.y, z = d.z, facing = d.facing, dock = 1 } end
  return nil
end

function plan.unitId(siteName, regionName, s, b)
  return ("%s/%s/s%d/b%d"):format(siteName, regionName, s, b)
end

function plan.parseUnitId(id)
  if type(id) ~= "string" then return nil end
  local site, region, s, b = id:match("^([^/]+)/([^/]+)/s(%d+)/b(%d+)$")
  if not site then return nil end
  return site, region, tonumber(s), tonumber(b)
end

function plan.findUnit(p, id)
  local siteName, regionName, s, b = plan.parseUnitId(id)
  if not siteName then return nil end
  local site = plan.site(p, siteName)
  local region = site and plan.region(site, regionName)
  local sector = region and plan.sector(region, s)
  if not sector or b >= plan.bandCount(region) then return nil end
  return site, region, sector, b
end

function plan.unitStatus(region, sector, b)
  if b < sector.d then return "DONE" end
  if b > sector.d then return "BLOCKED" end
  if b >= plan.bandCount(region) then return nil end
  if sector.f then return "FAILED" end
  if sector.h then return "LEASED" end
  return "PENDING"
end

function plan.currentUnitId(site, region, sector)
  if plan.sectorDone(region, sector) then return nil end
  return plan.unitId(site.name, region.name, sector.i, sector.d)
end

function plan.unitPayload(site, region, sector)
  local band = plan.band(region, sector.d)
  return {
    unit = plan.unitId(site.name, region.name, sector.i, sector.d),
    site = site.name,
    region = region.name,
    sector = { i = sector.i, x1 = sector.x1, z1 = sector.z1, x2 = sector.x2, z2 = sector.z2 },
    band = band,
    regionTop = region.max.y,
    cursor = sector.c,
    cells = plan.sectorArea(sector),
  }
end

function plan.sectorRemaining(region, s)
  if plan.sectorDone(region, s) then return 0 end
  local area = plan.sectorArea(s)
  local band = plan.band(region, s.d)
  local rowsLeft = band.top - region.min.y + 1
  return area * rowsLeft - math.min(s.c, area) * band.layers
end

function plan.sectorProgress(region, s)
  local total = plan.sectorArea(s) * (region.max.y - region.min.y + 1)
  return (total - plan.sectorRemaining(region, s)) / total
end

function plan.regionVolume(region)
  return (region.max.x - region.min.x + 1) * (region.max.y - region.min.y + 1) * (region.max.z - region.min.z + 1)
end

function plan.regionRemaining(region)
  local n = 0
  for _, s in ipairs(region.sectors) do n = n + plan.sectorRemaining(region, s) end
  return n
end

function plan.siteVolume(site)
  local n = 0
  for _, r in ipairs(site.regions) do n = n + plan.regionVolume(r) end
  return n
end

function plan.siteRemaining(site)
  local n = 0
  for _, r in ipairs(site.regions) do n = n + plan.regionRemaining(r) end
  return n
end

function plan.siteProgress(site)
  local total = plan.siteVolume(site)
  if total == 0 then return 0 end
  return (total - plan.siteRemaining(site)) / total
end

function plan.quarryProgress(p)
  local total, left = 0, 0
  for _, s in ipairs(p.sites) do
    total = total + plan.siteVolume(s)
    left = left + plan.siteRemaining(s)
  end
  if total == 0 then return 0 end
  return (total - left) / total
end

function plan.siteComplete(site)
  for _, r in ipairs(site.regions) do
    for _, s in ipairs(r.sectors) do
      if not plan.sectorDone(r, s) then return false end
    end
  end
  return true
end

-- Chunk lists ---------------------------------------------------------------------------------

local function chunkRect(x1, z1, x2, z2)
  local cx1, cz1 = geom.chunkOf(math.min(x1, x2), math.min(z1, z2))
  local cx2, cz2 = geom.chunkOf(math.max(x1, x2), math.max(z1, z2))
  return { x1 = cx1, z1 = cz1, x2 = cx2, z2 = cz2 }
end

local function addRect(set, r)
  for cx = r.x1, r.x2 do
    for cz = r.z1, r.z2 do set[geom.chunkKey(cx, cz)] = { x = cx, z = cz } end
  end
end

-- Routes go along X first at the start's z, then along Z at the target's x. Over all start
-- points in A and targets in B that covers the X hull at A's z range and the Z hull at B's
-- x range.
local function laneRects(a, b)
  return {
    { x1 = math.min(a.x1, b.x1), x2 = math.max(a.x2, b.x2), z1 = a.z1, z2 = a.z2 },
    { x1 = b.x1, x2 = b.x2, z1 = math.min(a.z1, b.z1), z2 = math.max(a.z2, b.z2) },
  }
end

-- extraPoints are places that must be loaded but are never route endpoints (anchors).
function plan.chunkSet(site, extraPoints)
  local set = {}
  local ends = {}
  for _, r in ipairs(site.regions) do
    ends[#ends + 1] = chunkRect(r.min.x, r.min.z, r.max.x, r.max.z)
  end
  for _, d in ipairs(site.docks) do
    ends[#ends + 1] = chunkRect(d.x, d.z, d.x, d.z)
  end
  for _, r in ipairs(ends) do addRect(set, r) end
  for i, a in ipairs(ends) do
    for j, b in ipairs(ends) do
      if i ~= j then
        for _, lr in ipairs(laneRects(a, b)) do addRect(set, lr) end
      end
    end
  end
  for _, pt in ipairs(extraPoints or {}) do
    addRect(set, chunkRect(pt.x, pt.z, pt.x, pt.z))
  end
  return set
end

function plan.chunkList(site, extraPoints)
  local set = plan.chunkSet(site, extraPoints)
  local list = {}
  for _, c in pairs(set) do list[#list + 1] = c end
  table.sort(list, function(a, b)
    if a.x ~= b.x then return a.x < b.x end
    return a.z < b.z
  end)
  return list, set
end

-- Player ores --------------------------------------------------------------------------------

-- Each found ore stays in hub.state until the operator clears it, and hub.state must fit on
-- the hub disk.
plan.MAX_ORES = 1000

local ORE_PATTERN = "^[%w_%-%.:/%*]+$"

function plan.addPlayerOre(p, pattern)
  if type(pattern) ~= "string" or not pattern:match(ORE_PATTERN) or not pattern:find(":", 1, true) then
    return nil, "a pattern is a block id such as allthemodium:allthemodium_ore; * matches any text"
  end
  p.playerOres = p.playerOres or {}
  for _, have in ipairs(p.playerOres) do
    if have == pattern then return nil, pattern .. " is already in the list" end
  end
  p.playerOres[#p.playerOres + 1] = pattern
  return true
end

function plan.removePlayerOre(p, pattern)
  for i, have in ipairs(p.playerOres or {}) do
    if have == pattern then
      table.remove(p.playerOres, i)
      return true
    end
  end
  return nil, "no pattern " .. tostring(pattern) .. " in the list"
end

local function oreKey(x, y, z)
  return x .. "," .. y .. "," .. z
end

-- Returns the count of new ores and the count dropped at the limit.
function plan.recordOres(site, list)
  site.ores = site.ores or {}
  local count = 0
  for _ in pairs(site.ores) do count = count + 1 end
  local added, dropped = 0, 0
  for _, o in ipairs(type(list) == "table" and list or {}) do
    if type(o) == "table" and type(o.x) == "number" and type(o.y) == "number" and type(o.z) == "number"
      and type(o.name) == "string" then
      local key = oreKey(o.x, o.y, o.z)
      if not site.ores[key] then
        if count >= plan.MAX_ORES then
          dropped = dropped + 1
        else
          site.ores[key] = { x = o.x, y = o.y, z = o.z, name = o.name }
          count = count + 1
          added = added + 1
        end
      end
    end
  end
  return added, dropped
end

function plan.oreList(site)
  local list = {}
  for _, o in pairs(site.ores or {}) do list[#list + 1] = o end
  table.sort(list, function(a, b)
    if a.y ~= b.y then return a.y > b.y end
    if a.x ~= b.x then return a.x < b.x end
    return a.z < b.z
  end)
  return list
end

-- pos nil clears every ore of the site. Returns the count removed.
function plan.clearOres(site, pos)
  if not site.ores then return 0 end
  if not pos then
    local n = #plan.oreList(site)
    site.ores = {}
    return n
  end
  local key = oreKey(pos.x, pos.y, pos.z)
  if not site.ores[key] then return 0 end
  site.ores[key] = nil
  return 1
end

function plan.routeInside(set, from, to)
  local fcx, fcz = geom.chunkOf(from.x, from.z)
  local tcx, tcz = geom.chunkOf(to.x, to.z)
  local step = tcx >= fcx and 1 or -1
  for cx = fcx, tcx, step do
    if not set[geom.chunkKey(cx, fcz)] then return false end
  end
  step = tcz >= fcz and 1 or -1
  for cz = fcz, tcz, step do
    if not set[geom.chunkKey(tcx, cz)] then return false end
  end
  return true
end

return plan
