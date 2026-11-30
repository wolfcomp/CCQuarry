-- Plain-Lua test runner for the modules with no CC API dependency.
-- Run from the repository root: lua tests/run.lua

package.path = "src/?.lua;tests/?.lua;" .. package.path

local t = { passed = 0, failed = 0, current = "" }

local function show(v)
  if type(v) == "string" then return ("%q"):format(v) end
  return tostring(v)
end

function t.eq(actual, expected, what)
  if actual ~= expected then
    error(("%s: expected %s, got %s"):format(what or "value", show(expected), show(actual)), 2)
  end
end

function t.ok(value, what)
  if not value then error((what or "condition") .. " is not true", 2) end
end

function t.no(value, what)
  if value then error((what or "condition") .. " is not false", 2) end
end

function t.test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    t.passed = t.passed + 1
  else
    t.failed = t.failed + 1
    print(("FAIL %s: %s"):format(t.current .. " " .. name, tostring(err)))
  end
end

local suites = { "test_geom", "test_dims", "test_proto", "test_plan", "test_scheduler", "test_sites", "test_registry", "test_ui" }
for _, name in ipairs(suites) do
  t.current = name
  local suite = require(name)
  suite(t)
end

print(("%d passed, %d failed"):format(t.passed, t.failed))
if t.failed > 0 then os.exit(1) end
