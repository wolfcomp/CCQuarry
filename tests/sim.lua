-- End-to-end run of a hub, anchors, a viewer and four turtles in the CC emulator: two sites in
-- two dimensions, ender chest service, one dock-only turtle, a turtle reboot and a hub reboot.
-- Run from the repository root: lua tests/sim.lua [-v]

package.path = "tests/?.lua;src/?.lua;" .. package.path

local cc = require("sim.cc")
local sim = cc.sim
sim.verbose = arg and arg[1] == "-v"

local OW, END = "minecraft:overworld", "minecraft:the_end"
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

local OW_MIN, OW_MAX = { x = 0, y = 0, z = 0 }, { x = 15, y = 5, z = 15 }
local END_MIN, END_MAX = { x = 100, y = 47, z = 100 }, { x = 115, y = 52, z = 115 }
local PROTECTED = { x = 10, y = 3, z = 10 }
-- Blocks that only a player can mine: one in the walk layer, one in the dig-up layer, and one in
-- the End whose pattern the operator adds while the turtles run.
local PLAYER_ORES = {
  { dim = OW, x = 6, y = 4, z = 3, name = "allthemodium:allthemodium_ore" },
  { dim = OW, x = 3, y = 5, z = 12, name = "allthemodium:vibranium_ore" },
  { dim = END, x = 106, y = 48, z = 109, name = "sim:deep_ore" },
}

-- A player ore in the walk layer makes its cell skipped, so the blocks above and below it in the
-- band can stay too.
local function nextToPlayerOre(dim, x, y, z)
  for _, o in ipairs(PLAYER_ORES) do
    if o.dim == dim and o.x == x and o.z == z and math.abs(o.y - y) <= 1 then return true end
  end
  return false
end

-- Bedrock fills the last band (y 0 to 2) in an irregular shape, as in the real world. It is in
-- the walk layer, over open cells and in the shaft of the sector at 0 0.
local function isBedrock(x, y, z)
  if y == 0 then return (x + z) % 7 == 0 end
  if y == 1 then return (x * 5 + z * 3) % 11 == 0 end
  if y == 2 then return (x + 2 * z) % 13 == 0 end
  return false
end

-- A block under bedrock in its column is out of reach of a turtle in the band.
local function underBedrock(dim, x, y, z)
  if dim ~= OW then return false end
  for above = y + 1, 2 do
    if isBedrock(x, above, z) then return true end
  end
  return false
end

for x = -10, 30 do
  for z = -10, 30 do
    cc.setBlock(OW, { x = x, y = 6, z = z }, { name = "minecraft:grass_block" })
    for y = 0, 5 do
      local name = "minecraft:stone"
      if isBedrock(x, y, z) then
        name = "minecraft:bedrock"
      elseif (x * 3 + z + y) % 23 == 0 then
        name = "minecraft:gravel"
      elseif y == 4 and (x + z) % 11 == 0 then
        name = "minecraft:coal_ore"
      end
      cc.setBlock(OW, { x = x, y = y, z = z }, { name = name })
    end
  end
end
cc.setBlock(OW, PROTECTED, { name = "minecraft:chest", inv = {} })
for x = END_MIN.x, END_MAX.x do
  for z = END_MIN.z, END_MAX.z do
    for y = END_MIN.y, END_MAX.y do cc.setBlock(END, { x = x, y = y, z = z }, { name = "minecraft:end_stone" }) end
  end
end
for _, o in ipairs(PLAYER_ORES) do cc.setBlock(o.dim, o, { name = o.name }) end

-- Dock: output chest below the dock cell, fuel chest in front (facing +X).
local DOCK = { x = 20, y = 8, z = 4, facing = 3 }
cc.setBlock(OW, { x = 20, y = 7, z = 4 }, { name = "minecraft:chest", inv = {} })
local dockFuel = {}
for _ = 1, 10 do dockFuel[#dockFuel + 1] = { name = "minecraft:coal", count = 64 } end
cc.setBlock(OW, { x = 21, y = 8, z = 4 }, { name = "minecraft:chest", inv = dockFuel })

sim.storage.output = { items = {}, full = false }
sim.storage.fuel = { items = {}, full = false }
for _ = 1, 20 do sim.storage.fuel.items[#sim.storage.fuel.items + 1] = { name = "minecraft:coal_block", count = 64 } end

-- Computers ------------------------------------------------------------------------------------

local monitor = {
  lines = {},
  setTextScale = function() end,
  getSize = function() return 79, 26 end,
  setCursorPos = function() end,
  write = function() end,
  setTextColor = function() end,
  setBackgroundColor = function() end,
  clear = function() end,
  isColor = function() return true end,
}

local hub = cc.computer({
  id = 1,
  label = "hub",
  dim = OW,
  pos = { x = 0, y = 50, z = -20 },
  program = "src/hub/main.lua",
  monitor = monitor,
  files = {
    ["/ccquarry/hub.cfg"] = file({
      name = "main",
      key = KEY,
      operatorKey = "op",
      leaseTimeout = 600,
      -- Small inventories in effect, so in-place unloading runs often.
      minFreeSlots = 12,
      playerOres = { "allthemodium:*_ore" },
      sites = {
        {
          name = "ow",
          dim = OW,
          docks = { DOCK },
          regions = { { name = "pit", min = OW_MIN, max = OW_MAX, priority = 1 } },
        },
        {
          name = "end-1",
          dim = END,
          regions = { { name = "outer", min = END_MIN, max = END_MAX, priority = 1 } },
        },
      },
    }),
  },
})

local function anchor(id, dim, site, p)
  return cc.computer({
    id = id,
    dim = dim,
    pos = p,
    program = "src/anchor/main.lua",
    files = { ["/ccquarry/anchor.cfg"] = file({ name = "main", key = KEY, site = site, pos = p, probeChannel = 6470 }) },
  })
end
anchor(10, OW, "ow", { x = -5, y = 40, z = -5 })
anchor(11, OW, "ow", { x = 20, y = 41, z = -5 })
anchor(12, OW, "ow", { x = -5, y = 42, z = 20 })
anchor(13, OW, "ow", { x = 20, y = 43, z = 20 })
anchor(14, END, "end-1", { x = 95, y = 60, z = 95 })
anchor(15, END, "end-1", { x = 112, y = 61, z = 95 })
anchor(16, END, "end-1", { x = 95, y = 62, z = 112 })
anchor(17, END, "end-1", { x = 112, y = 63, z = 112 })

local function turtle(id, dim, p, fuel, chests)
  local inv = {}
  if chests then
    inv[15] = { name = "enderstorage:ender_chest", count = 1, freq = "output", unique = true }
    inv[16] = { name = "enderstorage:ender_chest", count = 1, freq = "fuel", unique = true }
  end
  return cc.computer({
    id = id,
    label = "t-" .. id,
    dim = dim,
    program = "src/turtle/main.lua",
    files = { ["/ccquarry/turtle.cfg"] = file({ name = "main", key = KEY, probeChannel = 6470 }) },
    turtle = { pos = p, facing = (id % 4), fuel = fuel, fuelLimit = 20000, inv = inv },
  })
end
local t20 = turtle(20, OW, { x = 2, y = 12, z = 2 }, 400, true)
local t21 = turtle(21, OW, { x = 13, y = 12, z = 13 }, 3000, true)
local t22 = turtle(22, OW, { x = 8, y = 12, z = 8 }, 3000, false)
local t23 = turtle(23, END, { x = 101, y = 60, z = 101 }, 1000, true)
-- Placed on the ground outside the chunk list: it must travel into the region by itself.
local t24 = turtle(24, OW, { x = 28, y = 7, z = 28 }, 2000, true)

cc.computer({
  id = 30,
  dim = OW,
  pos = { x = 0, y = 50, z = -25 },
  program = "src/viewer/main.lua",
  files = { ["/ccquarry/viewer.cfg"] = file({ name = "main", key = KEY }) },
})

-- Script ---------------------------------------------------------------------------------------

cc.at(20, function() hub:type("quarry status") end)
cc.at(30, function() hub:type("quarry ores add sim:deep_ore") end)
cc.at(40, function() hub:type("quarry chunks ow") end)
cc.at(45, function() hub:type("quarry site budget ow 40") end)
cc.at(60, function()
  print(("[%6.1f] forced restart of turtle 20 at %d %d %d"):format(sim.time, t20.turtle.pos.x, t20.turtle.pos.y, t20.turtle.pos.z))
  t20:restart()
end)
cc.at(100, function() hub:type("quarry move 21 end-1") end)
-- The operator breaks turtle 21 at its pickup point and places it in the End.
local movedAt
cc.at(250, function()
  local st = readTable(t21, "/ccquarry/state")
  print(("[%6.1f] turtle 21 is %s at %d %d %d"):format(sim.time, tostring(st and st.state), t21.turtle.pos.x,
    t21.turtle.pos.y, t21.turtle.pos.z))
  movedAt = st and st.state
  t21.dim = END
  t21.turtle.pos = { x = 104, y = 60, z = 104 }
  t21:restart()
end)
cc.at(320, function()
  print(("[%6.1f] forced restart of the hub"):format(sim.time))
  hub:restart()
end)
cc.at(180, function() sim.storage.output.full = true end)
cc.at(300, function() sim.storage.output.full = false end)
cc.at(360, function()
  print(("[%6.1f] hub off for 100 s"):format(sim.time))
  hub:off()
end)
cc.at(460, function() hub:restart() end)
cc.at(130, function() hub:type("quarry recall 23") end)
cc.at(170, function() hub:type("quarry resume 23") end)
-- A site resume must also free the site from a pause of the whole quarry.
cc.at(480, function() hub:type("quarry pause") end)
cc.at(520, function() hub:type("quarry resume ow") end)
cc.at(530, function() hub:type("quarry resume end-1") end)

-- A recheck while turtle 22 mines, and the REVOKE it sends to turtle 22 gets lost. Turtle 22 must
-- not go on digging in a sector that the hub gives to another turtle. The REVOKE replies to its
-- PROGRESS are lost for 30 s too, so only the heartbeat can stop it in that time.
local lostRevoke
-- The turtle can get the same unit back at once, so the log shows the REVOKE and the state does not.
local function revokesIn22Log()
  local n = 0
  for _ in (t22.files["/ccquarry/turtle.log"] or ""):gmatch("W REVOKE " .. lostRevoke.unit:gsub("%p", "%%%0")) do n = n + 1 end
  return n
end
local function watchRevoke()
  if revokesIn22Log() > lostRevoke.seen then
    lostRevoke.cleared = sim.time
    return
  end
  if sim.time < lostRevoke.at + 120 then cc.at(sim.time + 1, watchRevoke) end
end
local function loseRevokeOf22()
  local st = readTable(t22, "/ccquarry/state")
  if not (st and st.state == "MINE" and st.unit and st.unit.site == "ow") then
    if sim.time < 900 then cc.at(sim.time + 2, loseRevokeOf22) end
    return
  end
  lostRevoke = { unit = st.unit.unit }
  sim.dropRednet = function(from, to, msg)
    if from ~= hub.id or to ~= t22.id or type(msg) ~= "table" or msg.t ~= "REVOKE" then return false end
    if not lostRevoke.at then
      lostRevoke.at = sim.time
      lostRevoke.seen = revokesIn22Log()
      print(("[%6.1f] lost the REVOKE of %s to turtle 22"):format(sim.time, tostring(msg.unit)))
      cc.at(sim.time + 1, watchRevoke)
      return true
    end
    if msg.re and sim.time < lostRevoke.at + 30 then return true end
    return false
  end
  hub:type("quarry recheck ow pit")
end
cc.at(140, loseRevokeOf22)

-- Turtle 20 is pushed one cell along X on a lane, so its journal pose is wrong when it reaches
-- its sector. The GPS check must find it before the turtle digs in the wrong place.
local pushed
local function push20()
  local st = readTable(t20, "/ccquarry/state")
  local p = t20.turtle.pos
  local to = { x = p.x - 1, y = p.y, z = p.z }
  local free = not cc.getBlock(OW, to)
  for _, o in ipairs({ t21, t22, t24 }) do
    if o.dim == OW and o.turtle.pos.x == to.x and o.turtle.pos.y == to.y and o.turtle.pos.z == to.z then free = false end
  end
  if st and st.state == "TRAVEL" and t20.dim == OW and p.y >= 8 and free then
    pushed = { at = sim.time, from = { x = p.x, y = p.y, z = p.z } }
    t20.turtle.pos = to
    print(("[%6.1f] pushed turtle 20 from %d %d %d to %d %d %d"):format(sim.time, p.x, p.y, p.z, to.x, to.y, to.z))
    return
  end
  if sim.time < 900 then cc.at(sim.time + 0.5, push20) end
end
cc.at(200, push20)

-- A relocate makes turtle 24 reboot while it mines. Turtle 24 must get its position and facing
-- from GPS again and then continue to work.
local relocated
local function relocate24()
  local st = readTable(t24, "/ccquarry/state")
  if st and st.state == "MINE" and t24.dim == OW then
    relocated = sim.time
    print(("[%6.1f] relocate turtle 24 while it mines %s"):format(sim.time, tostring(st.unit and st.unit.unit)))
    hub:type("quarry relocate 24")
    return
  end
  if sim.time < 900 then cc.at(sim.time + 2, relocate24) end
end
cc.at(250, relocate24)

local function allMined(dim, min, max)
  for x = min.x, max.x do
    for y = min.y, max.y do
      for z = min.z, max.z do
        local b = cc.getBlock(dim, { x = x, y = y, z = z })
        if b and b.name ~= "minecraft:bedrock" and not (dim == OW and x == PROTECTED.x and y == PROTECTED.y and z == PROTECTED.z)
          and not nextToPlayerOre(dim, x, y, z) and not underBedrock(dim, x, y, z) then
          return false, ("%s at %d %d %d"):format(b.name, x, y, z)
        end
      end
    end
  end
  return true
end

local function hubPlan()
  local st = readTable(hub, "/ccquarry/hub.state")
  return st and st.plan
end

local function siteDone(p, name)
  for _, s in ipairs(p.sites) do
    if s.name == name then
      for _, r in ipairs(s.regions) do
        local nb = math.ceil((r.max.y - r.min.y + 1) / 3)
        for _, sec in ipairs(r.sectors) do
          if sec.d < nb then return false end
        end
      end
      return true
    end
  end
  return false
end

local finished = cc.run(4000, function()
  local p = hubPlan()
  return p and siteDone(p, "ow") and siteDone(p, "end-1")
end, 10)

-- Blocks that come back into a mined pit (from a player, for example) are found by a recheck.
local REFILL = { { x = 5, y = 4, z = 5 }, { x = 12, y = 3, z = 9 }, { x = 1, y = 5, z = 14 } }
local rechecked = false
if finished then
  for _, b in ipairs(REFILL) do cc.setBlock(OW, b, { name = "minecraft:stone" }) end
  hub:type("quarry recheck ow pit")
  rechecked = cc.run(sim.time + 2000, function()
    local p = hubPlan()
    if not (p and siteDone(p, "ow")) then return false end
    for _, b in ipairs(REFILL) do
      if cc.getBlock(OW, b) then return false end
    end
    return true
  end, 10)
end
-- Let the turtles reach the park layer.
cc.run(sim.time + 120)

print(("simulated %.0f s"):format(sim.time))
check(#sim.errors == 0, "no computer crashed")
for _, e in ipairs(sim.errors) do print("  " .. e) end
check(finished, "hub plan reports both sites done")
check(rechecked, "a recheck mined the blocks that came back and finished the site again")
check(pushed ~= nil, "turtle 20 was pushed off its journal pose on a lane")
check((t20.files["/ccquarry/turtle.log"] or ""):find("GPS wins", 1, true) ~= nil,
  "turtle 20 found the push with GPS before it mined")
local st20 = readTable(t20, "/ccquarry/state")
local real = t20.turtle.pos
check(st20 and st20.pose and st20.pose.x == real.x and st20.pose.y == real.y and st20.pose.z == real.z,
  "turtle 20's journal pose matches its real position at the end")
local ring = true
for x = OW_MIN.x - 1, OW_MAX.x + 1 do
  for z = OW_MIN.z - 1, OW_MAX.z + 1 do
    if x < OW_MIN.x or x > OW_MAX.x or z < OW_MIN.z or z > OW_MAX.z then
      for y = 1, OW_MAX.y do
        if not cc.getBlock(OW, { x = x, y = y, z = z }) then ring = false end
      end
    end
  end
end
check(ring, "no block next to the overworld region was dug")
check(lostRevoke and lostRevoke.at, "the REVOKE of a recheck to turtle 22 was lost")
if lostRevoke and lostRevoke.at then
  local again = (hub.files["/ccquarry/hub.log"] or ""):find("REVOKE " .. lostRevoke.unit .. " to 22 again", 1, true)
  check(again ~= nil, "the hub sent the lost REVOKE again with a heartbeat")
  check(lostRevoke.cleared and lostRevoke.cleared - lostRevoke.at <= 15,
    ("turtle 22 got the REVOKE in %s s"):format(tostring(lostRevoke.cleared and lostRevoke.cleared - lostRevoke.at)))
end
local ok, where = allMined(OW, OW_MIN, OW_MAX)
check(ok, "overworld region mined down to the bedrock" .. (where and (": " .. where) or ""))
ok, where = allMined(END, END_MIN, END_MAX)
check(ok, "end region mined" .. (where and (": " .. where) or ""))

local stored = 0
for _, it in ipairs(sim.storage.output.items) do stored = stored + it.count end
check(stored > 0, ("items reached the output frequency (%d)"):format(stored))
local docked = 0
for _, it in ipairs(cc.getBlock(OW, { x = 20, y = 7, z = 4 }).inv) do docked = docked + it.count end
check(docked > 0, ("dock-only turtle unloaded at the dock (%d)"):format(docked))
check(sim.lost == 0, ("no items lost to a full inventory (%d)"):format(sim.lost))

local p = hubPlan()
local skipped = 0
for _, s in ipairs(p and p.sites or {}) do
  for _, r in ipairs(s.regions) do
    for _, sec in ipairs(r.sectors) do skipped = skipped + (sec.sk or 0) end
  end
end
check(skipped > 0, ("the protected chest was reported as a skipped cell (%d)"):format(skipped))
check(cc.getBlock(OW, PROTECTED) ~= nil, "protected chest still there")

local found = {}
for _, s in ipairs(p and p.sites or {}) do
  for _, o in pairs(s.ores or {}) do found[s.dim .. " " .. o.x .. " " .. o.y .. " " .. o.z] = o.name end
end
for _, o in ipairs(PLAYER_ORES) do
  local b = cc.getBlock(o.dim, o)
  check(b and b.name == o.name, ("player ore %s at %d %d %d is still there"):format(o.name, o.x, o.y, o.z))
  check(found[o.dim .. " " .. o.x .. " " .. o.y .. " " .. o.z] == o.name,
    ("the hub stored the position of %s at %d %d %d"):format(o.name, o.x, o.y, o.z))
end
hub:type("quarry ores found")
cc.run(sim.time + 2)
local listed = 0
for _, line in ipairs(hub.out) do
  for _, o in ipairs(PLAYER_ORES) do
    if line:find(("%d %d %d %s"):format(o.x, o.y, o.z, o.name), 1, true) then listed = listed + 1 end
  end
end
check(listed == #PLAYER_ORES, ("quarry ores found lists every player ore (%d)"):format(listed))

check((hub.files["/ccquarry/hub.log"] or ""):find("NO_WORK outside_claims to 24", 1, true) ~= nil,
  "turtle 24 started outside the claims")
check((t24.turtle.dug or 0) > 0, "turtle 24 travelled into the region and mined")
local log24 = t24.files["/ccquarry/turtle.log"] or ""
local rebootAt = log24:find("relocate: reboot", 1, true)
check(relocated and rebootAt, "turtle 24 rebooted for a relocate while it mined")
check(rebootAt and log24:find("registered: site ow", rebootAt, true), "turtle 24 registered again after the relocate")
local st24 = readTable(t24, "/ccquarry/state")
local real24 = t24.turtle
check(st24 and st24.pose and st24.pose.x == real24.pos.x and st24.pose.y == real24.pos.y and st24.pose.z == real24.pos.z
  and st24.pose.facing == real24.facing, "turtle 24's journal pose and facing match the real ones at the end")

for _, t in ipairs({ t20, t21, t22, t23, t24 }) do
  local st = readTable(t, "/ccquarry/state")
  print(("  turtle %d: state %s, site %s, fuel %d, moves %d, dug %d, at %d %d %d"):format(t.id, tostring(st and st.state),
    tostring(st and st.site), t.turtle.fuel, t.turtle.moves or 0, t.turtle.dug or 0, t.turtle.pos.x, t.turtle.pos.y,
    t.turtle.pos.z))
  check(st and st.state == "PARK", "turtle " .. t.id .. " parked at the end")
  check(t.turtle.inv[15] or t.id == 22, "turtle " .. t.id .. " still holds its ender chests")
end
local st23 = readTable(t23, "/ccquarry/state")
check(st23 and st23.site == "end-1", "the End turtle was given the End site")
check(movedAt == "PICKUP", "turtle 21 waited in PICKUP for the operator")
local st21 = readTable(t21, "/ccquarry/state")
check(st21 and st21.site == "end-1", "turtle 21 joined end-1 after the move")
check(t21.turtle.pos.x >= END_MIN.x, "turtle 21 worked in the End")

local budgetSet = false
for _, line in ipairs(hub.out) do
  if line:find("Chunk budget of ow is now 40", 1, true) then budgetSet = true end
end
local finalPlan = hubPlan()
check(budgetSet and finalPlan and finalPlan.sites[1].chunkBudget == 40, "quarry site budget changed the budget and it was saved")

local hubLog = hub.files["/ccquarry/hub.log"] or ""
check(hubLog:find("FAULT %d+ STORAGE_FULL") ~= nil, "a full output frequency was reported as STORAGE_FULL")
check(hubLog:find("RELEASE [^\n]+ by 23 %(recall%)") ~= nil, "a recalled turtle released its unit")

for _, c in ipairs({ hub, t20, t21, t22, t23 }) do
  for path, body in pairs(c.files) do
    if path:match("%.log$") then
      for line in body:gmatch("[^\n]+") do
        if line:match("^%S+ E ") then
          failures = failures + 1
          print(("FAIL #%d logged an error: %s"):format(c.id, line))
        end
      end
    end
  end
end

if failures > 0 then
  print(failures .. " check(s) failed")
  for _, c in ipairs({ hub, t20, t21, t22, t23 }) do
    print("--- last output of #" .. c.id)
    for i = math.max(1, #c.out - 25), #c.out do print("  " .. c.out[i]) end
  end
  print("--- hub.log")
  local lines = {}
  for line in (hub.files["/ccquarry/hub.log"] or ""):gmatch("[^\n]+") do lines[#lines + 1] = line end
  for i = math.max(1, #lines - 60), #lines do print("  " .. lines[i]) end
  os.exit(1)
end
print("all checks passed")
