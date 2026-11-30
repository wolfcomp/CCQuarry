-- Dimension limits: built-in values for Minecraft 1.21.1, merged with the hub config.

local dims = {}

dims.BUILTIN = {
  ["minecraft:overworld"] = { floor = -64, ceiling = 319 },
  ["minecraft:the_end"] = { floor = 0, ceiling = 255 },
  ["allthemodium:mining"] = { floor = -64, ceiling = 319 }
}

-- L0 to L3 plus the Park layer sit at T to T+4.
dims.LANE_LAYERS = 5

function dims.merge(cfgDims)
  local out = {}
  for name, lim in pairs(dims.BUILTIN) do out[name] = { floor = lim.floor, ceiling = lim.ceiling } end
  for name, lim in pairs(cfgDims or {}) do
    local base = out[name] or {}
    out[name] = {
      floor = lim.floor or base.floor,
      ceiling = lim.ceiling or base.ceiling,
    }
  end
  return out
end

function dims.get(limits, dim)
  local lim = limits and limits[dim]
  if lim and lim.floor and lim.ceiling then return lim end
  return nil
end

function dims.shortName(dim)
  if type(dim) ~= "string" then return "?" end
  return (dim:gsub("^minecraft:", ""))
end

-- Returns the clamped box, whether anything was cut, or nil and an error when nothing is left.
function dims.clamp(lim, min, max)
  local lo, hi = math.max(min.y, lim.floor), math.min(max.y, lim.ceiling)
  if lo > hi then
    return nil, nil, ("region y %d..%d is outside the dimension limits %d..%d"):format(min.y, max.y, lim.floor, lim.ceiling)
  end
  local clamped = lo ~= min.y or hi ~= max.y
  return { x = min.x, y = lo, z = min.z }, { x = max.x, y = hi, z = max.z }, clamped
end

function dims.lanesFit(lim, travelBase)
  local top = travelBase + dims.LANE_LAYERS - 1
  if top > lim.ceiling then
    return false, ("travel lanes need y %d..%d but the ceiling is %d"):format(travelBase, top, lim.ceiling)
  end
  return true
end

return dims
