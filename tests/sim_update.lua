-- End-to-end run of the git install and update flow (12.3, 12.4) in the CC emulator: every role
-- installs with install.lua, the hub pushes a new commit, an offline turtle and anchor catch
-- up when they come back, and a commit that does not compile is refused.
-- Run from the repository root: lua tests/sim_update.lua [-v]

package.path = "tests/?.lua;src/?.lua;" .. package.path

local cc = require("sim.cc")
local sim = cc.sim
sim.verbose = arg and arg[1] == "-v"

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

-- Repository with three commits: C1 is the working tree, C2 changes geom.lua, C3 breaks ui.lua.
local function readRepo(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local C1, C2, C3 = ("1"):rep(40), ("2"):rep(40), ("3"):rep(40)
local MARK = "\n-- sim commit 2\n"
local commits = {}
commits[C1] = readRepo
commits[C2] = function(path)
  local s = readRepo(path)
  if s and path == "src/common/geom.lua" then s = s .. MARK end
  return s
end
commits[C3] = function(path)
  if path == "src/hub/ui.lua" then return "this is not lua (" end
  return commits[C2](path)
end
-- C4 compiles but the turtle program crashes on boot, so only a rollback through the startup
-- wrapper can bring the turtle back.
local C4 = ("4"):rep(40)
local BOOM = "sim commit 4 boom"
commits[C4] = function(path)
  if path == "src/turtle/main.lua" then return "error('" .. BOOM .. "')" end
  return commits[C2](path)
end
local tip = C1

sim.http = function()
  local function handle(body)
    return { readAll = function() return body end, close = function() end, getResponseCode = function() return 200 end }
  end
  return {
    get = function(url)
      local ref = url:match("^https://api%.github%.com/repos/[^/]+/[^/]+/commits/(.+)$")
      if ref then
        local sha = (ref == "master" and tip) or (commits[ref] and ref) or nil
        if not sha then return nil, "Not Found", handle("") end
        return handle(sha)
      end
      local r, path = url:match("^https://raw%.githubusercontent%.com/[^/]+/[^/]+/([^/]+)/([^?]+)")
      if r then
        local getter = commits[r == "master" and tip or r]
        local body = getter and getter(path)
        if not body then return nil, "Not Found", handle("") end
        return handle(body)
      end
      return nil, "Unknown host"
    end,
  }
end

-- World: a 16x6x16 pit, enough work to outlast the push.
local MIN, MAX = { x = 0, y = 0, z = 0 }, { x = 15, y = 5, z = 15 }
for x = MIN.x, MAX.x do
  for z = MIN.z, MAX.z do
    for y = MIN.y, MAX.y do cc.setBlock(OW, { x = x, y = y, z = z }, { name = "minecraft:stone" }) end
  end
end
sim.storage.output = { items = {}, full = false }
sim.storage.fuel = { items = { { name = "minecraft:coal_block", count = 64 } }, full = false }

local hub = cc.computer({
  id = 1,
  dim = OW,
  pos = { x = 0, y = 50, z = -20 },
  program = "install.lua",
  args = { "hub" },
  answers = { "main", KEY, "y" },
})

cc.at(15, function()
  hub:type("quarry site add ow " .. OW)
  hub:type("quarry region add ow 0 0 0 15 5 15 pit 1")
end)

local anchors, t20, viewer = {}, nil, nil
cc.at(30, function()
  for i, p in ipairs({ { -5, 40, -5 }, { 20, 41, -5 }, { -5, 42, 20 }, { 20, 43, 20 } }) do
    anchors[i] = cc.computer({
      id = 9 + i,
      dim = OW,
      pos = { x = p[1], y = p[2], z = p[3] },
      program = "install.lua",
      args = { "anchor", "ow", tostring(p[1]), tostring(p[2]), tostring(p[3]) },
      answers = { "main", KEY, "y" },
    })
  end
  t20 = cc.computer({
    id = 20,
    label = "t-20",
    dim = OW,
    program = "install.lua",
    args = { "turtle" },
    answers = { "main", KEY, "y" },
    turtle = {
      pos = { x = 3, y = 10, z = 3 },
      facing = 0,
      fuel = 2000,
      fuelLimit = 20000,
      inv = {
        [15] = { name = "enderstorage:ender_chest", count = 1, freq = "output", unique = true },
        [16] = { name = "enderstorage:ender_chest", count = 1, freq = "fuel", unique = true },
      },
    },
  })
  viewer = cc.computer({
    id = 30,
    dim = OW,
    pos = { x = 0, y = 50, z = -25 },
    program = "install.lua",
    args = { "viewer" },
    answers = { "main", KEY, "", "y" },
  })
end)

local installedAt = {}
cc.at(90, function()
  for _, c in ipairs({ hub, anchors[1], anchors[4], t20, viewer }) do installedAt[c.id] = c.settings["ccquarry.version"] end
  print(("[%6.1f] turtle 20 and anchor 13 go offline"):format(sim.time))
  t20:off()
  anchors[4]:off()
end)
cc.at(110, function()
  print(("[%6.1f] new commit on the branch; quarry update"):format(sim.time))
  tip = C2
  hub:type("quarry update")
end)
cc.at(300, function()
  print(("[%6.1f] turtle 20 and anchor 13 come back on the old code"):format(sim.time))
  t20:restart()
  anchors[4]:restart()
end)
cc.at(600, function() hub:type("quarry update --ref " .. C3) end)
local crashedOnC4 = false
cc.at(650, function() hub:type("quarry update --ref " .. C4) end)
cc.at(720, function()
  crashedOnC4 = t20.settings["ccquarry.version"] == C4
  print(("[%6.1f] rollback: quarry update --ref C2"):format(sim.time))
  hub:type("quarry update --ref " .. C2)
end)

local function mined()
  for x = MIN.x, MAX.x do
    for y = MIN.y, MAX.y do
      for z = MIN.z, MAX.z do
        if cc.getBlock(OW, { x = x, y = y, z = z }) then return false end
      end
    end
  end
  return true
end

cc.run(2500, function()
  return sim.time > 760 and mined() and t20.settings["ccquarry.version"] == C2
end, 10)
cc.run(sim.time + 60)

print(("simulated %.0f s"):format(sim.time))
local unexpected, boom = {}, 0
for _, e in ipairs(sim.errors) do
  if e:find(BOOM, 1, true) then boom = boom + 1 else unexpected[#unexpected + 1] = e end
end
check(#unexpected == 0, "no unexpected crash")
for _, e in ipairs(unexpected) do print("  " .. e) end
check(crashedOnC4 and boom > 0, "the turtle crashed on the broken commit")
local st20 = t20.files["/ccquarry/state"] and load("return " .. t20.files["/ccquarry/state"])()
check(st20 and st20.state == "PARK", "after the rollback the turtle runs again and parks")
for _, c in ipairs({ hub, anchors[1], anchors[4], t20, viewer }) do
  check(installedAt[c.id] == C1, ("#%d installed at the hub's commit"):format(c.id))
end
check(hub.settings["ccquarry.version"] == C2, "hub runs the new commit")
local remotes = { t20, viewer }
for _, a in ipairs(anchors) do remotes[#remotes + 1] = a end
for _, c in ipairs(remotes) do
  local geom = c.files["/ccquarry/src/common/geom.lua"] or ""
  check(c.settings["ccquarry.version"] == C2 and geom:sub(-#MARK) == MARK, ("#%d updated to the new commit"):format(c.id))
  check(c.files["/startup.lua"] ~= nil, ("#%d has the startup wrapper"):format(c.id))
end
local hubLog = hub.files["/ccquarry/hub.log"] or ""
check(hubLog:find("push of " .. C2, 1, true) ~= nil, "hub pushed the new commit")
local refused = false
for _, line in ipairs(hub.out) do
  if line:find("Hub update failed", 1, true) then refused = true end
end
check(refused, "a commit that does not compile is refused")
check(hub.files["/ccquarry/src/hub/ui.lua"]:find("this is not lua", 1, true) == nil, "the broken file was never written")
check(mined(), "the pit was mined across the update")

if failures > 0 then
  print(failures .. " check(s) failed")
  for _, c in ipairs({ hub, t20, anchors[4], viewer }) do
    print("--- last output of #" .. c.id)
    for i = math.max(1, #c.out - 25), #c.out do print("  " .. c.out[i]) end
  end
  print("--- hub.log")
  local lines = {}
  for line in hubLog:gmatch("[^\n]+") do lines[#lines + 1] = line end
  for i = math.max(1, #lines - 40), #lines do print("  " .. lines[i]) end
  os.exit(1)
end
print("all checks passed")
