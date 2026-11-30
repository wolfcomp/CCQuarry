-- A small CC: Tweaked emulator for desktop Lua: computers with their own globals, events,
-- timers, files and settings; rednet and ender modems; GPS; turtles in a block world.
-- Fidelity is limited to what CCQuarry uses.

local cc = {}

local GPS_CHANNEL = 65534
local MOVE_TIME = 0.4
local ACTION_TIME = 0.05

local sim = {
  time = 0,
  computers = {},
  order = {},
  timers = {},
  nextTimer = 1,
  hosts = {},
  world = {},
  storage = {},
  errors = {},
  lost = 0,
  verbose = false,
}
cc.sim = sim

local function deepcopy(v, seen)
  if type(v) ~= "table" then
    if type(v) == "function" then error("cannot send a function", 3) end
    return v
  end
  seen = seen or {}
  if seen[v] then error("cannot send a recursive table", 3) end
  seen[v] = true
  local out = {}
  for k, val in pairs(v) do out[deepcopy(k, seen)] = deepcopy(val, seen) end
  seen[v] = nil
  return out
end
cc.deepcopy = deepcopy

-- textutils.serialize ---------------------------------------------------------------------------

local function serialize(v, depth)
  depth = depth or 0
  if depth > 60 then error("table too deep to serialize") end
  local t = type(v)
  if t == "table" then
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b)
      if type(a) == type(b) and (type(a) == "number" or type(a) == "string") then return a < b end
      return type(a) < type(b)
    end)
    local parts = {}
    for _, k in ipairs(keys) do
      local key
      if type(k) == "string" and k:match("^[%a_][%w_]*$") then key = k else key = "[" .. serialize(k, depth + 1) .. "]" end
      parts[#parts + 1] = key .. "=" .. serialize(v[k], depth + 1)
    end
    return "{" .. table.concat(parts, ",") .. "}"
  elseif t == "string" then
    return ("%q"):format(v)
  elseif t == "number" then
    if v ~= v then return "0/0" end
    if v == math.huge then return "1/0" end
    if v == -math.huge then return "-1/0" end
    if math.floor(v) == v and math.abs(v) < 2 ^ 53 then return ("%d"):format(v) end
    return ("%.17g"):format(v)
  elseif t == "boolean" or t == "nil" then
    return tostring(v)
  end
  error("cannot serialize type " .. t)
end

cc.serialize = function(v) return serialize(v) end

local function unserialize(s)
  local fn = load("return " .. s, "=unserialize", "t", {})
  if not fn then return nil end
  local ok, v = pcall(fn)
  if ok then return v end
  return nil
end

-- World ----------------------------------------------------------------------------------------

local function wkey(p) return p.x .. "," .. p.y .. "," .. p.z end

function cc.setBlock(dim, p, block)
  sim.world[dim] = sim.world[dim] or {}
  sim.world[dim][wkey(p)] = block
end

function cc.getBlock(dim, p)
  local w = sim.world[dim]
  return w and w[wkey(p)]
end

local function turtleAt(dim, p, except)
  for _, c in pairs(sim.computers) do
    if c.turtle and c ~= except and c.dim == dim and c.turtle.pos.x == p.x and c.turtle.pos.y == p.y
      and c.turtle.pos.z == p.z then
      return c
    end
  end
end

local function blockOrTurtle(c, p)
  local b = cc.getBlock(c.dim, p)
  if b then return b end
  if turtleAt(c.dim, p, c) then return { name = "computercraft:turtle_normal" } end
  return nil
end

local DROPS = {
  ["minecraft:stone"] = "minecraft:cobblestone",
  ["minecraft:grass_block"] = "minecraft:dirt",
  ["minecraft:coal_ore"] = "minecraft:coal",
}
local FUEL = { ["minecraft:coal"] = 80, ["minecraft:charcoal"] = 80, ["minecraft:coal_block"] = 800 }
local DIRS = { [0] = { 0, 1 }, [1] = { -1, 0 }, [2] = { 0, -1 }, [3] = { 1, 0 } }

-- Computers ------------------------------------------------------------------------------------

local Computer = {}
Computer.__index = Computer

local function pos(c)
  return c.turtle and c.turtle.pos or c.pos
end

local function queue(c, ev)
  if c.alive then c.queue[#c.queue + 1] = ev end
end

local function log(c, text)
  c.out[#c.out + 1] = text
  if #c.out > 400 then table.remove(c.out, 1) end
  if sim.verbose then print(("[%6.1f] #%d %s"):format(sim.time, c.id, text)) end
end

local function startTimer(c, t)
  local id = sim.nextTimer
  sim.nextTimer = id + 1
  sim.timers[#sim.timers + 1] = { at = sim.time + math.max(t or 0, 0), comp = c, id = id, boot = c.boots }
  return id
end

local function makeEnv(c)
  local env = {}
  env._G = env
  for _, name in ipairs({ "string", "table", "math", "pairs", "ipairs", "next", "type", "tostring", "tonumber", "select",
    "error", "assert", "pcall", "xpcall", "setmetatable", "getmetatable", "rawget", "rawset", "rawequal", "unpack",
    "coroutine", "load", "debug" }) do
    env[name] = _G[name]
  end
  env.table = setmetatable({ pack = table.pack or function(...) return { n = select("#", ...), ... } end,
    unpack = table.unpack or unpack }, { __index = table })

  local function pullEventRaw(filter) return coroutine.yield(filter) end
  local function pullEvent(filter)
    local ev = table.pack(pullEventRaw(filter))
    if ev[1] == "terminate" then error("Terminated", 0) end
    return table.unpack(ev, 1, ev.n)
  end
  local function sleep(t)
    local id = startTimer(c, t)
    repeat
      local _, p = pullEvent("timer")
    until p == id
  end
  env.sleep = sleep

  env.os = setmetatable({
    pullEventRaw = pullEventRaw,
    pullEvent = pullEvent,
    startTimer = function(t) return startTimer(c, t) end,
    cancelTimer = function(id)
      for i, tm in ipairs(sim.timers) do
        if tm.id == id then
          table.remove(sim.timers, i)
          return
        end
      end
    end,
    queueEvent = function(...) queue(c, table.pack(...)) end,
    clock = function() return sim.time - c.bootAt end,
    epoch = function() return math.floor(1.7e12 + sim.time * 1000) end,
    getComputerID = function() return c.id end,
    getComputerLabel = function() return c.label end,
    setComputerLabel = function(l) c.label = l end,
    reboot = function()
      c.rebootRequested = true
      while true do coroutine.yield("__never") end
    end,
    shutdown = function()
      c.alive = false
      while true do coroutine.yield("__never") end
    end,
  }, { __index = os })

  env.print = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    log(c, table.concat(parts, " "))
  end
  env.printError = function(...) env.print("ERROR", ...) end
  env.write = function(text) log(c, tostring(text)) end
  -- Prompt answers given up front are used first, so installers do not race other events.
  env.read = function()
    if c.answers and #c.answers > 0 then return table.remove(c.answers, 1) end
    local _, line = pullEvent("sim_line")
    return line
  end

  env.term = {
    isColour = function() return false end,
    isColor = function() return false end,
    setTextColor = function() end,
    setTextColour = function() end,
    setBackgroundColor = function() end,
    clear = function() end,
    clearLine = function() end,
    setCursorPos = function() end,
    getCursorPos = function() return 1, 1 end,
    getSize = function() return 51, 19 end,
    write = function(text) log(c, tostring(text)) end,
  }
  env.colors = setmetatable({}, { __index = function() return 1 end })
  env.colours = env.colors
  env.keys = setmetatable({}, { __index = function(_, k) return k end })

  env.textutils = {
    serialize = function(v) return serialize(v) end,
    unserialize = unserialize,
    serialise = function(v) return serialize(v) end,
    unserialise = unserialize,
    pagedPrint = function(text) env.print(text) end,
  }

  env.settings = {
    define = function() end,
    get = function(k) return c.settings[k] end,
    set = function(k, v) c.settings[k] = v end,
    unset = function(k) c.settings[k] = nil end,
    save = function() return true end,
  }

  -- fs: files live in a table; directories are implied by paths.
  local function norm(p) return (("/" .. p):gsub("//+", "/"):gsub("/$", "")) end
  local fs = {}
  function fs.exists(p)
    p = norm(p)
    if p == "" then return true end
    if c.files[p] then return true end
    for k in pairs(c.files) do
      if k:sub(1, #p + 1) == p .. "/" then return true end
    end
    return false
  end
  function fs.isDir(p)
    p = norm(p)
    return fs.exists(p) and c.files[p] == nil
  end
  function fs.getSize(p) return #(c.files[norm(p)] or "") end
  function fs.delete(p)
    p = norm(p)
    c.files[p] = nil
    for k in pairs(c.files) do
      if k:sub(1, #p + 1) == p .. "/" then c.files[k] = nil end
    end
  end
  function fs.move(a, b)
    a, b = norm(a), norm(b)
    if fs.exists(b) then error("File exists: " .. b) end
    local moved = {}
    for k, v in pairs(c.files) do
      if k == a then
        moved[b] = v
      elseif k:sub(1, #a + 1) == a .. "/" then
        moved[b .. k:sub(#a + 1)] = v
      end
    end
    fs.delete(a)
    for k, v in pairs(moved) do c.files[k] = v end
  end
  function fs.combine(a, b) return (norm(a .. "/" .. b):gsub("^/", "")) end
  function fs.getDir(p) return (norm(p):match("^(.*)/[^/]*$") or ""):gsub("^/", "") end
  function fs.list(p)
    p = norm(p)
    local seen, out = {}, {}
    for k in pairs(c.files) do
      if k:sub(1, #p + 1) == p .. "/" then
        local entry = k:sub(#p + 2):match("^[^/]+")
        if not seen[entry] then
          seen[entry] = true
          out[#out + 1] = entry
        end
      end
    end
    table.sort(out)
    return out
  end
  function fs.makeDir() end
  function fs.open(p, mode)
    p = norm(p)
    if mode == "r" then
      local body = c.files[p]
      if not body then return nil end
      local pos = 1
      return {
        readAll = function()
          local r = body:sub(pos)
          pos = #body + 1
          return r
        end,
        readLine = function()
          if pos > #body then return nil end
          local nl = body:find("\n", pos, true)
          local line = body:sub(pos, (nl or #body + 1) - 1)
          pos = (nl or #body) + 1
          return line
        end,
        close = function() end,
      }
    end
    local buf = mode == "a" and { c.files[p] or "" } or {}
    return {
      write = function(s) buf[#buf + 1] = tostring(s) end,
      writeLine = function(s) buf[#buf + 1] = tostring(s) .. "\n" end,
      flush = function() c.files[p] = table.concat(buf) end,
      close = function() c.files[p] = table.concat(buf) end,
    }
  end
  env.fs = fs

  -- Modem and rednet -------------------------------------------------------------------------

  local modem = { channels = {} }
  function modem.isWireless() return true end
  function modem.open(ch) c.channels[ch] = true end
  function modem.close(ch) c.channels[ch] = nil end
  function modem.isOpen(ch) return c.channels[ch] == true end
  function modem.transmit(ch, reply, msg)
    local from = pos(c)
    for _, o in pairs(sim.computers) do
      if o ~= c and o.alive and o.channels[ch] then
        local dist
        if o.dim == c.dim then
          local p = pos(o)
          dist = math.sqrt((p.x - from.x) ^ 2 + (p.y - from.y) ^ 2 + (p.z - from.z) ^ 2)
        end
        queue(o, table.pack("modem_message", "top", ch, reply, deepcopy(msg), dist))
      end
    end
  end

  local monitor = c.monitor
  env.peripheral = {
    find = function(kind, filter)
      local obj = (kind == "modem" and modem) or (kind == "monitor" and monitor) or nil
      if obj and filter and not filter(kind == "modem" and "top" or "right", obj) then return nil end
      return obj
    end,
    getName = function(obj) return obj == modem and "top" or "right" end,
  }

  env.rednet = {
    CHANNEL_BROADCAST = 65535,
    open = function() c.rednetOpen = true end,
    close = function() c.rednetOpen = false end,
    isOpen = function() return c.rednetOpen end,
    send = function(id, msg, protocol)
      local o = sim.computers[id]
      -- A test can lose a message on purpose; rednet.send reports success for a lost message too.
      if sim.dropRednet and sim.dropRednet(c.id, id, msg) then return true end
      if o and o.alive and o.rednetOpen and c.rednetOpen then
        queue(o, table.pack("rednet_message", c.id, deepcopy(msg), protocol))
        return true
      end
      return false
    end,
    broadcast = function(msg, protocol)
      for _, o in pairs(sim.computers) do
        if o ~= c and o.alive and o.rednetOpen then
          queue(o, table.pack("rednet_message", c.id, deepcopy(msg), protocol))
        end
      end
    end,
    receive = function(protocol, timeout)
      local timer = timeout and startTimer(c, timeout)
      while true do
        local ev = table.pack(pullEvent())
        if ev[1] == "rednet_message" and (protocol == nil or ev[4] == protocol) then return ev[2], ev[3], ev[4] end
        if ev[1] == "timer" and ev[2] == timer then return nil end
      end
    end,
    host = function(protocol, name) sim.hosts[protocol .. "|" .. name] = c.id end,
    unhost = function(protocol)
      for k, v in pairs(sim.hosts) do
        if v == c.id and k:sub(1, #protocol + 1) == protocol .. "|" then sim.hosts[k] = nil end
      end
    end,
    lookup = function(protocol, name)
      local id = sim.hosts[protocol .. "|" .. name]
      local o = id and sim.computers[id]
      if o and o.alive and o.rednetOpen then return id end
      return nil
    end,
  }

  env.gps = {
    CHANNEL_GPS = GPS_CHANNEL,
    locate = function(timeout)
      local wasOpen = c.channels[GPS_CHANNEL]
      c.channels[GPS_CHANNEL] = true
      modem.transmit(GPS_CHANNEL, GPS_CHANNEL, "PING")
      local timer = startTimer(c, timeout or 2)
      local fixes = 0
      while true do
        local ev = table.pack(pullEvent())
        if ev[1] == "modem_message" and ev[3] == GPS_CHANNEL and type(ev[5]) == "table" and ev[6] then
          fixes = fixes + 1
        elseif ev[1] == "timer" and ev[2] == timer then
          break
        end
      end
      if not wasOpen then c.channels[GPS_CHANNEL] = nil end
      if fixes >= 3 then
        local p = pos(c)
        return p.x, p.y, p.z
      end
      return nil
    end,
  }

  if c.turtle then env.turtle = cc.turtleApi(c, sleep) end

  -- Modules come from the computer's own /ccquarry/src when installed there, else from the
  -- repository's src tree.
  env.package = { path = "", loaded = {} }
  env.require = function(name)
    local loaded = env.package.loaded
    if loaded[name] ~= nil then return loaded[name] end
    local rel = name:gsub("%.", "/") .. ".lua"
    local fn, err
    local body = c.files["/ccquarry/src/" .. rel]
    if body then
      fn, err = load(body, "=" .. rel, "t", env)
    else
      fn, err = loadfile("src/" .. rel, "t", env)
    end
    if not fn then error(err, 2) end
    local v = fn(name)
    if v == nil then v = true end
    loaded[name] = v
    return v
  end
  env.loadfile = function(path, mode, e)
    local body = c.files[norm(path)]
    if not body then return nil, "File not found" end
    return load(body, "=" .. path, "t", e or env)
  end
  -- Like CC, every program run by the shell gets a fresh module cache.
  env.shell = {
    run = function(path, ...)
      local fn, err = env.loadfile(path)
      if not fn then
        env.printError(err)
        return false
      end
      env.package.loaded = {}
      local ok, perr = xpcall(fn, debug.traceback, ...)
      if not ok then
        env.printError(tostring(perr))
        sim.errors[#sim.errors + 1] = ("#%d %s: %s"):format(c.id, path, tostring(perr))
      end
      return ok
    end,
    getRunningProgram = function() return "" end,
  }
  env.http = sim.http and sim.http(c) or nil
  env.parallel = cc.parallel(env)
  return env
end

function cc.parallel(env)
  local function run(limit, ...)
    local routines = {}
    for i, fn in ipairs({ ... }) do routines[i] = coroutine.create(fn) end
    local count = #routines
    local living = count
    local filters = {}
    local ev = { n = 0 }
    while true do
      for n = 1, count do
        local r = routines[n]
        if r and (filters[r] == nil or filters[r] == ev[1] or ev[1] == "terminate") then
          local ok, param = coroutine.resume(r, table.unpack(ev, 1, ev.n))
          if not ok then error(param, 0) end
          filters[r] = param
          if coroutine.status(r) == "dead" then
            routines[n] = nil
            living = living - 1
            if living <= limit then return n end
          end
        end
      end
      ev = table.pack(env.os.pullEventRaw())
    end
  end
  return {
    waitForAny = function(...) return run(#{ ... } - 1, ...) end,
    waitForAll = function(...) return run(0, ...) end,
  }
end

-- Turtle API -----------------------------------------------------------------------------------

function cc.turtleApi(c, sleep)
  local t = c.turtle
  local api = {}

  local function target(dir)
    local p = t.pos
    if dir == "up" then return { x = p.x, y = p.y + 1, z = p.z } end
    if dir == "down" then return { x = p.x, y = p.y - 1, z = p.z } end
    local d = DIRS[t.facing]
    local s = dir == "back" and -1 or 1
    return { x = p.x + d[1] * s, y = p.y, z = p.z + d[2] * s }
  end

  local function store(item)
    for k = 0, 15 do
      local i = (t.sel - 1 + k) % 16 + 1
      local s = t.inv[i]
      if s and s.name == item.name and s.freq == item.freq and s.count < 64 and not item.unique then
        s.count = s.count + 1
        return true
      end
    end
    for k = 0, 15 do
      local i = (t.sel - 1 + k) % 16 + 1
      if not t.inv[i] then
        t.inv[i] = { name = item.name, count = 1, freq = item.freq, unique = item.unique }
        return true
      end
    end
    sim.lost = sim.lost + 1
    return false
  end

  local function move(dir)
    sleep(MOVE_TIME)
    if t.fuel < 1 then return false, "Out of fuel" end
    local p = target(dir)
    if blockOrTurtle(c, p) then return false, "Movement obstructed" end
    t.pos = p
    t.fuel = t.fuel - 1
    t.moves = (t.moves or 0) + 1
    return true
  end

  api.forward = function() return move("forward") end
  api.back = function() return move("back") end
  api.up = function() return move("up") end
  api.down = function() return move("down") end
  api.turnLeft = function()
    sleep(MOVE_TIME)
    t.facing = (t.facing + 3) % 4
    return true
  end
  api.turnRight = function()
    sleep(MOVE_TIME)
    t.facing = (t.facing + 1) % 4
    return true
  end

  local function detect(dir) return blockOrTurtle(c, target(dir)) ~= nil end
  local function inspect(dir)
    local b = blockOrTurtle(c, target(dir))
    if not b then return false, "No block to inspect" end
    return true, { name = b.name }
  end
  local function dig(dir)
    sleep(ACTION_TIME)
    local p = target(dir)
    local b = cc.getBlock(c.dim, p)
    if not b then
      if turtleAt(c.dim, p, c) then return false, "Cannot break block" end
      return false, "Nothing to dig here"
    end
    if b.name == "minecraft:bedrock" then return false, "Cannot break unbreakable block" end
    if b.protected then return false, "Cannot break protected block" end
    cc.setBlock(c.dim, p, nil)
    if b.name == "enderstorage:ender_chest" then
      store({ name = b.name, freq = b.freq, unique = true })
    else
      store({ name = DROPS[b.name] or b.name })
    end
    t.dug = (t.dug or 0) + 1
    -- Gravel above falls into the dug cell.
    local above = { x = p.x, y = p.y + 1, z = p.z }
    local ab = cc.getBlock(c.dim, above)
    if ab and ab.name == "minecraft:gravel" then
      cc.setBlock(c.dim, above, nil)
      cc.setBlock(c.dim, p, ab)
    end
    return true
  end
  local function place(dir)
    sleep(ACTION_TIME)
    local s = t.inv[t.sel]
    if not s then return false, "No items to place" end
    local p = target(dir)
    if blockOrTurtle(c, p) then return false, "Cannot place block here" end
    local block = { name = s.name, freq = s.freq }
    if s.name == "minecraft:chest" then block.inv = {} end
    cc.setBlock(c.dim, p, block)
    s.count = s.count - 1
    if s.count == 0 then t.inv[t.sel] = nil end
    return true
  end
  local function container(dir)
    local b = cc.getBlock(c.dim, target(dir))
    if not b then return nil end
    if b.name == "enderstorage:ender_chest" then
      sim.storage[b.freq] = sim.storage[b.freq] or { items = {}, full = false }
      return sim.storage[b.freq]
    end
    if b.inv then return { items = b.inv, full = b.full } end
    return nil
  end
  local function drop(dir, n)
    sleep(ACTION_TIME)
    local s = t.inv[t.sel]
    if not s then return false, "No items to drop" end
    local box = container(dir)
    if not box then
      t.inv[t.sel] = nil
      return true
    end
    if box.full then return false, "No space for items" end
    n = math.min(n or s.count, s.count)
    box.items[#box.items + 1] = { name = s.name, count = n }
    s.count = s.count - n
    if s.count == 0 then t.inv[t.sel] = nil end
    return true
  end
  local function suck(dir, n)
    sleep(ACTION_TIME)
    local box = container(dir)
    if not box or #box.items == 0 then return false, "No items to take" end
    local s = t.inv[t.sel]
    if s then return false, "No space for items" end
    local it = table.remove(box.items, 1)
    t.inv[t.sel] = { name = it.name, count = it.count }
    return true
  end
  local function attack() return false, "Nothing to attack here" end

  for dir, suffix in pairs({ forward = "", up = "Up", down = "Down" }) do
    api["detect" .. suffix] = function() return detect(dir) end
    api["inspect" .. suffix] = function() return inspect(dir) end
    api["dig" .. suffix] = function() return dig(dir) end
    api["place" .. suffix] = function() return place(dir) end
    api["drop" .. suffix] = function(n) return drop(dir, n) end
    api["suck" .. suffix] = function(n) return suck(dir, n) end
    api["attack" .. suffix] = attack
  end

  api.select = function(i) t.sel = i return true end
  api.getSelectedSlot = function() return t.sel end
  api.getItemCount = function(i) local s = t.inv[i or t.sel] return s and s.count or 0 end
  api.getItemSpace = function(i) return 64 - api.getItemCount(i) end
  api.getItemDetail = function(i)
    local s = t.inv[i or t.sel]
    if not s then return nil end
    return { name = s.name, count = s.count }
  end
  api.transferTo = function(slot, n)
    local s = t.inv[t.sel]
    if not s then return false end
    local d = t.inv[slot]
    if d and (d.name ~= s.name or d.unique) then return false end
    n = math.min(n or s.count, s.count)
    if d then d.count = d.count + n else t.inv[slot] = { name = s.name, count = n, freq = s.freq, unique = s.unique } end
    s.count = s.count - n
    if s.count == 0 then t.inv[t.sel] = nil end
    return true
  end
  api.getFuelLevel = function() return t.fuel end
  api.getFuelLimit = function() return t.fuelLimit end
  api.refuel = function(n)
    local s = t.inv[t.sel]
    local v = s and FUEL[s.name]
    if not v then return false, "Items not combustible" end
    if n == 0 then return true end
    n = math.min(n or s.count, s.count)
    t.fuel = math.min(t.fuelLimit, t.fuel + v * n)
    s.count = s.count - n
    if s.count == 0 then t.inv[t.sel] = nil end
    return true
  end
  return api
end

-- Scheduler ------------------------------------------------------------------------------------

-- opts: id, label, dim, pos, program (src path), files, settings, turtle, monitor
function cc.computer(opts)
  local c = setmetatable({
    id = opts.id,
    label = opts.label,
    dim = opts.dim,
    pos = opts.pos,
    program = opts.program,
    files = opts.files or {},
    settings = opts.settings or {},
    monitor = opts.monitor,
    turtle = opts.turtle,
    args = opts.args or {},
    answers = opts.answers,
    out = {},
    boots = 0,
  }, Computer)
  if c.turtle then
    c.turtle.inv = c.turtle.inv or {}
    c.turtle.sel = 1
    c.turtle.facing = c.turtle.facing or 0
  end
  sim.computers[c.id] = c
  sim.order[#sim.order + 1] = c
  c:boot()
  return c
end

function Computer:boot()
  self.boots = self.boots + 1
  self.alive = true
  self.queue = {}
  self.channels = {}
  self.rednetOpen = false
  self.rebootRequested = false
  self.bootAt = sim.time
  for k, v in pairs(sim.hosts) do
    if v == self.id then sim.hosts[k] = nil end
  end
  if self.turtle then self.turtle.sel = 1 end
  local env = makeEnv(self)
  self.env = env
  -- Like CC: a startup.lua on the computer runs at boot; otherwise the given program does.
  local fn, args
  if self.files["/startup.lua"] then
    fn = assert(env.loadfile("/startup.lua"))
    args = {}
  else
    fn = assert(loadfile(self.program, "t", env))
    args = self.args
  end
  local me = self
  self.co = coroutine.create(function()
    local ok, err = xpcall(function() return fn(table.unpack(args)) end, debug.traceback)
    if not ok then
      sim.errors[#sim.errors + 1] = ("#%d %s: %s"):format(me.id, me.program, tostring(err))
      print(("[%6.1f] #%d crashed: %s"):format(sim.time, me.id, tostring(err)))
    end
    me.alive = false
  end)
  self.filter = nil
  queue(self, { n = 0 })
end

function Computer:deliver(ev)
  if self.filter ~= nil and self.filter ~= ev[1] and ev[1] ~= "terminate" and ev.n > 0 then return end
  local ok, filter = coroutine.resume(self.co, table.unpack(ev, 1, ev.n))
  if not ok then
    sim.errors[#sim.errors + 1] = ("#%d resume: %s"):format(self.id, tostring(filter))
    self.alive = false
    return
  end
  self.filter = filter
  if self.rebootRequested then self:boot() end
end

-- A forced restart, as after a chunk reload or a server restart.
function Computer:restart()
  self:boot()
end

function Computer:off()
  self.alive = false
  self.queue = {}
  for k, v in pairs(sim.hosts) do
    if v == self.id then sim.hosts[k] = nil end
  end
end

function Computer:type(line)
  queue(self, table.pack("sim_line", line))
end

function cc.run(untilTime, stopWhen, every)
  local lastCheck = sim.time
  while sim.time < untilTime do
    local any = false
    for _, c in ipairs(sim.order) do
      if c.alive and #c.queue > 0 then
        any = true
        local ev = table.remove(c.queue, 1)
        c:deliver(ev)
      end
    end
    if not any then
      local best, bi
      for i, tm in ipairs(sim.timers) do
        if not best or tm.at < best.at then best, bi = tm, i end
      end
      if not best then return false end
      table.remove(sim.timers, bi)
      if best.at > sim.time then sim.time = best.at end
      if best.fn then
        best.fn()
      elseif best.comp.alive and best.boot == best.comp.boots then
        queue(best.comp, table.pack("timer", best.id))
      end
    end
    if sim.time - lastCheck >= (every or 5) then
      lastCheck = sim.time
      if stopWhen and stopWhen() then return true end
    end
  end
  return false
end

function cc.at(time, fn)
  -- A timer owned by no computer that runs host code at a given time.
  local host = { alive = true, boots = 1, queue = {}, id = -1 }
  sim.timers[#sim.timers + 1] = { at = time, comp = host, id = 0, boot = 1, fn = fn }
end

return cc
