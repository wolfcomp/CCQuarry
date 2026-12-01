-- Config defaults and merge with the user config.

local config = {}

config.HUB_PATH = "/ccquarry/hub.cfg"
config.TURTLE_PATH = "/ccquarry/turtle.cfg"
config.ANCHOR_PATH = "/ccquarry/anchor.cfg"
config.VIEWER_PATH = "/ccquarry/viewer.cfg"

config.HUB_DEFAULTS = {
  name = "main",
  key = "change-me",
  operatorKey = nil,
  dims = {},
  sector = { x = 8, z = 8 },
  sites = nil,
  enderChests = { outputSlot = 15, fuelSlot = 16 },
  protect = { "minecraft:chest", "minecraft:barrel", "enderstorage:ender_chest", "computercraft:*" },
  junk = {},
  junkEnabled = false,
  playerOres = {},
  minFreeSlots = 1,
  refuelAt = 500,
  fuelReserve = 200,
  autoRefuel = true,
  heartbeat = 5,
  staleAfter = 20,
  lostAfter = 120,
  leaseTimeout = 600,
  dockLeaseTimeout = 120,
  siteSuspendAfter = 30,
  probeChannel = 6470,
  whitelist = nil,
}

config.REMOTE_DEFAULTS = {
  name = "main",
  key = "change-me",
  probeChannel = 6470,
}

local function isArray(t)
  if type(t) ~= "table" then return false end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n == #t
end

-- Lists replace the default list instead of merging by index, so a user protect list of two
-- entries does not keep a third entry from the defaults.
function config.merge(defaults, user)
  local out = {}
  for k, v in pairs(defaults or {}) do
    if type(v) == "table" then out[k] = config.merge(v, nil) else out[k] = v end
  end
  for k, v in pairs(user or {}) do
    local d = out[k]
    if type(v) == "table" and type(d) == "table" and not isArray(v) and not isArray(d) then
      out[k] = config.merge(d, v)
    elseif type(v) == "table" then
      out[k] = config.merge(v, nil)
    else
      out[k] = v
    end
  end
  return out
end

function config.read(path)
  if not fs.exists(path) then return nil end
  local f = fs.open(path, "r")
  local body = f.readAll()
  f.close()
  local value = textutils.unserialize(body)
  if type(value) ~= "table" then return nil, path .. " is not a valid table" end
  return value
end

function config.write(path, value)
  local f = fs.open(path, "w")
  f.write(textutils.serialize(value))
  f.close()
end

function config.load(path, defaults)
  local user, err = config.read(path)
  if err then error(err, 0) end
  return config.merge(defaults, user), user ~= nil
end

return config
