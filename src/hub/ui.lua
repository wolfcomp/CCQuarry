-- Monitor rendering and touch hit-testing.

local plan = require("hub.plan")
local sites = require("hub.sites")
local registry = require("hub.registry")
local dims = require("common.dims")

local ui = {}

local S = {
  page = "overview",
  panel = "turtles",
  region = 1,
  tpage = 1,
  sel = nil,
  sector = nil,
  moving = false,
  confirm = nil,
  scaled = false,
}
local buttons = {}

local C = {}

local function setup(mon)
  local color = mon.isColor()
  local function c(name, fallback)
    if color then return colors[name] end
    return fallback
  end
  C.bg = colors.black
  C.fg = colors.white
  C.dim = c("gray", colors.white)
  C.head = c("cyan", colors.white)
  C.ok = c("lime", colors.white)
  C.warn = c("yellow", colors.white)
  C.bad = c("red", colors.white)
  C.button = c("blue", colors.black)
  C.buttonFg = colors.white
  C.notStarted = c("gray", colors.black)
  C.started = c("lightGray", colors.black)
  C.leased = c("yellow", colors.black)
  C.done = c("green", colors.black)
  C.failed = c("red", colors.black)
  C.selected = c("white", colors.white)
  C.picked = c("magenta", colors.white)
  C.color = color
end

-- The largest text scale that still fits the site page wins.
local function pickScale(mon)
  if S.scaled then return end
  for _, sc in ipairs({ 2, 1.5, 1, 0.5 }) do
    mon.setTextScale(sc)
    local w, h = mon.getSize()
    if w >= 50 and h >= 16 then break end
  end
  S.scaled = true
end

local mon, W, Hh

local function at(x, y, text, fg, bg)
  if y < 1 or y > Hh then return end
  mon.setCursorPos(x, y)
  mon.setTextColor(fg or C.fg)
  mon.setBackgroundColor(bg or C.bg)
  mon.write(text)
end

local function fit(text, n)
  text = tostring(text)
  if #text > n then return text:sub(1, n) end
  return text .. (" "):rep(n - #text)
end

local function line(y, char)
  at(1, y, (char or "-"):rep(W), C.dim)
end

local function button(x, y, label, action)
  local text = "[" .. label .. "]"
  if C.color then
    at(x, y, " " .. label .. " ", C.buttonFg, C.button)
  else
    at(x, y, text, C.fg)
  end
  buttons[#buttons + 1] = { x1 = x, x2 = x + #text - 1, y1 = y, y2 = y, action = action }
  return x + #text + 1
end

local function region(x1, y1, x2, y2, action)
  buttons[#buttons + 1] = { x1 = x1, x2 = x2, y1 = y1, y2 = y2, action = action }
end

local function pct(f) return ("%.1f%%"):format((f or 0) * 100) end

local function stateColor(state)
  if state == "LIVE" then return C.ok end
  if state == "SUSPENDED" then return C.warn end
  return C.dim
end

local function codeLine(H)
  local cv = H.cv and H.cv:sub(1, 7) or "unknown"
  local behind = 0
  if H.cv then
    for _, t in pairs(H.reg.turtles) do
      if t.cv ~= H.cv then behind = behind + 1 end
    end
    for _, a in pairs(H.sites.anchors) do
      if a.cv ~= H.cv then behind = behind + 1 end
    end
  end
  if behind > 0 then return ("Code %s (%d behind)"):format(cv, behind) end
  return "Code " .. cv
end

local function quarryEta(H)
  local worst
  for _, s in ipairs(H.plan.sites) do
    local r = H.rates[s.name]
    if r and r.eta and not s.finished and (not worst or r.eta > worst) then worst = r.eta end
  end
  return worst
end

local function selectedTurtleRow(H, y)
  local t = S.sel and H.reg.turtles[S.sel]
  if not t then
    S.sel = nil
    return false
  end
  at(1, y, fit(("Turtle %d %s:"):format(t.id, t.label or ""), 16), C.head)
  local x = 17
  if S.moving then
    for _, s in ipairs(H.plan.sites) do
      if s.name ~= t.site then
        x = button(x, y, s.name, function()
          H.ui.message = select(2, H.actions.move(t.id, s.name))
          S.moving = false
        end)
      end
    end
    button(x, y, "x", function() S.moving = false end)
    return true
  end
  x = button(x, y, "PAUSE", function() H.ui.message = select(2, H.actions.pause(t.id)) end)
  x = button(x, y, "RESUME", function() H.ui.message = select(2, H.actions.resume(t.id)) end)
  x = button(x, y, "RECALL", function() H.ui.message = select(2, H.actions.recall(t.id)) end)
  x = button(x, y, "MOVE", function() S.moving = true end)
  x = button(x, y, "REBOOT", function() H.ui.message = select(2, H.actions.reboot(t.id)) end)
  x = button(x, y, "RELEASE", function() H.ui.message = select(2, H.actions.release(t.id)) end)
  button(x, y, "x", function() S.sel = nil end)
  return true
end

-- Overview -------------------------------------------------------------------------------------

local function drawOverview(H)
  local counts = registry.counts(H.reg)
  local running = H.plan.paused and "Paused" or (H.plan.finished and "Finished" or "Running")
  at(1, 1, fit(("CCQuarry: %s   %s   %s   ETA %s"):format(H.plan.name, running, pct(plan.quarryProgress(H.plan)),
    sites.formatMinutes(quarryEta(H))), W), C.head)
  local code = codeLine(H)
  at(W - #code + 1, 1, code, C.dim)
  at(1, 2, fit(("%d sites   %d turtles (%d ok, %d fault, %d pickup, %d stale, %d lost)"):format(#H.plan.sites,
    counts.total, counts.ok, counts.fault, counts.pickup, counts.stale, counts.lost), W))
  if #H.alerts > 0 then
    at(1, 3, fit("ALERT: " .. table.concat(H.alerts, ", "), W), C.bad)
  else
    at(1, 3, fit("ALERT: none", W), C.dim)
  end
  line(4)
  at(1, 5, fit("Site", 14) .. fit("Dimension", 14) .. fit("State", 11) .. fit("Turtles", 9) .. fit("Done", 8) .. "ETA", C.head)
  local y = 6
  local bottom = Hh - 3
  for _, s in ipairs(H.plan.sites) do
    if y > bottom then break end
    local st = sites.get(H.sites, s.name).state
    local r = H.rates[s.name] or {}
    local state = s.finished and "DONE" or (s.paused and "PAUSED" or st)
    at(1, y, fit(s.name, 14) .. fit(dims.shortName(s.dim), 14))
    at(29, y, fit(state, 11), stateColor(st))
    at(40, y, fit(#registry.list(H.reg, s.name), 9) .. fit(pct(plan.siteProgress(s)), 8) .. sites.formatMinutes(r.eta))
    local name = s.name
    region(1, y, W, y, function()
      S.page = name
      S.region = 1
      S.tpage = 1
      S.sector = nil
    end)
    y = y + 1
  end
  line(Hh - 2)
  local hint = H.hints[1]
  if H.ui.message then
    at(1, Hh - 1, fit(H.ui.message, W), C.warn)
  elseif hint then
    local text = ("Hint: move 1 turtle %s -> %s (%s -> %s)"):format(hint.from, hint.to,
      sites.formatMinutes(hint.before), sites.formatMinutes(hint.after))
    at(1, Hh - 1, fit(text, W - 5), C.warn)
    button(W - 4, Hh - 1, "OK", function()
      local pick
      for _, t in ipairs(registry.list(H.reg, hint.from)) do
        if t.state == "IDLE" or t.state == "PARK" then pick = t break end
      end
      pick = pick or registry.list(H.reg, hint.from)[1]
      if pick then H.ui.message = select(2, H.actions.move(pick.id, hint.to)) end
    end)
  else
    at(1, Hh - 1, fit("Hint: none", W), C.dim)
  end
  if not selectedTurtleRow(H, Hh) then
    local x = button(1, Hh, "PAUSE ALL", function() H.ui.message = select(2, H.actions.pause(nil)) end)
    x = button(x, Hh, "RESUME", function() H.ui.message = select(2, H.actions.resume(nil)) end)
    button(x, Hh, "RECALL ALL", function() H.ui.message = select(2, H.actions.recall(nil)) end)
    local tip = "touch a site row"
    if W - #tip > x + 12 then at(W - #tip + 1, Hh, tip, C.dim) end
  end
end

-- Site page ------------------------------------------------------------------------------------

local SEVERITY = { done = 0, notStarted = 1, started = 2, leased = 3, failed = 4 }

local function sectorClass(region, s)
  if s.f or (s.sk or 0) > 0 then return "failed" end
  if plan.sectorDone(region, s) then return "done" end
  if s.h then return "leased" end
  if s.d > 0 or s.c > 0 then return "started" end
  return "notStarted"
end

local CLASS_CHAR = { done = ".", notStarted = "#", started = ":", leased = "+", failed = "!" }

local function turtleMarks(H, site, region)
  local marks = {}
  for _, t in pairs(H.reg.turtles) do
    if t.site == site.name and t.unit then
      local us, ur, sec = plan.findUnit(H.plan, t.unit)
      if us == site and ur == region then
        local label = tostring(t.id)
        marks[sec.i] = label:sub(-1)
      end
    end
  end
  return marks
end

-- The pose shows where the turtle is now. A turtle on a lane is above no sector, so its held
-- unit shows where it goes. Returns the region index and the sector index.
local function turtleSector(H, site, t)
  local p = t.pose
  if p and p.x and (not p.dim or p.dim == site.dim) then
    for ri, r in ipairs(site.regions) do
      if p.x >= r.min.x and p.x <= r.max.x and p.z >= r.min.z and p.z <= r.max.z and p.y <= r.max.y then
        for _, s in ipairs(r.sectors) do
          if p.x >= s.x1 and p.x <= s.x2 and p.z >= s.z1 and p.z <= s.z2 then return ri, s.i end
        end
      end
    end
  end
  if t.unit then
    local us, ur, sec = plan.findUnit(H.plan, t.unit)
    if us == site then
      for ri, r in ipairs(site.regions) do
        if r == ur then return ri, sec.i end
      end
    end
  end
  return nil
end

local function drawMap(H, site, x0, y0, mw, mh)
  local reg = site.regions[S.region]
  if not reg then
    at(x0, y0, "No regions", C.dim)
    return
  end
  at(x0, y0, fit(("Map: region %s (%d/%d)"):format(reg.name, S.region, #site.regions), mw), C.head)
  y0 = y0 + 1
  mh = mh - 1
  local k = math.max(1, math.ceil(math.max(reg.cols / mw, reg.rows / mh)))
  local marks = turtleMarks(H, site, reg)
  local sel = S.sel and H.reg.turtles[S.sel]
  local selRegion, selSector
  if sel and sel.site == site.name then selRegion, selSector = turtleSector(H, site, sel) end
  local selX, selY
  if selRegion == S.region then
    selX = math.floor((selSector % reg.cols) / k)
    selY = math.floor(math.floor(selSector / reg.cols) / k)
  end
  local pickX, pickY
  if S.sector and S.sector.region == reg.name then
    pickX = math.floor((S.sector.i % reg.cols) / k)
    pickY = math.floor(math.floor(S.sector.i / reg.cols) / k)
  end
  for my = 0, math.min(mh, math.ceil(reg.rows / k)) - 1 do
    for mx = 0, math.min(mw, math.ceil(reg.cols / k)) - 1 do
      local worst, worstSector, mark
      for r = my * k, math.min(reg.rows, (my + 1) * k) - 1 do
        for c = mx * k, math.min(reg.cols, (mx + 1) * k) - 1 do
          local s = plan.sector(reg, r * reg.cols + c)
          local cls = sectorClass(reg, s)
          if not worst or SEVERITY[cls] > SEVERITY[worst] then worst, worstSector = cls, s end
          mark = mark or marks[s.i]
        end
      end
      local ch = mark or CLASS_CHAR[worst]
      local fg = C.color and colors.black or C.fg
      local bg = C.color and C[worst] or C.bg
      if mark then fg = C.color and colors.white or C.fg end
      local isPicked = mx == pickX and my == pickY
      if mx == selX and my == selY then
        ch = tostring(sel.id):sub(-1)
        fg, bg = colors.black, C.selected
      elseif isPicked then
        fg, bg = colors.black, C.picked
      end
      at(x0 + mx, y0 + my, ch, fg, bg)
      local picked = worstSector
      region(x0 + mx, y0 + my, x0 + mx, y0 + my, function()
        S.confirm = nil
        if isPicked then
          S.sector = nil
        else
          S.sector = { region = reg.name, i = picked.i }
        end
      end)
    end
  end
end

local function turtleFields(t)
  local fuel = "--"
  if t.fuel and t.fuelLimit and t.fuelLimit > 0 then fuel = ("%d%%"):format(math.floor(t.fuel * 100 / t.fuelLimit)) end
  local inv = t.freeSlots and ("%d/14"):format(14 - t.freeSlots) or "--"
  local state = t.state or "?"
  if state == "IDLE" and t.noWork then state = t.noWork end
  if t.liveness ~= "OK" then state = t.liveness end
  if t.fault then state = t.fault.code end
  return state, fuel, inv
end

local function turtleRow(t)
  local state, fuel, inv = turtleFields(t)
  return fit(t.id, 4) .. fit(t.label or "", 7) .. fit(state, 10) .. fit(fuel, 6) .. inv
end

local function turtleColor(t)
  if S.sel == t.id then return C.head end
  if t.fault or t.liveness == "LOST" then return C.bad end
  if t.liveness == "STALE" then return C.warn end
  return C.fg
end

-- The right panel of a site page shows either the turtles or the anchors of the site.
local function panelHeader(x0, y0, tw, title, other)
  at(x0, y0, fit(title, tw), C.head)
  button(x0 + tw - #other - 2, y0, other, function()
    S.panel = S.panel == "anchors" and "turtles" or "anchors"
    S.tpage = 1
  end)
end

local function drawTurtles(H, site, x0, y0, tw, th)
  panelHeader(x0, y0, tw, "Turtles", "anchors")
  button(x0 + tw - 16, y0, "list", function()
    S.panel = "list"
    S.tpage = 1
  end)
  at(x0, y0 + 1, fit(fit("ID", 4) .. fit("Label", 7) .. fit("State", 10) .. fit("Fuel", 6) .. "Inv", tw), C.dim)
  local list = registry.list(H.reg, site.name)
  local per = math.max(1, th - 2)
  local pages = math.max(1, math.ceil(#list / per))
  if S.tpage > pages then S.tpage = pages end
  for i = 1, per do
    local t = list[(S.tpage - 1) * per + i]
    if not t then break end
    at(x0, y0 + 1 + i, fit(turtleRow(t), tw), turtleColor(t))
    local id = t.id
    region(x0, y0 + 1 + i, x0 + tw - 1, y0 + 1 + i, function()
      S.sel = id
      S.moving = false
      local ri = turtleSector(H, site, t)
      if ri and ri ~= S.region then
        S.region = ri
        S.sector = nil
      end
    end)
  end
  return pages
end

local function sectorStatus(reg, s, id)
  if plan.sectorDone(reg, s) then return "DONE", C.ok end
  if s.f then return "FAILED", C.bad end
  if s.h == id then return "MINING", C.head end
  if s.h then return "LEASED", C.warn end
  if s.d > 0 or s.c > 0 then return "STARTED", C.fg end
  return "NEW", C.dim
end

local function drawTurtleList(H, site, x0, y0, tw, th)
  at(x0, y0, fit("Turtles of " .. site.name, tw - 6), C.head)
  button(x0 + tw - 5, y0, "map", function()
    S.panel = "turtles"
    S.tpage = 1
  end)
  local spare = tw - 50
  local showFuel, showInv, showLabel = spare >= 6, spare >= 12, spare >= 19
  local sectorW = math.min(24, 15 + spare - (showFuel and 6 or 0) - (showInv and 6 or 0) - (showLabel and 7 or 0))
  local function row(y, v, fg, statusFg)
    local x = x0
    local function cell(text, w, col)
      at(x, y, fit(text, w), col or fg)
      x = x + w
    end
    cell(v.id, 4)
    if showLabel then cell(v.label, 7) end
    cell(v.state, 10)
    if showFuel then cell(v.fuel, 6) end
    if showInv then cell(v.inv, 6) end
    cell(v.sector, sectorW)
    cell(v.bands, 8)
    cell(v.status, 8, statusFg)
    cell(v.done, 5)
  end
  row(y0 + 1, { id = "ID", label = "Label", state = "State", fuel = "Fuel", inv = "Inv", sector = "Sector",
    bands = "Bands", status = "Status", done = "Done" }, C.dim)
  local list = registry.list(H.reg, site.name)
  if #list == 0 then at(x0, y0 + 2, fit("No turtles at this site", tw), C.dim) end
  local per = math.max(1, th - 2)
  local pages = math.max(1, math.ceil(#list / per))
  if S.tpage > pages then S.tpage = pages end
  for i = 1, per do
    local t = list[(S.tpage - 1) * per + i]
    if not t then break end
    local state, fuel, inv = turtleFields(t)
    local v = { id = t.id, label = t.label or "", state = state, fuel = fuel, inv = inv,
      sector = "--", bands = "--", status = "--", done = "--" }
    local ri, si = turtleSector(H, site, t)
    local reg = ri and site.regions[ri]
    local s = reg and plan.sector(reg, si)
    local statusFg
    if s then
      v.sector = ("s%d %s"):format(s.i, reg.name)
      v.bands = ("%d/%d"):format(s.d, plan.bandCount(reg))
      v.status, statusFg = sectorStatus(reg, s, t.id)
      v.done = math.floor(plan.sectorProgress(reg, s) * 100) .. "%"
    end
    local y = y0 + 1 + i
    row(y, v, turtleColor(t), statusFg)
    local id = t.id
    region(x0, y, x0 + tw - 1, y, function()
      S.sel = id
      S.moving = false
      if s then
        S.region = ri
        S.sector = { region = reg.name, i = s.i }
      end
    end)
  end
  return pages
end

local function age(seconds)
  if not seconds then return "--" end
  seconds = math.max(0, math.floor(seconds))
  if seconds < 60 then return seconds .. "s" end
  if seconds < 3600 then return math.floor(seconds / 60) .. "m" end
  return math.floor(seconds / 3600) .. "h"
end

-- Positions are the ones each anchor sends in its GPS replies, so a typo shows up here.
local function drawAnchors(H, site, x0, y0, tw, th)
  panelHeader(x0, y0, tw, "Anchors", "turtles")
  at(x0, y0 + 1, fit(fit("ID", 5) .. fit("X", 8) .. fit("Y", 6) .. fit("Z", 8) .. "Seen", tw), C.dim)
  local list = sites.anchorsOf(H.sites, site.name)
  local now = os.epoch("utc") / 1000
  local per = math.max(1, th - 3)
  local pages = math.max(1, math.ceil(#list / per))
  if S.tpage > pages then S.tpage = pages end
  for i = 1, per do
    local a = list[(S.tpage - 1) * per + i]
    if not a then break end
    local p = a.pos or {}
    local seen = a.lastSeen and now - a.lastSeen
    local fg = C.fg
    if not seen or seen > 30 then
      fg = C.bad
    elseif H.cv and a.cv ~= H.cv then
      fg = C.warn
    end
    local text = fit(a.id, 5) .. fit(p.x or "?", 8) .. fit(p.y or "?", 6) .. fit(p.z or "?", 8) .. age(seen)
    at(x0, y0 + 1 + i, fit(text, tw), fg)
  end
  local summary, fg
  if #list < 4 then
    summary, fg = ("Need 4 or more anchors (%d)"):format(#list), C.bad
  else
    local lo, hi
    for _, a in ipairs(list) do
      local y = a.pos and a.pos.y
      if y then
        lo = math.min(lo or y, y)
        hi = math.max(hi or y, y)
      end
    end
    summary, fg = ("%d anchors, y %s..%s"):format(#list, tostring(lo), tostring(hi)), C.dim
  end
  at(x0, y0 + th - 1, fit(summary, tw), fg)
  return pages
end

local function sectorDetail(H, site)
  local reg = plan.region(site, S.sector.region)
  local s = reg and plan.sector(reg, S.sector.i)
  if not s then return nil end
  local nb = plan.bandCount(reg)
  if plan.sectorDone(reg, s) then
    return ("s%d: all %d bands DONE, %d skipped cells"):format(s.i, nb, s.sk or 0)
  end
  return ("s%d: band %d/%d %s cursor %d/%d holder %s skipped %d"):format(s.i, s.d, nb, plan.unitStatus(reg, s, s.d),
    s.c, plan.sectorArea(s), tostring(s.h or "-"), s.sk or 0)
end

local function drawSite(H)
  local site = plan.site(H.plan, S.page)
  if not site then
    S.page = "overview"
    return drawOverview(H)
  end
  local rec = sites.get(H.sites, site.name)
  local r = H.rates[site.name] or {}
  local state = rec.state
  local head = ("%s (%s)  %s   %s   ETA %s"):format(site.name, dims.shortName(site.dim), state,
    pct(plan.siteProgress(site)), sites.formatMinutes(r.eta))
  if state ~= "LIVE" and rec.lastHeard then
    head = head .. ("  unloaded %ds"):format(math.floor(os.epoch("utc") / 1000 - rec.lastHeard))
  end
  at(1, 1, fit(head, W - 10), state == "LIVE" and C.head or C.dim)
  button(W - 9, 1, "< back", function()
    S.page = "overview"
    S.sel = nil
    S.sector = nil
    S.confirm = nil
  end)
  line(2)
  local bodyTop, bodyBottom = 3, Hh - 3
  local pages
  if S.panel == "list" then
    pages = drawTurtleList(H, site, 1, bodyTop, W, bodyBottom - bodyTop + 1)
  else
    local split = math.floor(W / 2)
    for y = bodyTop, bodyBottom do at(split, y, "|", C.dim) end
    drawMap(H, site, 1, bodyTop, split - 2, bodyBottom - bodyTop + 1)
    local drawPanel = S.panel == "anchors" and drawAnchors or drawTurtles
    pages = drawPanel(H, site, split + 2, bodyTop, W - split - 1, bodyBottom - bodyTop + 1)
  end
  line(Hh - 2)
  local info, infoColor = H.ui.message, C.dim
  if not info and S.sector then info, infoColor = sectorDetail(H, site), C.fg end
  if not info then
    local overlap = plan.overlaps(site)[1]
    local lanes = plan.lanes(site)
    if overlap then
      info, infoColor = ("Regions %s and %s overlap: touch LAYOUT"):format(overlap[1].name, overlap[2].name), C.bad
    else
      info = lanes and ("Lanes y %d..%d, park %d, %d docks"):format(lanes.L0, lanes.L3, lanes.park, #site.docks)
        or "No regions yet"
    end
  end
  local reg = site.regions[S.region]
  local multi = #site.regions > 1
  local sel = S.panel == "list" and S.sel and H.reg.turtles[S.sel]
  if sel and sel.site == site.name then
    at(1, Hh - 1, fit(info, W - 19), infoColor)
    button(W - 18, Hh - 1, "RELOCATE", function() H.ui.message = select(2, H.actions.relocate(sel.id)) end)
    local ri, si = turtleSector(H, site, sel)
    if ri then
      local target = { region = site.regions[ri].name, i = si, id = sel.id }
      button(W - 7, Hh - 1, "RETEST", function()
        S.confirm = "retest"
        S.target = target
      end)
    end
  else
    local right = {}
    if multi then right[#right + 1] = { "LAYOUT", function() S.confirm = "layout" end } end
    local picked = reg and S.sector and S.sector.region == reg.name and plan.sector(reg, S.sector.i)
    if picked then
      right[#right + 1] = { "RETEST", function()
        S.confirm = "retest"
        S.target = { region = reg.name, i = picked.i }
      end }
    end
    if reg then right[#right + 1] = { "RECHECK", function() S.confirm = "recheck" end } end
    local x = W + 2
    for _, b in ipairs(right) do x = x - #b[1] - 3 end
    at(1, Hh - 1, fit(info, #right > 0 and x - 2 or W), infoColor)
    for _, b in ipairs(right) do x = button(x, Hh - 1, b[1], b[2]) end
  end
  if S.confirm and reg then
    -- These actions reset work and take leases from turtles, so one stray touch must not start them.
    local prompt, act
    if S.confirm == "layout" then
      prompt = "Cut region overlaps?"
      act = function()
        S.region = 1
        S.sector = nil
        return H.actions.layout(site.name)
      end
    elseif S.confirm == "retest" then
      local target = S.target
      prompt = ("Retest %s s%d, all bands?"):format(target.region, target.i)
      act = function() return H.actions.recheckSector(site.name, target.region, target.i, target.id) end
    else
      prompt = ("Recheck %s, all bands?"):format(reg.name)
      act = function() return H.actions.recheck(site.name, reg.name) end
    end
    local x = 1
    local pw = math.min(math.max(24, #prompt), W - 10)
    at(x, Hh, fit(prompt, pw), C.warn)
    x = button(x + pw + 1, Hh, "YES", function()
      H.ui.message = select(2, act())
      S.confirm = nil
    end)
    button(x, Hh, "x", function() S.confirm = nil end)
  elseif not selectedTurtleRow(H, Hh) then
    local name = site.name
    local x = button(1, Hh, "PAUSE SITE", function() H.ui.message = select(2, H.actions.pause(name)) end)
    x = button(x, Hh, "RESUME", function() H.ui.message = select(2, H.actions.resume(name)) end)
    x = button(x, Hh, "RECALL SITE", function() H.ui.message = select(2, H.actions.recall(name)) end)
    x = button(x, Hh, "<", function()
      S.region = (S.region - 2) % math.max(1, #site.regions) + 1
      S.sector = nil
      S.confirm = nil
    end)
    x = button(x, Hh, ">", function()
      S.region = S.region % math.max(1, #site.regions) + 1
      S.sector = nil
      S.confirm = nil
    end)
    x = button(x, Hh, "pg-", function() S.tpage = math.max(1, S.tpage - 1) end)
    button(x, Hh, "pg+", function() S.tpage = math.min(pages, S.tpage + 1) end)
  end
end

function ui.draw(H)
  mon = H.monitor
  H.ui = H.ui or {}
  setup(mon)
  pickScale(mon)
  W, Hh = mon.getSize()
  buttons = {}
  mon.setBackgroundColor(C.bg)
  mon.clear()
  if S.page == "overview" then drawOverview(H) else drawSite(H) end
end

function ui.touch(H, x, y)
  H.ui = H.ui or {}
  H.ui.message = nil
  for i = #buttons, 1, -1 do
    local b = buttons[i]
    if x >= b.x1 and x <= b.x2 and y >= b.y1 and y <= b.y2 then
      b.action()
      return
    end
  end
  S.sector = nil
end

return ui
