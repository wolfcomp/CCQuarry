-- Atomic save and load of serialized tables.

local persist = {}

local function readAll(path)
  if not fs.exists(path) or fs.isDir(path) then return nil end
  local f = fs.open(path, "r")
  if not f then return nil end
  local body = f.readAll()
  f.close()
  return body
end

local function decode(body)
  if not body or body == "" then return nil end
  local value = textutils.unserialize(body)
  if type(value) == "table" then return value end
  return nil
end

-- A crash mid-write must never leave a broken file, so the data goes to a temp file first and
-- only a complete temp file replaces the old one.
function persist.save(path, value, opts)
  local body = textutils.serialize(value, { compact = true, allow_repetitions = true })
  local tmp = path .. ".tmp"
  local f = fs.open(tmp, "w")
  if not f then return false, "cannot open " .. tmp end
  f.write(body)
  f.close()
  if fs.exists(path) then
    if opts and opts.backup then
      local bak = path .. ".bak"
      if fs.exists(bak) then fs.delete(bak) end
      fs.move(path, bak)
    else
      fs.delete(path)
    end
  end
  fs.move(tmp, path)
  return true
end

-- A missing file with a complete temp file means the crash came between delete and move.
function persist.load(path)
  local value = decode(readAll(path))
  if value then return value end
  value = decode(readAll(path .. ".tmp"))
  if value then return value, "tmp" end
  value = decode(readAll(path .. ".bak"))
  if value then return value, "bak" end
  return nil
end

function persist.delete(path)
  for _, p in ipairs({ path, path .. ".tmp", path .. ".bak" }) do
    if fs.exists(p) then fs.delete(p) end
  end
end

return persist
