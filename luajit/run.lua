-- luajit run.lua [-n N] q1 q6 ...
--
-- Opens the cache, then for each query: builds it, runs it once (the
-- first run includes JIT warmup), then N more times, and checks the result
-- against rust/dyn/queries/tpch/<q>.out.
--
-- Environment: PRELA_CACHE (default ../cache).

local here = arg[0]:match("^(.*)/[^/]*$") or "."
package.path = here .. "/?.lua;" .. package.path

local clock = require "prela.clock"
local dbmod = require "prela.db"
local engine = require "prela.engine"

local iters = 5
local names = {}
local i = 1
while i <= #arg do
  if arg[i] == "-n" then iters = tonumber(arg[i + 1]); i = i + 2
  else names[#names + 1] = arg[i]; i = i + 1 end
end
if #names == 0 then names = { "q1", "q6", "q3", "q5", "q9", "q18" } end

local root = here .. "/.."
local schema = dofile(root .. "/rust/dyn/schema/tpch.lua")
local data, t = dbmod.open(os.getenv("PRELA_CACHE") or (root .. "/cache"), schema)
local db = engine.open(data)
io.write(("load: mmap %.3fs, dictionary encoding %.3fs\n\n"):format(t.mmap, t.dict))

local function read(path)
  local f = io.open(path)
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function trim(s) return (s:gsub("%s+$", "")) end

io.write(("%-5s %-4s %10s %10s %10s\n"):format("query", "ok", "build", "first", "warm"))
local all_ok = true
for _, name in ipairs(names) do
  local query = dofile(here .. "/queries/" .. name .. ".lua")
  local t0 = clock()
  local run = query(db)
  local t1 = clock()
  local out = run()
  local t2 = clock()
  local best = math.huge
  for _ = 1, iters do
    local s = clock()
    out = run()
    best = math.min(best, clock() - s)
  end
  local want = read(root .. "/rust/dyn/queries/tpch/" .. name .. ".out")
  local status = not want and "--" or (trim(want) == trim(out) and "ok" or "DIFF")
  io.write(("%-5s %-4s %9.4fs %9.4fs %9.4fs\n"):format(name, status, t1 - t0, t2 - t1, best))
  if status == "DIFF" then
    all_ok = false
    io.write(out, "\n")
  end
end
os.exit(all_ok and 0 or 1)
