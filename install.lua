-- CCQuarry installer: first install of a role.
-- Usage: install hub
--        install turtle
--        install anchor <site> <x> <y> <z> [dim]
--        install viewer
-- Fetches update.lua, installs the role at the hub's commit, writes the config and startup.lua.

local DEFAULT_URL = "https://github.com/wolfcomp/CCQuarry"
local DEFAULT_BRANCH = "master"
local URL_SETTING = "ccquarry.update_url"
local BRANCH_SETTING = "ccquarry.update_branch"
local ROLE_SETTING = "ccquarry.role"
local ROOT = "/ccquarry"
local SELF = ROOT .. "/update.lua"
local WRAPPER_HEADER = "-- CCQuarry startup wrapper"

local ROLES = { hub = true, turtle = true, anchor = true, viewer = true }
local CONFIG_PATH = {
  hub = ROOT .. "/hub.cfg",
  turtle = ROOT .. "/turtle.cfg",
  anchor = ROOT .. "/anchor.cfg",
  viewer = ROOT .. "/viewer.cfg",
}

local args = { ... }
local role = args[1] and args[1]:lower()
if not ROLES[role] then
  print("Usage: install <hub|turtle|anchor|viewer>")
  print("       install anchor <site> <x> <y> <z> [dim]")
  return
end
if not http then
  printError("The HTTP API is disabled. Enable it in the CC: Tweaked server config.")
  return
end

local function ask(prompt, default)
  write(prompt .. (default and (" [" .. default .. "]") or "") .. ": ")
  local text = read()
  if text == "" then return default end
  return text
end

local function readTable(path)
  if not fs.exists(path) then return nil end
  local f = fs.open(path, "r")
  local value = textutils.unserialize(f.readAll())
  f.close()
  return type(value) == "table" and value or nil
end

local function writeTable(path, value)
  local f = fs.open(path, "w")
  f.write(textutils.serialize(value))
  f.close()
end

local function rawUrl(path)
  local repo = (settings.get(URL_SETTING) or DEFAULT_URL):gsub("/+$", ""):gsub("%.git$", "")
  local branch = settings.get(BRANCH_SETTING) or DEFAULT_BRANCH
  local user, name = repo:match("^https?://github%.com/([^/]+)/([^/]+)")
  if user then
    return ("https://raw.githubusercontent.com/%s/%s/%s/%s?nocache="):format(user, name, branch, path) .. os.epoch("utc")
  end
  return repo .. "/" .. path
end

-- Remotes join on the hub's commit, not the branch tip, so a new computer runs the same code
-- as the fleet.
local function hubCommit(name, key)
  local modem = peripheral.find("modem", function(_, m) return m.isWireless() end)
  if not modem then
    printError("No ender modem found.")
    return nil
  end
  rednet.open(peripheral.getName(modem))
  local hub = rednet.lookup("ccquarry", "hub:" .. name)
  if not hub then return nil end
  local seq = os.epoch("utc")
  for _ = 1, 3 do
    rednet.send(hub, { v = 3, q = name, t = "CV_QUERY", seq = seq, key = key, ts = os.epoch("utc") }, "ccquarry")
    local deadline = os.clock() + 2
    while os.clock() < deadline do
      local id, msg = rednet.receive("ccquarry", deadline - os.clock())
      if id == hub and type(msg) == "table" and msg.re == seq then
        if type(msg.cv) == "string" and #msg.cv == 40 and msg.cv:match("^%x+$") then return msg.cv end
        return nil
      end
    end
  end
  return nil
end

local WRAPPER = [[
-- CCQuarry startup wrapper (written once by install.lua; updates never change it)
local ROLE = %q
local ROOT = "/ccquarry"
local PROGRAM = ROOT .. "/src/" .. ROLE .. "/main.lua"
local CONFIG = ROOT .. "/" .. ROLE .. ".cfg"

if not fs.exists(ROOT .. "/src") and fs.exists(ROOT .. "/src.old") then fs.move(ROOT .. "/src.old", ROOT .. "/src") end

local function readCfg()
  if not fs.exists(CONFIG) then return {} end
  local f = fs.open(CONFIG, "r")
  local value = textutils.unserialize(f.readAll())
  f.close()
  return type(value) == "table" and value or {}
end

local function safeRef(ref)
  return type(ref) == "string" and ref:match("^[%%w%%._%%-/]+$") ~= nil and not ref:find("%%.%%.")
end

-- After a crash the computer listens for CMD update from the hub instead of dropping to the
-- shell, so quarry update --ref <good commit> also repairs computers that crash on boot.
local function recover()
  if ROLE == "hub" then
    sleep(10)
    return
  end
  local cfg = readCfg()
  local modem = peripheral.find("modem", function(_, m) return m.isWireless() end)
  if not modem then
    sleep(60)
    return
  end
  rednet.open(peripheral.getName(modem))
  print("Waiting for an update from the hub; trying again in 120 s.")
  local deadline = os.clock() + 120
  while os.clock() < deadline do
    local id, msg = rednet.receive("ccquarry", math.max(0.1, deadline - os.clock()))
    if type(msg) == "table" and msg.q == cfg.name and msg.key == cfg.key and msg.t == "CMD" and msg.cmd == "update" then
      local now = os.epoch("utc")
      rednet.send(id, { v = 3, q = cfg.name, key = cfg.key, t = "ACK", seq = now, ts = now,
        cv = settings.get("ccquarry.version"), re = msg.seq }, "ccquarry")
      if msg.ref == nil or safeRef(msg.ref) then
        local fn = loadfile(ROOT .. "/update.lua", nil, _ENV)
        if fn then
          if msg.ref then pcall(fn, "--ref", msg.ref) else pcall(fn) end
        end
        return
      end
    end
  end
end

while true do
  _G.ccquarryRestart = nil
  local ok = fs.exists(PROGRAM) and shell.run(PROGRAM)
  if ok and not _G.ccquarryRestart then return end
  if not ok then
    printError("CCQuarry " .. ROLE .. " stopped with an error.")
    recover()
  end
end
]]

local function writeStartup()
  if fs.exists("startup.lua") then
    local f = fs.open("startup.lua", "r")
    local first = f.readLine() or ""
    f.close()
    if first:sub(1, #WRAPPER_HEADER) ~= WRAPPER_HEADER then
      printError("startup.lua exists and is not the CCQuarry wrapper; it was left alone.")
      print("Run " .. ROOT .. "/src/" .. role .. "/main.lua from it.")
      return
    end
  end
  local f = fs.open("startup.lua", "w")
  f.write(WRAPPER:format(role))
  f.close()
end

-- Config --------------------------------------------------------------------------------------

local cfgPath = CONFIG_PATH[role]
local existing = readTable(cfgPath) or {}
local name = ask("Quarry name", existing.name or "main")
local key = ask("Quarry key", existing.key)
if not key or key == "" then
  printError("A key is required.")
  return
end

if role == "hub" then
  if fs.exists(cfgPath) then
    existing.name, existing.key = name, key
    writeTable(cfgPath, existing)
  else
    writeTable(cfgPath, {
      name = name,
      key = key,
      sector = { x = 8, z = 8 },
      dims = {},
      sites = {},
      protect = { "minecraft:chest", "minecraft:barrel", "enderstorage:ender_chest", "computercraft:*" },
      junk = {},
      leaseTimeout = 600,
    })
  end
elseif role == "anchor" then
  local site = args[2] or existing.site
  local x, y, z = tonumber(args[3]), tonumber(args[4]), tonumber(args[5])
  local pos = (x and y and z) and { x = x, y = y, z = z } or existing.pos
  if not site or not pos then
    printError("Usage: install anchor <site> <x> <y> <z> [dim]")
    return
  end
  writeTable(cfgPath, { name = name, key = key, site = site, pos = pos, dim = args[6] or existing.dim, probeChannel = existing.probeChannel or 6470 })
elseif role == "viewer" then
  local opKey = ask("Operator key (empty for read-only)", existing.opKey)
  writeTable(cfgPath, { name = name, key = key, opKey = opKey ~= "" and opKey or nil })
else
  writeTable(cfgPath, { name = name, key = key, probeChannel = existing.probeChannel or 6470 })
end
settings.set(ROLE_SETTING, role)
settings.save()

-- Code ----------------------------------------------------------------------------------------

print("Fetching update.lua")
local res, err = http.get(rawUrl("update.lua"), { ["Cache-Control"] = "no-cache" })
if not res then
  printError("Could not fetch update.lua: " .. tostring(err))
  return
end
local body = res.readAll()
res.close()
if not load(body, "=update.lua", "t", _ENV) then
  printError("Downloaded update.lua does not compile.")
  return
end
local f = fs.open(SELF, "w")
f.write(body)
f.close()

local ref
if role ~= "hub" then
  ref = hubCommit(name, key)
  print(ref and ("Hub runs commit " .. ref:sub(1, 7)) or "No hub answered: installing the latest commit.")
end

local updater = loadfile(SELF, nil, _ENV)
local changed
if ref then changed = updater(role, "--ref", ref) else changed = updater(role) end
if changed == nil then
  printError("Install failed. Fix the problem and run install again.")
  return
end

writeStartup()
print("CCQuarry " .. role .. " installed.")
if role == "hub" then
  print("Reboot, then create the plan: quarry site add, quarry region add, quarry chunks.")
elseif role == "turtle" then
  print("Put the output ender chest in slot 15 and the fuel ender chest in slot 16.")
end
write("Reboot now? (y/n) ")
if read():lower():sub(1, 1) == "y" then os.reboot() end
