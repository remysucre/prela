-- Prela's evaluation strategy as plain closures, ported from the static
-- Rust engine (rust/src/engine.rs) without monomorphization: a relation is
-- a table of three closures,
--
--   drive(f)      calls f(x, y) for every pair (x, y);
--   probe(x, f)   calls f(y) for every value y at x, stopping early (and
--                 returning true) as soon as f returns true;
--   member(x)     whether x has any value.
--
-- Combinators build new closures over their operands' closures when the
-- query is built. Nothing generates code: the bet is that LuaJIT's trace
-- compiler inlines through the closures the way rustc does through the
-- generic combinators.
--
-- Values are plain Lua values: numbers (ints, floats and row ids alike),
-- strings, and tuples as small flat tables (`a .. b`, Rust's `a.and(b)`,
-- concatenates). The only hash tables are the ones a query builds with
-- `fold` or `collect`: plain Lua tables, one level per key component.

local ffi = require "ffi"

local M = {}
local Rel = {}
-- A relation's own fields, which may be absent (nil), never columns.
local FIELDS = { drive = true, probe = true, member = true, vt = true, is_rows = true, n = true }
Rel.__index = function(r, name)
  local m = Rel[name]
  if m or FIELDS[name] then return m end
  return M.field(r, name)   -- `l.order.date`: column access, as in rust/dyn
end

local function rel(t) return setmetatable(t, Rel) end
local function yes() return true end

-- A `member` from a `probe`: the first value found stops the probe.
local function member_of(probe)
  return function(x) return probe(x, yes) == true end
end

-- ===== tuples ===========================================================

local function cat(y, z)
  local t = {}
  if type(y) == "table" then for i = 1, #y do t[#t + 1] = y[i] end else t[1] = y end
  if type(z) == "table" then for i = 1, #z do t[#t + 1] = z[i] end else t[#t + 1] = z end
  return t
end

-- ===== base relations ===================================================

-- The identity relation over a table's live rows. `vt` is the table whose
-- rows the values are (for field access).
function M.rows(tbl)
  local n, holes = tbl.len, tbl.holes and tbl.holes.ptr
  return rel {
    vt = tbl, is_rows = true,
    drive = function(f)
      for i = 0, n - 1 do
        if not holes or holes[i] >= 0 then f(i, i) end
      end
    end,
    probe = function(x, f) return f(x) end,
    member = yes,
  }
end

-- The value of a column at a row, or nil for a reference hole.
local function getter(col, strings)
  local p = col.ptr
  if col.kind == "float" then return function(i) return p[i] end end
  if col.kind == "int" then return function(i) return tonumber(p[i]) end end
  if col.kind == "ref" then
    return function(i)
      local v = tonumber(p[i])
      if v >= 0 then return v end
    end
  end
  if col.dict then
    local codes, S = col.dict.codes, strings.str
    return function(i) return S[codes[i]] end
  end
  local offs, bytes = col.offs, col.bytes
  return function(i) return ffi.string(bytes + offs[i], offs[i + 1] - offs[i]) end
end

-- A stored column: row -> value.
function M.col(db, tbl, col)
  local get = getter(col, db.strings)
  local n, holes = tbl.len, tbl.holes and tbl.holes.ptr
  local probe = function(x, f)
    local v = get(x)
    if v ~= nil then return f(v) end
  end
  return rel {
    vt = col.target,
    drive = function(f)
      for i = 0, n - 1 do
        if not holes or holes[i] >= 0 then
          local v = get(i)
          if v ~= nil then f(i, v) end
        end
      end
    end,
    probe = probe,
    member = col.kind == "ref" and member_of(probe) or yes,
  }
end

-- ===== combinators ======================================================

-- `a:select(b)`: (x, z) for every (x, y) in a and (y, z) in b.
function M.compose(a, b)
  if a.is_rows then return b end
  local adrive, aprobe, bprobe = a.drive, a.probe, b.probe
  local probe = function(x, f)
    return aprobe(x, function(y) return bprobe(y, f) end)
  end
  return rel {
    vt = b.vt,
    drive = function(f)
      adrive(function(x, y) bprobe(y, function(z) f(x, z) end) end)
    end,
    probe = probe,
    member = member_of(probe),
  }
end

-- `a .. b`: (x, (y, z)) for every (x, y) in a and (x, z) in b.
function M.prod(a, b)
  local adrive, aprobe, amember = a.drive, a.probe, a.member
  local bprobe, bmember = b.probe, b.member
  return rel {
    drive = function(f)
      adrive(function(x, y) bprobe(x, function(z) f(x, cat(y, z)) end) end)
    end,
    probe = function(x, f)
      return aprobe(x, function(y)
        return bprobe(x, function(z) return f(cat(y, z)) end)
      end)
    end,
    member = function(x) return amember(x) and bmember(x) end,
  }
end

-- `a:with(b)`: the pairs of a whose value is a key of b.
function M.restrict(a, b)
  local adrive, aprobe, bmember = a.drive, a.probe, b.member
  local probe = function(x, f)
    return aprobe(x, function(y) if bmember(y) then return f(y) end end)
  end
  return rel {
    vt = a.vt,
    drive = function(f)
      adrive(function(x, y) if bmember(y) then f(x, y) end end)
    end,
    probe = probe,
    member = member_of(probe),
  }
end

-- `a:minus(b)`: the pairs of a whose key is not a key of b.
function M.minus(a, b)
  local adrive, aprobe, amember, bmember = a.drive, a.probe, a.member, b.member
  return rel {
    vt = a.vt,
    drive = function(f)
      adrive(function(x, y) if not bmember(x) then f(x, y) end end)
    end,
    probe = function(x, f)
      if not bmember(x) then return aprobe(x, f) end
    end,
    member = function(x) return not bmember(x) and amember(x) end,
  }
end

-- `a:filt(pred)`: the pairs whose value satisfies pred.
function M.filter(a, pred)
  local adrive, aprobe = a.drive, a.probe
  local probe = function(x, f)
    return aprobe(x, function(y) if pred(y) then return f(y) end end)
  end
  return rel {
    vt = a.vt,
    drive = function(f)
      adrive(function(x, y) if pred(y) then f(x, y) end end)
    end,
    probe = probe,
    member = member_of(probe),
  }
end

-- `a:map(fn)`: fn applied to every value.
function M.map(a, fn)
  local adrive, aprobe = a.drive, a.probe
  return rel {
    drive = function(f) adrive(function(x, y) f(x, fn(y)) end) end,
    probe = function(x, f) return aprobe(x, function(y) return f(fn(y)) end) end,
    member = a.member,
  }
end

-- `a:inv()`: (y, x) for every (x, y). Drive only.
function M.inv(a)
  local adrive = a.drive
  return rel { drive = function(f) adrive(function(x, y) f(y, x) end) end }
end

-- `set:group_by(key)`: (k, y) for every (_, y) in set and (y, k) in key.
-- Drive only.
function M.group_by(set, key)
  local sdrive, kprobe = set.drive, key.probe
  return rel {
    vt = set.vt,
    drive = function(f)
      sdrive(function(_, y) kprobe(y, function(k) f(k, y) end) end)
    end,
  }
end

-- ===== indexes ==========================================================
-- What `fold` and `collect` build: groups numbered 1..n in first-seen
-- order; `map` finds a group from its key, one nested table level per
-- tuple component.

local function find(map, k)
  if type(k) ~= "table" then return map[k] end
  for i = 1, #k do
    map = map[k[i]]
    if map == nil then return nil end
  end
  return map
end

local function insert(map, k, g)
  if type(k) ~= "table" then map[k] = g; return end
  for i = 1, #k - 1 do
    local m = map[k[i]]
    if not m then m = {}; map[k[i]] = m end
    map = m
  end
  map[k[#k]] = g
end

-- An index relation over groups with one value each (`fold`), or a list
-- of values each (`collect`).
local function index(map, keys, vals, n, multi)
  local probe, drive
  if multi then
    drive = function(f)
      for g = 1, n do
        local k, vs = keys[g], vals[g]
        for j = 1, #vs do f(k, vs[j]) end
      end
    end
    probe = function(x, f)
      local g = find(map, x)
      if g then
        local vs = vals[g]
        for j = 1, #vs do if f(vs[j]) then return true end end
      end
    end
  else
    drive = function(f) for g = 1, n do f(keys[g], vals[g]) end end
    probe = function(x, f)
      local g = find(map, x)
      if g then return f(vals[g]) end
    end
  end
  return rel {
    n = n, drive = drive, probe = probe,
    member = function(x) return find(map, x) ~= nil end,
  }
end

-- `a:fold(init, step)`: per key, step(acc, y) over its values, from init
-- (or init() if it is a function, for a fresh table per group).
function M.fold(a, init, step)
  local map, keys, vals, n = {}, {}, {}, 0
  local fresh = type(init) == "function"
  a.drive(function(x, y)
    local g = find(map, x)
    if not g then
      n = n + 1
      g = n
      insert(map, x, g)
      keys[g] = x
      if fresh then vals[g] = init() else vals[g] = init end
    end
    vals[g] = step(vals[g], y)
  end)
  return index(map, keys, vals, n, false)
end

-- `a:fold_flat(init, step)`: one fold over all values; a single result.
function M.fold_flat(a, init, step)
  local acc = init
  a.drive(function(_, y) acc = step(acc, y) end)
  return acc
end

-- `a:collect()`: a's pairs, materialized so they can be probed.
function M.collect(a)
  local map, keys, vals, n = {}, {}, {}, 0
  a.drive(function(x, y)
    local g = find(map, x)
    if not g then
      n = n + 1
      g = n
      insert(map, x, g)
      keys[g] = x
      vals[g] = {}
    end
    local vs = vals[g]
    vs[#vs + 1] = y
  end)
  return index(map, keys, vals, n, true)
end

-- ===== methods ==========================================================

function M.field(r, name)
  local tbl = r.vt
  if not tbl then error(("no field `%s`: values are not rows"):format(name), 2) end
  local col = tbl.cols[name]
  if not col then error(("table `%s` has no column `%s`"):format(tbl.name, name), 2) end
  return M.compose(r, M.col(M.db, tbl, col))
end

Rel.select = M.compose
Rel.and_ = M.prod
Rel.__concat = M.prod
Rel.with = M.restrict
Rel.minus = M.minus
Rel.filt = M.filter
Rel.map = M.map
Rel.inv = M.inv
Rel.group_by = M.group_by
Rel.fold = M.fold
Rel.fold_flat = M.fold_flat
Rel.collect = M.collect

function Rel.eq(a, c) return M.filter(a, function(v) return v == c end) end
function Rel.ne(a, c) return M.filter(a, function(v) return v ~= c end) end
function Rel.lt(a, c) return M.filter(a, function(v) return v < c end) end
function Rel.le(a, c) return M.filter(a, function(v) return v <= c end) end
function Rel.gt(a, c) return M.filter(a, function(v) return v > c end) end
function Rel.ge(a, c) return M.filter(a, function(v) return v >= c end) end
function Rel.between(a, lo, hi) return M.filter(a, function(v) return v >= lo and v <= hi end) end
function Rel.during(a, lo, hi) return M.filter(a, function(v) return v >= lo and v < hi end) end

-- Every pair, as { key, value }.
function Rel.rows(a)
  local out = {}
  a.drive(function(x, y) out[#out + 1] = { x, y } end)
  return out
end

-- `db.lineitem` etc.
function M.open(db)
  M.db = db
  return setmetatable({}, { __index = function(_, name)
    local t = db.tables[name] or error("no table `" .. name .. "`", 2)
    return M.rows(t)
  end })
end

return M
