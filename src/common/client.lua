-- Client side of the protocol for turtles, anchors and viewers: hub discovery, requests with
-- retry, the receive loop, the updater and catch-up to the hub's commit.

local proto = require("common.proto")
local log = require("common.log")

local client = {}

local VERSION_SETTING = "ccquarry.version"
local UPDATER_PATH = "/ccquarry/update.lua"

local Client = {}
Client.__index = Client

-- handlers: unsolicited message types (CMD, REVOKE, YIELD, SNAPSHOT) -> function(c, msg, id)
function client.new(opts)
  local c = setmetatable({
    name = opts.name,
    key = opts.key,
    role = opts.role,
    handlers = opts.handlers or {},
    protocols = opts.protocols or { [proto.PROTOCOL] = true },
    hubId = nil,
    replies = {},
    triedCommits = {},
    onContact = opts.onContact,
    onCatchUp = opts.onCatchUp,
  }, Client)
  c.ctx = proto.context({ q = opts.name, key = opts.key, cv = settings.get(VERSION_SETTING) })
  return c
end

function client.version()
  return settings.get(VERSION_SETTING)
end

function Client:open()
  local modem = peripheral.find("modem", function(_, m) return m.isWireless() end)
  if not modem then return nil, "no ender modem" end
  self.modem = modem
  self.side = peripheral.getName(modem)
  if not rednet.isOpen(self.side) then rednet.open(self.side) end
  return modem
end

function Client:discover()
  local id = rednet.lookup(proto.PROTOCOL, "hub:" .. self.name)
  if id then self.hubId = id end
  return id
end

function Client:send(t, payload)
  if not self.hubId and not self:discover() then return nil end
  local msg = self.ctx:msg(t, payload)
  rednet.send(self.hubId, msg, proto.PROTOCOL)
  return msg
end

function Client:sendTo(id, msg, protocol)
  rednet.send(id, msg, protocol or proto.PROTOCOL)
end

function Client:ack(req)
  rednet.send(req._from or self.hubId, self.ctx:reply(req, "ACK", {}), proto.PROTOCOL)
end

-- Resends with the same seq so the hub's reply cache answers duplicates with the first reply.
function Client:request(t, payload, opts)
  opts = opts or {}
  if not self.hubId and not self:discover() then return nil, "no_hub" end
  local msg = self.ctx:msg(t, payload)
  local tries = opts.tries or proto.RETRY_COUNT
  for _ = 1, tries do
    rednet.send(self.hubId, msg, proto.PROTOCOL)
    local timer = os.startTimer(opts.interval or proto.RETRY_INTERVAL)
    while true do
      local reply = self.replies[msg.seq]
      if reply then
        self.replies[msg.seq] = nil
        os.cancelTimer(timer)
        return reply
      end
      local ev, a = os.pullEvent()
      if ev == "timer" and a == timer then break end
    end
  end
  self.connected = false
  return nil, "timeout"
end

function Client:runUpdate(ref)
  local fn, err = loadfile(UPDATER_PATH, nil, _ENV)
  if not fn then return nil, err end
  local ok, res
  if ref then ok, res = pcall(fn, "--ref", ref) else ok, res = pcall(fn) end
  if not ok then return nil, res end
  if res == nil then return nil, "updater failed" end
  self.ctx.cv = settings.get(VERSION_SETTING)
  return res
end

-- A commit that cannot be installed is tried once per run, so it never causes an update loop.
function Client:checkCatchUp(cv)
  if not proto.isCommit(cv) then return end
  if cv == settings.get(VERSION_SETTING) or self.triedCommits[cv] then return end
  self.triedCommits[cv] = true
  if self.onCatchUp then self.onCatchUp(cv) end
end

function Client:markTried(ref)
  if ref then self.triedCommits[ref] = true end
end

function Client:handle(id, msg, protocol)
  local ok = proto.check(msg, self.name, self.key)
  if not ok then return end
  msg._from = id
  if protocol == proto.PROTOCOL then
    self.hubId = id
    self.connected = true
    if self.onContact then self.onContact(msg) end
  end
  if msg.re then
    self.replies[msg.re] = msg
    os.queueEvent("ccquarry_reply", msg.re)
  else
    local h = self.handlers[msg.t]
    if h then
      local okCall, err = pcall(h, self, msg, id)
      if not okCall then log.error("handler %s: %s", msg.t, tostring(err)) end
    end
  end
  self:checkCatchUp(msg.cv)
end

function Client:receiveLoop()
  while true do
    local id, msg, protocol = rednet.receive()
    if self.protocols[protocol] then self:handle(id, msg, protocol) end
  end
end

return client
