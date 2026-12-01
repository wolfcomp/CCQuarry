-- The monitor UI against a recording monitor, with the few CC globals it needs stubbed.
colors = colors or setmetatable({}, { __index = function(_, k) return k end })
os.epoch = os.epoch or function() return 1700000000000 end

local ui = require("hub.ui")
local plan = require("hub.plan")
local sites = require("hub.sites")
local registry = require("hub.registry")
local dims = require("common.dims")

local function monitor()
  local m = { writes = {}, x = 1, y = 1 }
  function m.setTextScale() end
  function m.getSize() return 79, 26 end
  function m.setCursorPos(x, y) m.x, m.y = x, y end
  function m.write(text)
    m.writes[#m.writes + 1] = { x = m.x, y = m.y, text = text, bg = m.bg }
    m.x = m.x + #text
  end
  function m.setTextColor() end
  function m.setBackgroundColor(c) m.bg = c end
  function m.clear() m.writes = {} end
  function m.isColor() return true end
  function m.find(needle)
    for _, w in ipairs(m.writes) do
      local i = w.text:find(needle, 1, true)
      if i then return w.x + i - 1, w.y end
    end
    return nil
  end
  return m
end

local function hub()
  local p = plan.new("main", { x = 8, z = 8 })
  plan.addSite(p, "ow", "minecraft:overworld")
  plan.addRegion(p, "ow", { x = 0, y = 0, z = 0 }, { x = 15, y = 5, z = 15 }, "pit", 1, dims.merge(nil))
  local st = sites.new()
  local now = os.epoch("utc") / 1000
  for i, pos in ipairs({ { -5, 40, -5 }, { 20, 71, -5 }, { -5, 72, 20 }, { 20, 43, 20 } }) do
    sites.anchorHello(st, 9 + i, plan.site(p, "ow"), { pos = { x = pos[1], y = pos[2], z = pos[3] } }, now)
  end
  local reg = registry.new()
  local t = registry.hello(reg, 20, { label = "t-20", state = "MINE", fuel = 900, fuelLimit = 20000, freeSlots = 10 }, now)
  t.site = "ow"
  return {
    plan = p,
    sites = st,
    reg = reg,
    rates = {},
    hints = {},
    alerts = {},
    actions = {},
    monitor = monitor(),
  }
end

return function(t)
  local H = hub()
  local mon = H.monitor

  t.test("the overview lists the site and opens its page", function()
    ui.draw(H)
    local _, y = mon.find("overworld")
    t.ok(y, "site row drawn")
    ui.touch(H, 1, y)
    ui.draw(H)
    t.ok(mon.find("Turtles"), "turtle panel on the site page")
    t.ok(mon.find("t-20"), "turtle row")
  end)

  t.test("the anchors panel shows each anchor position", function()
    local x, y = mon.find(" anchors ")
    t.ok(x, "anchors button")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("Anchors"), "anchor panel header")
    for _, needle in ipairs({ "10   -5      40    -5", "11   20      71    -5", "12   -5      72    20", "13   20      43    20" }) do
      t.ok(mon.find(needle), "row " .. needle)
    end
    t.ok(mon.find("4 anchors, y 40..72"), "height range summary")
    t.no(mon.find("t-20"), "turtle rows are hidden")
  end)

  t.test("the turtles button switches back", function()
    local x, y = mon.find(" turtles ")
    t.ok(x, "turtles button")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("t-20"), "turtle rows again")
  end)

  t.test("a site with too few anchors says so", function()
    H.sites.anchors[13] = nil
    local x, y = mon.find(" anchors ")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("Need 4 or more anchors (3)"), "warning")
  end)

  t.test("recheck asks before it resets the region", function()
    local calls = {}
    H.actions.recheck = function(site, region)
      calls[#calls + 1] = site .. "/" .. region
      return true, "recheck started"
    end
    local x, y = mon.find(" RECHECK ")
    t.ok(x, "recheck button")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(#calls, 0, "no recheck before the confirm")
    t.ok(mon.find("Recheck pit, all bands?"), "confirm row")
    x, y = mon.find(" YES ")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(calls[1], "ow/pit")
    t.ok(mon.find("recheck started"), "result message")
    t.no(mon.find(" YES "), "confirm row closed")
  end)

  t.test("layout warns about an overlap and asks before it cuts", function()
    local calls = {}
    H.actions.layout = function(site)
      calls[#calls + 1] = site
      return true, "layout done"
    end
    t.no(mon.find(" LAYOUT "), "no layout button with one region")
    plan.addRegion(H.plan, "ow", { x = 8, y = 0, z = 0 }, { x = 23, y = 5, z = 15 }, "east", 1, dims.merge(nil))
    ui.touch(H, 1, 2)
    ui.draw(H)
    t.ok(mon.find("Regions pit and east overlap: touch LAYOUT"), "overlap warning")
    local x, y
    for _, w in ipairs(mon.writes) do
      if w.text == " LAYOUT " then x, y = w.x, w.y end
    end
    t.ok(x, "layout button")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(#calls, 0, "no layout before the confirm")
    t.ok(mon.find("Cut region overlaps?"), "confirm row")
    x, y = mon.find(" YES ")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(calls[1], "ow")
    t.ok(mon.find("layout done"), "result message")
  end)

  t.test("a touched turtle is highlighted on the map", function()
    local function at(x, y)
      for i = #mon.writes, 1, -1 do
        local w = mon.writes[i]
        if w.y == y and x >= w.x and x < w.x + #w.text then return w.text:sub(x - w.x + 1, x - w.x + 1) end
      end
    end
    local x, y = mon.find(" turtles ")
    if x then
      ui.touch(H, x, y)
      ui.draw(H)
    end
    local t20 = H.reg.turtles[20]
    -- Inside sector s1 of pit: column 1, row 0 of the map, which starts at x 1, y 4.
    t20.pose = { x = 9, y = 2, z = 1 }
    x, y = mon.find("t-20")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("Map: region pit"), "map shows pit")
    t.eq(at(2, 4), "0", "the cell of s1 shows the turtle")
    t.eq(at(1, 4), "#", "other cells keep their class")
    -- On a lane above the region the held unit shows where it goes.
    t20.pose = { x = 9, y = 40, z = 1 }
    t20.unit = "ow/pit/s2/b0"
    ui.draw(H)
    t.eq(at(1, 5), "0", "the cell of the held unit s2")
    t.eq(at(2, 4), "#", "no highlight where it is not")
    -- A turtle in another region switches the map to that region.
    t20.unit = nil
    t20.pose = { x = 20, y = 2, z = 1 }
    ui.touch(H, 1, 2)
    x, y = mon.find("t-20")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("Map: region east"), "map switched to east")
    t.eq(at(2, 4), "0", "the cell of east s1")
  end)

  t.test("the turtle list shows the sector of each turtle and how much of it is done", function()
    local s = plan.sector(plan.region(plan.site(H.plan, "ow"), "east"), 1)
    s.d, s.h = 1, 20
    local x, y = mon.find(" list ")
    t.ok(x, "list button")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("Turtles of ow"), "list header")
    t.no(mon.find("Map: region"), "the map is hidden")
    t.ok(mon.find("s1 east"), "sector column")
    t.ok(mon.find("1/2"), "bands done")
    t.ok(mon.find("MINING"), "sector status")
    t.ok(mon.find("50%"), "sector completion")
    x, y = mon.find("t-20")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("s1: band 1/2 LEASED"), "the touched row shows its sector on the info line")
    x, y = mon.find(" map ")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("Map: region"), "back on the map")
  end)

  t.test("the turtle list relocates the selected turtle and retests its sector", function()
    local relocated, rechecked = {}, {}
    H.actions.relocate = function(id)
      relocated[#relocated + 1] = id
      return true, "relocate sent"
    end
    H.actions.recheckSector = function(site, region, i, id)
      rechecked[#rechecked + 1] = ("%s/%s/s%d/%d"):format(site, region, i, id)
      return true, "sector recheck started"
    end
    t.no(mon.find(" RELOCATE "), "no relocate on the map")
    local x, y = mon.find(" list ")
    ui.touch(H, x, y)
    ui.draw(H)
    x, y = mon.find(" RELOCATE ")
    t.ok(x, "relocate button for the selected turtle")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(relocated[1], 20)
    t.ok(mon.find("relocate sent"), "result message")
    x, y = mon.find(" RETEST ")
    t.ok(x, "retest button")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(#rechecked, 0, "no retest before the confirm")
    t.ok(mon.find("Retest east s1, all bands?"), "confirm row")
    x, y = mon.find(" YES ")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(rechecked[1], "ow/east/s1/20")
    t.ok(mon.find("sector recheck started"), "result message")
  end)

  t.test("a touched sector is highlighted on the map and can be retested", function()
    local function bgAt(x, y)
      for i = #mon.writes, 1, -1 do
        local w = mon.writes[i]
        if w.y == y and x >= w.x and x < w.x + #w.text then return w.bg end
      end
    end
    local rechecked = {}
    H.actions.recheckSector = function(site, region, i, id)
      rechecked[#rechecked + 1] = ("%s/%s/s%d/%s"):format(site, region, i, tostring(id))
      return true, "sector recheck started"
    end
    local x, y = mon.find(" < back ")
    ui.touch(H, x, y)
    ui.draw(H)
    _, y = mon.find("overworld")
    ui.touch(H, 1, y)
    ui.draw(H)
    x, y = mon.find(" map ")
    ui.touch(H, x, y)
    ui.draw(H)
    t.ok(mon.find("Map: region pit"), "map shows pit")
    t.no(mon.find(" RETEST "), "no retest without a sector")
    -- Sector s3 of pit: column 1, row 1 of the map, which starts at x 1, y 4.
    ui.touch(H, 2, 5)
    ui.draw(H)
    t.eq(bgAt(2, 5), "magenta", "the touched cell is highlighted")
    t.eq(bgAt(1, 5), "gray", "other cells keep their class colour")
    t.ok(mon.find("s3: band 0/2"), "sector detail on the info line")
    t.ok(mon.find(" LAYOUT "), "layout button stays")
    t.ok(mon.find(" RECHECK "), "region recheck button stays")
    x, y = mon.find(" RETEST ")
    t.ok(x, "retest button for the touched sector")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(#rechecked, 0, "no retest before the confirm")
    t.ok(mon.find("Retest pit s3, all bands?"), "confirm row")
    x, y = mon.find(" YES ")
    ui.touch(H, x, y)
    ui.draw(H)
    t.eq(rechecked[1], "ow/pit/s3/nil", "any turtle may take the sector")
    t.ok(mon.find("sector recheck started"), "result message")
    t.eq(bgAt(2, 5), "magenta", "the sector stays highlighted")
    ui.touch(H, 2, 5)
    ui.draw(H)
    t.eq(bgAt(2, 5), "gray", "a second touch clears the highlight")
    t.no(mon.find(" RETEST "), "no retest after the clear")
  end)
end
