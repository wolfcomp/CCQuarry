-- Ring-buffer log, written to a file and optionally to the terminal.

local log = {}

local lines = {}
local options = {
  path = "/ccquarry/log.txt",
  keep = 200,
  maxFileBytes = 32 * 1024,
  echo = true,
}

function log.configure(opts)
  for k, v in pairs(opts or {}) do options[k] = v end
end

local function stamp()
  if os.epoch then
    local ms = os.epoch("utc")
    return os.date("!%H:%M:%S", math.floor(ms / 1000))
  end
  return os.date("%H:%M:%S")
end

-- The file is cut in half when it grows too large, because computer disk space is small.
local function append(line)
  if not fs or not options.path then return end
  if fs.exists(options.path) and fs.getSize(options.path) > options.maxFileBytes then
    local f = fs.open(options.path, "r")
    local body = f.readAll()
    f.close()
    body = body:sub(#body - math.floor(options.maxFileBytes / 2))
    local nl = body:find("\n")
    if nl then body = body:sub(nl + 1) end
    f = fs.open(options.path, "w")
    f.write(body)
    f.close()
  end
  local f = fs.open(options.path, "a")
  if f then
    f.writeLine(line)
    f.close()
  end
end

local function write(level, fmt, ...)
  local ok, text = pcall(string.format, fmt, ...)
  if not ok then text = tostring(fmt) end
  local line = ("%s %s %s"):format(stamp(), level, text)
  lines[#lines + 1] = line
  while #lines > options.keep do table.remove(lines, 1) end
  pcall(append, line)
  if options.echo and term then
    if level == "E" and printError then printError(line) else print(line) end
  end
end

function log.info(fmt, ...) write("I", fmt, ...) end
function log.warn(fmt, ...) write("W", fmt, ...) end
function log.error(fmt, ...) write("E", fmt, ...) end

function log.recent(n)
  local out = {}
  for i = math.max(1, #lines - (n or 10) + 1), #lines do out[#out + 1] = lines[i] end
  return out
end

return log
