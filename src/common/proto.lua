-- Protocol: envelope, validation, reply cache and retry bookkeeping. No CC APIs, so tests run
-- on desktop Lua; the callers own the actual rednet calls.

local proto = {}

proto.VERSION = 3
proto.PROTOCOL = "ccquarry"
proto.VIEW = "ccquarry.view"
proto.RETRY_INTERVAL = 2
proto.RETRY_COUNT = 5

-- An old remote must always be able to learn the new commit, so these messages are accepted
-- from any protocol version (12.4 compatibility rule).
proto.COMPAT = {
  HELLO = true,
  WELCOME = true,
  ACK = true,
  NO_WORK = true,
  ANCHOR_HELLO = true,
  CMD = true,
  CV_QUERY = true,
}

-- Payload fields must never use these names.
proto.ENVELOPE = { v = true, q = true, t = true, seq = true, key = true, ts = true, cv = true, re = true }

function proto.now()
  if os.epoch then return os.epoch("utc") end
  return math.floor(os.time() * 1000)
end

function proto.isCommit(ref)
  return type(ref) == "string" and #ref == 40 and ref:match("^%x+$") ~= nil
end

-- A ref that arrives over rednet ends up in a URL, so nothing may change the URL's shape.
function proto.safeRef(ref)
  return type(ref) == "string" and ref:match("^[%w%._%-/]+$") ~= nil and not ref:find("%.%.")
end

local Context = {}
Context.__index = Context

-- seq starts at the clock so a rebooted sender never reuses a seq the hub has cached.
function proto.context(opts)
  return setmetatable({
    q = opts.q,
    key = opts.key,
    cv = opts.cv,
    v = opts.v or proto.VERSION,
    seq = opts.seqStart or proto.now(),
  }, Context)
end

function Context:nextSeq()
  self.seq = self.seq + 1
  return self.seq
end

function Context:msg(t, payload)
  local m = {}
  for k, val in pairs(payload or {}) do
    if proto.ENVELOPE[k] then error("payload field '" .. k .. "' clashes with the envelope", 2) end
    m[k] = val
  end
  m.v = self.v
  m.q = self.q
  m.t = t
  m.seq = self:nextSeq()
  m.key = self.key
  m.ts = proto.now()
  m.cv = self.cv
  return m
end

function Context:reply(req, t, payload)
  local m = self:msg(t, payload)
  m.re = req.seq
  return m
end

-- Returns ok, and "compat" when the message is only accepted under the compatibility rule.
function proto.check(msg, q, key)
  if type(msg) ~= "table" then return false, "not_table" end
  if msg.q ~= q then return false, "quarry" end
  if msg.key ~= key then return false, "key" end
  if type(msg.t) ~= "string" or type(msg.seq) ~= "number" then return false, "malformed" end
  if msg.v ~= proto.VERSION then
    if proto.COMPAT[msg.t] and (msg.t ~= "CMD" or msg.cmd == "update") then return true, "compat" end
    return false, "version"
  end
  return true
end

function proto.allowed(id, whitelist)
  if not whitelist then return true end
  for _, w in ipairs(whitelist) do
    if w == id then return true end
  end
  return false
end

-- Reply cache: a resent request gets the reply it got the first time, so a lost reply never
-- causes a second ASSIGN.
local Dedup = {}
Dedup.__index = Dedup

function proto.dedup(perSender)
  return setmetatable({ perSender = perSender or 8, senders = {} }, Dedup)
end

function Dedup:get(sender, seq)
  local s = self.senders[sender]
  if not s then return nil end
  for _, e in ipairs(s) do
    if e.seq == seq then return e.reply end
  end
  return nil
end

function Dedup:put(sender, seq, reply)
  local s = self.senders[sender]
  if not s then
    s = {}
    self.senders[sender] = s
  end
  table.insert(s, 1, { seq = seq, reply = reply })
  while #s > self.perSender do table.remove(s) end
end

function Dedup:forget(sender)
  self.senders[sender] = nil
end

-- Messages that wait for a reply and are resent with the same seq until one arrives.
local Pending = {}
Pending.__index = Pending

function proto.pending(interval, tries)
  return setmetatable({
    interval = interval or proto.RETRY_INTERVAL,
    tries = tries or proto.RETRY_COUNT,
    items = {},
  }, Pending)
end

function Pending:add(to, msg, now, onGiveUp)
  self.items[msg.seq] = { to = to, msg = msg, sent = 1, nextAt = now + self.interval, onGiveUp = onGiveUp }
end

function Pending:resolve(re)
  local e = self.items[re]
  self.items[re] = nil
  return e
end

-- Returns the entries to resend now; entries out of tries are dropped and reported.
function Pending:due(now)
  local resend, gaveUp = {}, {}
  for seq, e in pairs(self.items) do
    if now >= e.nextAt then
      if e.sent >= self.tries then
        self.items[seq] = nil
        gaveUp[#gaveUp + 1] = e
      else
        e.sent = e.sent + 1
        e.nextAt = now + self.interval
        resend[#resend + 1] = e
      end
    end
  end
  for _, e in ipairs(gaveUp) do
    if e.onGiveUp then e.onGiveUp(e) end
  end
  return resend, gaveUp
end

function Pending:count()
  local n = 0
  for _ in pairs(self.items) do n = n + 1 end
  return n
end

function Pending:dropTo(to)
  for seq, e in pairs(self.items) do
    if e.to == to then self.items[seq] = nil end
  end
end

return proto
