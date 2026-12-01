-- End-to-end run of the bottom bands in the CC emulator. Region "flat" has flat bedrock at
-- y -64 and a 1-layer last band there, so the walk layer of that band is in bedrock. Region
-- "rough" has bedrock in 5 uneven layers, as in vanilla, and also a 1-layer last band.

package.path = "tests/?.lua;src/?.lua;" .. package.path

local cc = require("sim.cc")
local sim = cc.sim
-- Run from the repository root: lua tests/sim_bedrock.lua [-v] [seed]
local SEED = 0
for _, a in ipairs(arg or {}) do
  if a == "-v" then sim.verbose = true end
  if tonumber(a) then SEED = tonumber(a) end
end

local OW = "minecraft:overworld"
local KEY = "sim-key"
local failures = 0

local function check(ok, what)
  if ok then
    print("ok   " .. what)
  else
    failures = failures + 1
    print("FAIL " .. what)
  end
end

local function file(v) return cc.serialize(v) end

local function readTable(c, path)
  local body = c.files[path]
  if not body then return nil end
  return load("return " .. body, "=t", "t", {})()
end

-- World ----------------------------------------------------------------------------------------

local FLAT = { min = { x = 0, y = -64, z = 0 }, max = { x = 7, y = -58, z = 7 } }
local ROUGH = { min = { x = 8, y = -64, z = 0 }, max = { x = 15, y = -58, z = 15 } }

-- A fixed hash in place of math.random, so every run has the same world. Vanilla bedrock is
-- on y -64 and becomes less frequent up to y -60.
local function isBedrock(x, y, z)
  if y == -64 then return true end
  if x < ROUGH.min.x or y > -60 then return false end
  local h = (x * 73856093 + y * 19349663 + z * 83492791 + SEED * 2654435761) % 5
  return h < -60 - y + 1
end

for x = -4, 20 do
  for z = -4, 20 do
    for y = -64, -57 do
      cc.setBlock(OW, { x = x, y = y, z = z }, { name = isBedrock(x, y, z) and "minecraft:bedrock" or "minecraft:stone" })
    end
  end
end

sim.storage.output = { items = {}, full = false }
sim.storage.fuel = { items = {}, full = false }
for _ = 1, 20 do sim.storage.fuel.items[#sim.storage.fuel.items + 1] = { name = "minecraft:coal_block", count = 64 } end

-- Computers ------------------------------------------------------------------------------------

local hub = cc.computer({
  id = 1,
  label = "hub",
  dim = OW,
  pos = { x = 0, y = 50, z = -20 },
  program = "src/hub/main.lua",
  files = {
    ["/ccquarry/hub.cfg"] = file({
      name = "main",
      key = KEY,
      operatorKey = "op",
      leaseTimeout = 600,
      sites = {
        {
          name = "ow",
          dim = OW,
          regions = {
            { name = "flat", min = FLAT.min, max = FLAT.max, priority = 2 },
            { name = "rough", min = ROUGH.min, max = ROUGH.max, priority = 1 },
          },
        },
      },
    }),
  },
})

for i, p in ipairs({ { -5, 40, -5 }, { 20, 41, -5 }, { -5, 42, 20 }, { 20, 43, 20 } }) do
  local pos = { x = p[1], y = p[2], z = p[3] }
  cc.computer({
    id = 9 + i,
    dim = OW,
    pos = pos,
    program = "src/anchor/main.lua",
    files = { ["/ccquarry/anchor.cfg"] = file({ name = "main", key = KEY, site = "ow", pos = pos, probeChannel = 6470 }) },
  })
end

local turtles = {}
for i, p in ipairs({ { 2, -40, 2 }, { 12, -40, 4 } }) do
  turtles[i] = cc.computer({
    id = 19 + i,
    label = "t-" .. (19 + i),
    dim = OW,
    program = "src/turtle/main.lua",
    files = { ["/ccquarry/turtle.cfg"] = file({ name = "main", key = KEY, probeChannel = 6470 }) },
    turtle = {
      pos = { x = p[1], y = p[2], z = p[3] },
      facing = i % 4,
      fuel = 3000,
      fuelLimit = 20000,
      inv = {
        [15] = { name = "enderstorage:ender_chest", count = 1, freq = "output", unique = true },
        [16] = { name = "enderstorage:ender_chest", count = 1, freq = "fuel", unique = true },
      },
    },
  })
end

-- Script ---------------------------------------------------------------------------------------

local function underBedrock(x, y, z, top)
  for above = y + 1, top do
    if isBedrock(x, above, z) then return true end
  end
  return false
end

-- Every block of the region is gone, except bedrock and the blocks under bedrock in a column.
local function allMined(r)
  for x = r.min.x, r.max.x do
    for y = r.min.y, r.max.y do
      for z = r.min.z, r.max.z do
        local b = cc.getBlock(OW, { x = x, y = y, z = z })
        if b and b.name ~= "minecraft:bedrock" and not underBedrock(x, y, z, r.max.y) then
          return false, ("%s at %d %d %d"):format(b.name, x, y, z)
        end
      end
    end
  end
  return true
end

local function siteDone()
  local st = readTable(hub, "/ccquarry/hub.state")
  local site = st and st.plan and st.plan.sites[1]
  if not site then return false end
  for _, r in ipairs(site.regions) do
    local nb = math.ceil((r.max.y - r.min.y + 1) / 3)
    for _, sec in ipairs(r.sectors) do
      if sec.d < nb then return false end
    end
  end
  return true
end

local finished = cc.run(2500, siteDone, 10)
cc.run(sim.time + 120)

print(("simulated %.0f s"):format(sim.time))
check(#sim.errors == 0, "no computer crashed")
for _, e in ipairs(sim.errors) do print("  " .. e) end
check(finished, "hub plan reports the site done")
local ok, where = allMined(FLAT)
check(ok, "flat region mined down to the bedrock" .. (where and (": " .. where) or ""))
ok, where = allMined(ROUGH)
check(ok, "rough region mined down to the bedrock" .. (where and (": " .. where) or ""))
local hubLog = hub.files["/ccquarry/hub.log"] or ""
check(hubLog:find("FAULT") == nil, "no turtle reported a fault")
for _, t in ipairs(turtles) do
  local st = readTable(t, "/ccquarry/state")
  check(st and st.state == "PARK", "turtle " .. t.id .. " parked at the end")
end

if failures > 0 then
  print(failures .. " check(s) failed")
  for _, t in ipairs(turtles) do
    print("--- turtle.log of #" .. t.id)
    local lines = {}
    for line in (t.files["/ccquarry/turtle.log"] or ""):gmatch("[^\n]+") do lines[#lines + 1] = line end
    for i = math.max(1, #lines - 30), #lines do print("  " .. lines[i]) end
  end
  print("--- hub.log")
  local lines = {}
  for line in hubLog:gmatch("[^\n]+") do lines[#lines + 1] = line end
  for i = math.max(1, #lines - 40), #lines do print("  " .. lines[i]) end
  os.exit(1)
end
print("all checks passed")
