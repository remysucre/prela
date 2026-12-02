-- The database: tables of columns, mmapped straight from the binary cache
-- (see rust/src/format.rs), plus the string dictionaries built at load.
--
-- Columns are typed FFI pointers into the mmaps: `int64_t*` for ints and
-- references (a hole is -1), `double*` for floats, and `uint32_t*` offsets
-- plus `uint8_t*` bytes for strings. Nothing is copied.
--
-- Low-cardinality string columns are dictionary-encoded at load: each row
-- gets an `int32_t` id into one global string table (`db.strings`), so
-- reading one yields an existing (interned) Lua string, with no allocation.
-- High-cardinality columns (names, comments, phones) stay raw bytes, turned
-- into Lua strings with `ffi.string` when read.

local ffi = require "ffi"
local C = ffi.C

ffi.cdef [[
int open(const char *path, int flags, ...);
int close(int fd);
int64_t lseek(int fd, int64_t offset, int whence);
void *mmap(void *addr, size_t len, int prot, int flags, int fd, int64_t offset);
]]

local M = {}

local MAGIC = "prela2\0\0"
local KIND_I64, KIND_F64, KIND_STR = 0, 1, 2
local O_RDONLY, SEEK_END, PROT_READ, MAP_PRIVATE = 0, 2, 1, 2

-- Distinct values above which a string column is left raw.
M.MAX_DICT = 4096

-- ===== the global string table =========================================

-- `id_of[s]` is the id of string `s`; `str[id]` is the string. Ids are
-- dense, from 1.
local strings = { id_of = {}, str = {}, n = 0 }
M.strings = strings

function strings.intern(s)
  local id = strings.id_of[s]
  if not id then
    id = strings.n + 1
    strings.n = id
    strings.id_of[s] = id
    strings.str[id] = s
  end
  return id
end

-- ===== mapping files ====================================================

local function map_file(path)
  local fd = C.open(path, O_RDONLY)
  if fd < 0 then error("cannot open " .. path) end
  local size = tonumber(C.lseek(fd, 0, SEEK_END))
  local p = C.mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
  C.close(fd)
  if ffi.cast("intptr_t", p) == -1 then error("cannot mmap " .. path) end
  return ffi.cast("uint8_t*", p), size
end

-- A column from one cache file, or nil if the file is not a cache file.
local function open_column(path, name, target)
  local p, size = map_file(path)
  if size < 32 or ffi.string(p, 8) ~= MAGIC then return nil end
  local kind = ffi.cast("uint32_t*", p + 8)[0]
  local n = tonumber(ffi.cast("uint64_t*", p + 16)[0])
  local m = tonumber(ffi.cast("uint64_t*", p + 24)[0])
  local payload = p + 32
  local col = { name = name, n = n }
  if kind == KIND_I64 then
    col.kind = target and "ref" or "int"
    col.target = target
    col.ptr = ffi.cast("int64_t*", payload)
  elseif kind == KIND_F64 and not target then
    col.kind = "float"
    col.ptr = ffi.cast("double*", payload)
  elseif kind == KIND_STR and not target then
    col.kind = "str"
    col.offs = ffi.cast("uint32_t*", payload)
    col.bytes = payload + 4 * (n + 1)
    col.nbytes = m
  else
    error(("%s: unsupported column kind %d"):format(path, kind))
  end
  return col
end

-- ===== dictionary encoding ==============================================

-- Encodes a string column as global ids, or returns nil if it has more
-- than `max` distinct values. The obvious way: one Lua string per row
-- (LuaJIT interns it) and a table lookup. Strings of an abandoned column
-- stay in the global table; that is harmless.
local function encode_column(col, max)
  local n, offs, bytes = col.n, col.offs, col.bytes
  local codes = ffi.new("int32_t[?]", n)
  local seen, nd = {}, 0
  for i = 0, n - 1 do
    local o = offs[i]
    local s = ffi.string(bytes + o, offs[i + 1] - o)
    local id = seen[s]
    if not id then
      id = strings.intern(s)
      seen[s] = id
      nd = nd + 1
      if nd > max then return nil end
    end
    codes[i] = id
  end
  return { codes = codes }
end

-- ===== tables ===========================================================

local function list_dir(dir)
  local names = {}
  local f = assert(io.popen("ls '" .. dir .. "'"))
  for line in f:lines() do names[#names + 1] = line end
  f:close()
  return names
end

-- Opens the tables described by `schema` (rust/dyn/schema/*.lua format).
-- Returns the database and timings { mmap = s, dict = s }.
function M.open(dir, schema, opts)
  opts = opts or {}
  local clock = require("prela.clock")
  local t0 = clock()
  local files = list_dir(dir)
  local db = { tables = {}, strings = strings }
  local names = {}
  for name in pairs(schema) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    db.tables[name] = { name = name, cols = {}, colnames = {} }
  end
  for _, name in ipairs(names) do
    local spec, t = schema[name], db.tables[name]
    local prefix = spec.file .. "_"
    for _, f in ipairs(files) do
      if f:sub(1, #prefix) == prefix and f:sub(-4) == ".bin" then
        local cname = f:sub(#prefix + 1, -5)
        local tname = spec.refs and spec.refs[cname]
        local target = tname and assert(db.tables[tname], "unknown table " .. tname)
        local col = open_column(dir .. "/" .. f, cname, target)
        if not col then
          io.stderr:write(("warning: skipping %s/%s: not a prela cache file\n"):format(dir, f))
        else
          col.table = t
          if t.len and t.len ~= col.n then
            error(("%s: %d rows, but other columns of %s have %d"):format(f, col.n, name, t.len))
          end
          t.len = col.n
          t.cols[cname] = col
          t.colnames[#t.colnames + 1] = cname
        end
      end
    end
    if spec.holes then
      t.holes = assert(t.cols[spec.holes], "no holes column " .. spec.holes)
      assert(t.holes.kind == "ref", "holes column must be a reference")
    end
  end
  local t1 = clock()
  if opts.dict ~= false then
    for _, name in ipairs(names) do
      local t = db.tables[name]
      for _, cname in ipairs(t.colnames) do
        local col = t.cols[cname]
        if col.kind == "str" then
          local t0 = clock()
          col.dict = encode_column(col, M.MAX_DICT)
          if opts.verbose then
            io.stderr:write(("dict %s.%s: %s, %.3fs\n"):format(name, cname,
              col.dict and "encoded" or "left raw", clock() - t0))
          end
        end
      end
    end
  end
  local t2 = clock()
  return db, { mmap = t1 - t0, dict = t2 - t1 }
end

return M
