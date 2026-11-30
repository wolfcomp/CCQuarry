-- CCQuarry updater: installs and updates the files of one role from a git repository (12.4).
-- Returns the number of files changed, 0 when up to date, nil when it failed.
-- Usage: update <hub|turtle|anchor|viewer>   install that role's files
--        update                            update the role already on this computer
--        update check                      list new and changed files, write nothing
--        update ref                        print (and return) the commit of the branch tip
--        update version                    print (and return) the installed commit
--        update url [<url> [branch]]       show or set the repository and branch
-- Any form takes --ref <commit|branch|tag> to pull that exact version instead of the branch tip.

local URL_SETTING = "ccquarry.update_url"
local BRANCH_SETTING = "ccquarry.update_branch"
local VERSION_SETTING = "ccquarry.version"
local ROLE_SETTING = "ccquarry.role"
local DEFAULT_URL = "https://github.com/wolfcomp/CCQuarry"
local DEFAULT_BRANCH = "master"

local ROOT = "/ccquarry"
local SRC = ROOT .. "/src"
local NEW = ROOT .. "/src.new"
local OLD = ROOT .. "/src.old"
local SELF = ROOT .. "/update.lua"

local COMMON = {
  "common/proto.lua",
  "common/geom.lua",
  "common/dims.lua",
  "common/persist.lua",
  "common/log.lua",
  "common/config.lua",
  "common/client.lua",
}

local ROLES = {
  hub = { "hub/main.lua", "hub/plan.lua", "hub/scheduler.lua", "hub/sites.lua", "hub/registry.lua", "hub/ui.lua", "hub/cli.lua" },
  turtle = { "turtle/main.lua", "turtle/locate.lua", "turtle/nav.lua", "turtle/miner.lua", "turtle/service.lua", "turtle/net.lua" },
  anchor = { "anchor/main.lua" },
  viewer = { "viewer/main.lua" },
}

settings.define(URL_SETTING, { description = "Git repository the CCQuarry updater pulls from", type = "string" })
settings.define(BRANCH_SETTING, { description = "Branch the CCQuarry updater pulls from", type = "string" })
settings.define(VERSION_SETTING, { description = "Commit the CCQuarry files were installed from (set by the updater)", type = "string" })
settings.define(ROLE_SETTING, { description = "CCQuarry role of this computer", type = "string" })

local function setColor(c)
  if term.isColour() then term.setTextColor(c) end
end

local function normalise(url)
  return (url:gsub("/+$", ""):gsub("%.git$", ""))
end

local function parseGithub(url, branch)
  local user, repo, rest = url:match("^https?://github%.com/([^/]+)/([^/]+)(.*)$")
  if user then
    local treeBranch, path = rest:match("^/tree/([^/]+)(.*)$")
    return { user = user, repo = repo, branch = treeBranch or branch, path = path or "" }
  end
  local u, r, b, path = url:match("^https?://raw%.githubusercontent%.com/([^/]+)/([^/]+)/([^/]+)(.*)$")
  if u then return { user = u, repo = r, branch = b, path = path } end
end

local function githubRaw(gh, ref)
  return ("https://raw.githubusercontent.com/%s/%s/%s%s"):format(gh.user, gh.repo, ref, gh.path)
end

-- Repository page URLs don't serve file contents, so GitLab and Gitea/Forgejo page URLs map to
-- their raw form. Anything else is taken as a raw base URL.
local function rawBase(url, branch)
  if url:find("/%-/raw/") or url:find("/raw/") then return url end
  if url:find("/%-/tree/") then return (url:gsub("/%-/tree/", "/-/raw/")) end
  if url:find("/src/branch/") then return (url:gsub("/src/branch/", "/raw/branch/")) end
  if url:find("^https?://gitlab%.com/") then return url .. "/-/raw/" .. branch end
  if url:find("^https?://codeberg%.org/") then return url .. "/raw/branch/" .. branch end
  return url
end

local function isCommit(ref)
  return ref ~= nil and #ref == 40 and ref:match("^%x+$") ~= nil
end

-- raw.githubusercontent.com serves old copies of a branch for minutes after a push, but a
-- commit URL can only serve that commit, so any ref is resolved to its commit first.
local function resolveCommit(gh, ref)
  local res, _, failed = http.get(
    ("https://api.github.com/repos/%s/%s/commits/%s"):format(gh.user, gh.repo, ref),
    { Accept = "application/vnd.github.sha", ["User-Agent"] = "CCQuarry-updater" }
  )
  if not res then
    if failed then failed.close() end
    return nil
  end
  local sha = res.readAll():match("^%s*(%x+)%s*$")
  res.close()
  if isCommit(sha) then return sha:lower() end
end

local function fetch(url, bust)
  local headers
  if bust then
    -- Not every cache honours no-cache, but a query string it never saw forces a miss.
    url = url .. "?nocache=" .. os.epoch("utc")
    headers = { ["Cache-Control"] = "no-cache", Pragma = "no-cache" }
  end
  local res, err, failed = http.get(url, headers)
  if not res then
    if failed then failed.close() end
    return nil, err
  end
  local body = res.readAll()
  res.close()
  return body
end

local function readLocal(path)
  if not fs.exists(path) then return nil end
  local f = fs.open(path, "r")
  local body = f.readAll()
  f.close()
  return body
end

local function writeLocal(path, body)
  local f = fs.open(path, "w")
  f.write(body)
  f.close()
end

-- A crash between the two moves of a staged install leaves src.old and no src.
local function recoverStaged()
  if not fs.exists(SRC) and fs.exists(OLD) then fs.move(OLD, SRC) end
  if fs.exists(NEW) then fs.delete(NEW) end
  if fs.exists(OLD) and fs.exists(SRC) then fs.delete(OLD) end
end

local args, ref, selfUpdated = {}, nil, false
do
  local raw = table.pack(...)
  local i = 1
  while i <= raw.n do
    if raw[i] == "--ref" then
      ref = raw[i + 1]
      i = i + 2
    elseif raw[i] == "--self-updated" then
      selfUpdated = true
      i = i + 1
    elseif raw[i] ~= nil then
      args[#args + 1] = raw[i]
      i = i + 1
    else
      i = i + 1
    end
  end
end
local cmd = args[1] and args[1]:lower()

-- Refs arrive over rednet, so anything that could reshape the URL is rejected.
if ref and (not ref:match("^[%w%._%-/]+$") or ref:find("%.%.")) then
  printError("Invalid --ref: " .. ref)
  return nil
end

if cmd == "url" then
  if not args[2] then
    print("Repository: " .. tostring(settings.get(URL_SETTING) or DEFAULT_URL))
    print("Branch: " .. (settings.get(BRANCH_SETTING) or DEFAULT_BRANCH))
    return
  end
  settings.set(URL_SETTING, args[2])
  if args[3] then settings.set(BRANCH_SETTING, args[3]) end
  settings.save()
  print("Updates will come from " .. normalise(args[2]) .. " (" .. (args[3] or settings.get(BRANCH_SETTING) or DEFAULT_BRANCH) .. ")")
  return
end

if cmd == "version" then
  local v = settings.get(VERSION_SETTING)
  print(v and ("Installed commit: " .. v) or "Installed commit unknown")
  return v
end

if cmd ~= nil and cmd ~= "check" and cmd ~= "ref" and not ROLES[cmd] then
  printError("Unknown option: " .. args[1])
  print("Usage: update [check | ref | version | hub | turtle | anchor | viewer | url <url> [branch]] [--ref <ref>]")
  return nil
end

if not http then
  printError("The HTTP API is disabled. Enable it in the CC: Tweaked server config.")
  return nil
end

recoverStaged()

local repo = normalise(settings.get(URL_SETTING) or DEFAULT_URL)
local branch = settings.get(BRANCH_SETTING) or DEFAULT_BRANCH

local gh = parseGithub(repo, branch)
local base, useRef
if gh then
  if isCommit(ref) then
    useRef = ref:lower()
  else
    useRef = resolveCommit(gh, ref or gh.branch)
    if not useRef then
      printError("GitHub API unreachable or rate limited: using the " .. (ref and "ref" or "branch") .. " URL with cache bypass.")
    end
  end
  base = githubRaw(gh, useRef or ref or gh.branch)
else
  base = rawBase(repo, ref or branch)
end
-- A commit URL can never be stale, so only branch and tag URLs need the cache bypass.
local bust = not isCommit(useRef)

if cmd == "ref" then
  if useRef then print(useRef) end
  return useRef
end

local role = ROLES[cmd] and cmd or settings.get(ROLE_SETTING)
if not role or not ROLES[role] then
  printError("No CCQuarry role on this computer yet. Run: update <hub|turtle|anchor|viewer>")
  return nil
end

-- The updater replaces itself first and hands over to the new copy, so file lists and URL
-- handling always come from the commit that is being installed.
if cmd ~= "check" and not selfUpdated then
  local body, err = fetch(base .. "/update.lua", bust)
  if not body then
    printError("Update aborted: could not fetch update.lua: " .. tostring(err))
    return nil
  end
  if readLocal(SELF) ~= body then
    local fn, loadErr = load(body, "=update.lua", "t", _ENV)
    if not fn then
      printError("Update aborted: downloaded update.lua does not compile: " .. tostring(loadErr))
      return nil
    end
    writeLocal(SELF, body)
    setColor(colors.yellow)
    print("  changed update.lua, continuing with the new version")
    setColor(colors.white)
    local rerun = { "--self-updated" }
    if useRef or ref then
      rerun[#rerun + 1] = "--ref"
      rerun[#rerun + 1] = useRef or ref
    end
    rerun[#rerun + 1] = role
    local ok, res = pcall(fn, table.unpack(rerun))
    if not ok then
      printError(res)
      return nil
    end
    if res == nil then return nil end
    return res + 1
  end
end

local files = {}
for _, f in ipairs(COMMON) do files[#files + 1] = f end
for _, f in ipairs(ROLES[role]) do files[#files + 1] = f end

if isCommit(useRef) then
  print(("Checking %s for %s at commit %s"):format(repo, role, useRef:sub(1, 7)))
else
  print("Checking " .. base .. " for " .. role .. " (cache bypass)")
end

-- Every file is fetched and compiled before any is written, so a turtle never runs a new
-- nav.lua next to an old proto.lua.
local downloaded, changed, failures = {}, {}, 0
for _, name in ipairs(files) do
  local body, err = fetch(base .. "/src/" .. name, bust)
  if not body then
    failures = failures + 1
    setColor(colors.red)
    print("  " .. name .. ": " .. tostring(err))
  else
    local fn, loadErr = load(body, "=" .. name, "t", _ENV)
    if not fn then
      failures = failures + 1
      setColor(colors.red)
      print("  " .. name .. " does not compile: " .. tostring(loadErr))
    else
      downloaded[name] = body
      local current = readLocal(fs.combine(SRC, name))
      if current ~= body then changed[#changed + 1] = { name = name, new = current == nil } end
    end
  end
end
setColor(colors.white)

if failures > 0 then
  printError("Update aborted: " .. failures .. " file(s) failed. Nothing was changed.")
  return nil
end

local function recordVersion()
  settings.set(ROLE_SETTING, role)
  -- Only a commit pins file contents; a branch or tag name could mean anything later.
  if isCommit(useRef) then settings.set(VERSION_SETTING, useRef) else settings.unset(VERSION_SETTING) end
  settings.save()
end

-- Files of another role (from an earlier install) count as a change, so they get removed.
local stray = false
if fs.exists(SRC) then
  local wanted = {}
  for _, name in ipairs(files) do wanted[name] = true end
  local function walk(dir, prefix)
    for _, entry in ipairs(fs.list(dir)) do
      local path = fs.combine(dir, entry)
      local rel = prefix == "" and entry or (prefix .. "/" .. entry)
      if fs.isDir(path) then walk(path, rel) elseif not wanted[rel] then stray = true end
    end
  end
  walk(SRC, "")
end

if #changed == 0 and not stray then
  print("Already up to date.")
  if cmd ~= "check" then recordVersion() end
  return 0
end

for _, file in ipairs(changed) do
  setColor(file.new and colors.lime or colors.yellow)
  print(("  %s %s"):format(file.new and "new" or "changed", file.name))
end
setColor(colors.white)

if cmd == "check" then
  print(#changed .. " file(s) can be updated. Run 'update' to apply.")
  return #changed
end

if fs.exists(NEW) then fs.delete(NEW) end
for _, name in ipairs(files) do writeLocal(fs.combine(NEW, name), downloaded[name]) end
if fs.exists(SRC) then fs.move(SRC, OLD) end
fs.move(NEW, SRC)
if fs.exists(OLD) then fs.delete(OLD) end

recordVersion()
local n = math.max(#changed, 1)
print("Updated " .. n .. " file(s). Restart the program (or reboot) to use them.")
return n
