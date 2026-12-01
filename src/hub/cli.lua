-- Terminal commands of the hub. Commands can be typed with or without the "quarry" prefix.

local plan = require("hub.plan")
local sites = require("hub.sites")
local registry = require("hub.registry")
local dims = require("common.dims")
local log = require("common.log")

local cli = {}

local function say(color, text)
  if term.isColour() then term.setTextColor(color) end
  print(text)
  term.setTextColor(colors.white)
end

local function ok(text) say(colors.lime, text) end
local function fail(text) say(colors.red, text) end

local function report(success, text)
  if success then ok(text) else fail(text) end
end

local function num(v) return tonumber(v) end

local function pct(f) return ("%.1f%%"):format((f or 0) * 100) end

local function chunkReport(H, site)
  local list = plan.chunkList(site, H.anchorPoints(site.name))
  return list, #list
end

local commands = {}
local usage = {}

usage.new = "new <name> [--force]"
function commands.new(H, args)
  local name = args[1]
  if not plan.validName(name) then return fail("Usage: quarry " .. usage.new) end
  local hasWork = #H.plan.sites > 0
  if hasWork and args[2] ~= "--force" then
    return fail("A plan with " .. #H.plan.sites .. " site(s) exists. Add --force to replace it.")
  end
  local playerOres = H.plan.playerOres
  H.plan = plan.new(name, H.cfg.sector)
  H.plan.playerOres = playerOres
  H.sites = sites.new()
  H.reg = registry.new()
  H.rehost(name)
  H.planChanged()
  ok("New empty quarry plan '" .. name .. "'. Remotes must use this quarry name.")
end

usage.site = "site add <site> <dim> [travelBase] [chunkBudget] | site budget <site> <chunks>"
function commands.site(H, args)
  if args[1] == "budget" then
    local site, err = plan.setChunkBudget(H.plan, args[2], args[3])
    if not site then return fail(err .. ". Usage: quarry site budget <site> <chunks>") end
    H.planChanged()
    local _, n = chunkReport(H, site)
    ok(("Chunk budget of %s is now %d. The site needs %d chunks."):format(site.name, site.chunkBudget, n))
    if n > site.chunkBudget then say(colors.yellow, "The site needs more chunks than the budget.") end
    return
  end
  if args[1] ~= "add" or not args[3] then return fail("Usage: quarry " .. usage.site) end
  local site, err = plan.addSite(H.plan, args[2], args[3], { travelBase = num(args[4]), chunkBudget = num(args[5]) })
  if not site then return fail(err) end
  if not dims.get(H.limits, site.dim) then
    say(colors.yellow, "No limits for " .. site.dim .. ": add them to dims in hub.cfg before adding regions.")
  end
  H.planChanged()
  ok(("Site %s in %s added, chunk budget %d"):format(site.name, site.dim, site.chunkBudget))
  if not num(args[5]) then
    -- The budget is only a warning threshold, so it should match the FTB Chunks force-load limit.
    print("The chunk budget is configurable: give it after travelBase (use nil for the default lanes),")
    print("for example quarry site add " .. site.name .. " " .. site.dim .. " nil 60,")
    print("or change it later with quarry site budget " .. site.name .. " <chunks>.")
  end
end

usage.region = "region add <site> <x1> <y1> <z1> <x2> <y2> <z2> [name] [priority] | region remove <site> <name>"
function commands.region(H, args)
  if args[1] == "remove" then
    local success, err = plan.removeRegion(H.plan, args[2], args[3])
    if success then H.planChanged() end
    return report(success, success and "Region removed" or err)
  end
  if args[1] ~= "add" then return fail("Usage: quarry " .. usage.region) end
  local c = {}
  for i = 3, 8 do
    c[#c + 1] = num(args[i])
    if not c[#c] then return fail("Usage: quarry " .. usage.region) end
  end
  local region, info = plan.addRegion(H.plan, args[2], { x = c[1], y = c[2], z = c[3] }, { x = c[4], y = c[5], z = c[6] },
    args[9], num(args[10]), H.limits)
  if not region then return fail(info) end
  H.planChanged()
  local site = plan.site(H.plan, args[2])
  ok(("Region %s: %d..%d, %d..%d, %d..%d, %d sectors x %d bands"):format(region.name, region.min.x, region.max.x,
    region.min.y, region.max.y, region.min.z, region.max.z, #region.sectors, plan.bandCount(region)))
  if info.clamped then say(colors.yellow, "The y range was clamped to the dimension limits.") end
  for _, pair in ipairs(plan.overlaps(site)) do
    if pair[2] == region then
      say(colors.yellow, ("Region %s overlaps %s. quarry layout %s cuts the overlap out of %s."):format(region.name,
        pair[1].name, site.name, region.name))
    end
  end
  print(("Travel lanes at y %d..%d, park %d"):format(info.travelBase, info.travelBase + 3, info.travelBase + 4))
  local _, n = chunkReport(H, site)
  print(("Site %s needs %d force-loaded chunks (quarry chunks %s lists them)"):format(site.name, n, site.name))
  if n > (site.chunkBudget or math.huge) then
    say(colors.yellow, ("That is above the chunk budget of %d. Align regions to chunk borders to use fewer,"):format(site.chunkBudget))
    say(colors.yellow, ("or raise the budget with quarry site budget %s <chunks>."):format(site.name))
  end
  if region.min.x % 16 ~= 0 or region.min.z % 16 ~= 0 or (region.max.x + 1) % 16 ~= 0 or (region.max.z + 1) % 16 ~= 0 then
    say(colors.lightGray, "Tip: a region on chunk borders touches fewer chunks.")
  end
end

usage.dock = "dock add <site> <x> <y> <z> <facing 0=+Z 1=-X 2=-Z 3=+X>"
function commands.dock(H, args)
  if args[1] ~= "add" then return fail("Usage: quarry " .. usage.dock) end
  local x, y, z = num(args[3]), num(args[4]), num(args[5])
  if not x or not y or not z then return fail("Usage: quarry " .. usage.dock) end
  local dock, idx = plan.addDock(H.plan, args[2], { x = x, y = y, z = z }, args[6])
  if not dock then return fail(idx) end
  H.planChanged()
  ok(("Dock %d of %s at %d %d %d. Output chest below it, fuel chest in front."):format(idx, args[2], x, y, z))
end

usage.chunks = "chunks <site>"
function commands.chunks(H, args)
  local site = plan.site(H.plan, args[1] or "")
  if not site then return fail("Usage: quarry " .. usage.chunks) end
  local list, n = chunkReport(H, site)
  local parts = {}
  for _, c in ipairs(list) do parts[#parts + 1] = ("(%d,%d)"):format(c.x, c.z) end
  textutils.pagedPrint(table.concat(parts, " "))
  print(("%d chunks in %s (budget %d). Force-load them with FTB Chunks and allow fake players."):format(n,
    dims.shortName(site.dim), site.chunkBudget or 0))
end

local NO_WORK_HELP = {
  outside_claims = "the turtle is outside the chunks of quarry chunks and travels into the region first",
  code_mismatch = "the turtle runs other code than the hub and must update first",
  paused = "quarry resume clears it",
  site_suspended = "no anchor or turtle of the site was heard for 30 s",
  dim_unverified = "no anchor in its dimension answered",
  all_leased = "every free sector is taken or waits for the band above",
  site_finished = "nothing is left to mine",
  no_site_in_dimension = "add a site in this dimension",
}

usage.status = "status [site]"
function commands.status(H, args)
  local only = args[1]
  local lines = {}
  local function add(text) lines[#lines + 1] = text end
  add(("Quarry %s: %s, %s done, code %s"):format(H.plan.name, H.plan.paused and "paused" or "running",
    pct(plan.quarryProgress(H.plan)), H.cv and H.cv:sub(1, 7) or "unknown"))
  for _, s in ipairs(H.plan.sites) do
    if not only or s.name == only then
      local rec = sites.get(H.sites, s.name)
      local r = H.rates[s.name] or {}
      add(("%s (%s) %s%s%s: %s done, %d turtles, ETA %s"):format(s.name, dims.shortName(s.dim), rec.state,
        s.paused and " paused" or "", s.finished and " finished" or "", pct(plan.siteProgress(s)),
        #registry.list(H.reg, s.name), sites.formatMinutes(r.eta)))
      for _, reg in ipairs(s.regions) do
        local failed, skipped = 0, 0
        for _, sec in ipairs(reg.sectors) do
          if sec.f then failed = failed + 1 end
          skipped = skipped + (sec.sk or 0)
        end
        add(("  region %s prio %d: %s, %d failed, %d skipped cells"):format(reg.name, reg.priority,
          pct(1 - plan.regionRemaining(reg) / plan.regionVolume(reg)), failed, skipped))
      end
      local anchors = sites.anchorsOf(H.sites, s.name)
      local ores = #plan.oreList(s)
      add(("  %d anchors, %d docks%s"):format(#anchors, #s.docks,
        ores > 0 and (", %d player ores to mine (quarry ores found %s)"):format(ores, s.name) or ""))
    end
  end
  for _, t in ipairs(registry.list(H.reg, only)) do
    local behind = H.cv and t.cv ~= H.cv and (" code " .. (t.cv and t.cv:sub(1, 7) or "?")) or ""
    add(("  #%d %s %s/%s site %s fuel %s unit %s%s%s"):format(t.id, t.label or "", t.state or "?", t.liveness,
      tostring(t.site), tostring(t.fuel), tostring(t.unit or "-"), t.fault and (" FAULT " .. t.fault.code) or "", behind))
    if not t.unit and t.noWork then
      add(("     no work: %s%s"):format(t.noWork, NO_WORK_HELP[t.noWork] and (" (" .. NO_WORK_HELP[t.noWork] .. ")") or ""))
    end
  end
  if not only then
    for _, a in pairs(H.sites.anchors) do
      if H.cv and a.cv ~= H.cv then
        add(("  anchor #%d (%s) on code %s"):format(a.id, a.site, a.cv and a.cv:sub(1, 7) or "?"))
      end
    end
  end
  textutils.pagedPrint(table.concat(lines, "\n"))
end

local function action(name)
  return function(H, args)
    report(H.actions[name](args[1]))
  end
end

usage.pause = "pause [site or id]"
commands.pause = action("pause")
usage.resume = "resume [site or id]"
commands.resume = action("resume")
usage.recall = "recall [site or id]"
commands.recall = action("recall")
usage.abort = "abort [site]"
commands.abort = action("abort")
usage.retry = "retry <unit>"
commands.retry = action("retry")
usage.recheck = "recheck <site> [region] [sector]"
function commands.recheck(H, args)
  if not args[1] then return fail("Usage: quarry " .. usage.recheck) end
  if args[3] then
    report(H.actions.recheckSector(args[1], args[2], args[3]))
  else
    report(H.actions.recheck(args[1], args[2]))
  end
end
usage.layout = "layout <site>"
function commands.layout(H, args)
  if not args[1] then return fail("Usage: quarry " .. usage.layout) end
  report(H.actions.layout(args[1]))
end
usage.forget = "forget <id>"
commands.forget = action("forget")
usage.relocate = "relocate <id>"
commands.relocate = action("relocate")

usage.ores = "ores [list] | ores add|remove <pattern> | ores found [site] | ores clear <site> [<x> <y> <z>]"
function commands.ores(H, args)
  local sub = args[1] or "list"
  if sub == "list" then
    local list = H.plan.playerOres or {}
    if #list == 0 then return print("No player ores. Turtles dig every block that is not protected.") end
    print("Turtles leave these blocks for a player:")
    for _, pattern in ipairs(list) do print("  " .. pattern) end
    return
  end
  if sub == "add" or sub == "remove" then
    local fn = sub == "add" and plan.addPlayerOre or plan.removePlayerOre
    local success, err = fn(H.plan, args[2])
    if not success then return fail(err) end
    H.planChanged()
    H.pushOres()
    if sub == "add" then
      return ok(("Turtles now leave %s in place and report where it is."):format(args[2]))
    end
    ok(("Turtles now dig %s."):format(args[2]))
    print("quarry recheck <site> digs the cells that were skipped for it.")
    return
  end
  if sub == "found" then
    local lines = {}
    for _, s in ipairs(H.plan.sites) do
      if not args[2] or s.name == args[2] then
        for _, o in ipairs(plan.oreList(s)) do
          lines[#lines + 1] = ("%s (%s) %d %d %d %s"):format(s.name, dims.shortName(s.dim), o.x, o.y, o.z, o.name)
        end
      end
    end
    if #lines == 0 then return print("No player ores found.") end
    lines[#lines + 1] = ("%d player ore(s). quarry ores clear <site> [x y z] removes them after you mine them."):format(#lines)
    return textutils.pagedPrint(table.concat(lines, "\n"))
  end
  if sub == "clear" then
    local site = plan.site(H.plan, args[2] or "")
    if not site then return fail("Usage: quarry " .. usage.ores) end
    local pos
    if args[3] then
      local x, y, z = num(args[3]), num(args[4]), num(args[5])
      if not x or not y or not z then return fail("Usage: quarry " .. usage.ores) end
      pos = { x = x, y = y, z = z }
    end
    local n = plan.clearOres(site, pos)
    if n == 0 then return fail(pos and "No player ore at that position in " .. site.name or "No player ores in " .. site.name) end
    H.planChanged()
    return ok(("Cleared %d player ore(s) of %s."):format(n, site.name))
  end
  fail("Usage: quarry " .. usage.ores)
end

usage.move = "move <id> <site>"
function commands.move(H, args)
  report(H.actions.move(args[1], args[2]))
end

usage.hints = "hints"
function commands.hints(H)
  if #H.hints == 0 then return print("No rebalance hints.") end
  for _, h in ipairs(H.hints) do
    print(("Move 1 turtle: %s -> %s (ETA %s -> %s)"):format(h.from, h.to, sites.formatMinutes(h.before),
      sites.formatMinutes(h.after)))
  end
end

usage.update = "update [--ref <commit>]"
function commands.update(H, args)
  local ref
  if args[1] == "--ref" then
    ref = args[2]
    if not ref then return fail("Usage: quarry " .. usage.update) end
  end
  H.update(ref)
end

usage.log = "log [lines]"
function commands.log(H, args)
  for _, l in ipairs(log.recent(num(args[1]) or 15)) do print(l) end
end

usage.exit = "exit"

usage.help = "help"
function commands.help()
  local names = {}
  for name in pairs(usage) do names[#names + 1] = name end
  table.sort(names)
  local lines = {}
  for _, name in ipairs(names) do lines[#lines + 1] = "quarry " .. usage[name] end
  textutils.pagedPrint(table.concat(lines, "\n"))
end

local function split(text)
  local out = {}
  for word in text:gmatch("%S+") do out[#out + 1] = word end
  return out
end

function cli.exec(H, text)
  local args = split(text)
  if args[1] == "quarry" then table.remove(args, 1) end
  local name = table.remove(args, 1)
  if not name then return true end
  if name == "exit" then return false end
  local fn = commands[name]
  if not fn then
    fail("Unknown command '" .. name .. "'. Type help.")
    return true
  end
  local success, err = pcall(fn, H, args)
  if not success then fail(tostring(err)) end
  return true
end

function cli.run(H)
  term.clear()
  term.setCursorPos(1, 1)
  say(colors.cyan, ("CCQuarry hub '%s'. Type help for commands."):format(H.plan.name))
  local history = {}
  while true do
    if term.isColour() then term.setTextColor(colors.yellow) end
    write("quarry> ")
    term.setTextColor(colors.white)
    local text = read(nil, history)
    if text and text ~= "" then
      history[#history + 1] = text
      if not cli.exec(H, text) then return end
    end
  end
end

return cli
