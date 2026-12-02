-- Wall-clock seconds, from the monotonic clock.
local ffi = require "ffi"
ffi.cdef [[
typedef struct { long tv_sec; long tv_nsec; } prela_timespec;
int clock_gettime(int clock_id, prela_timespec *tp);
]]
local CLOCK_MONOTONIC = 6 -- macOS
local ts = ffi.new("prela_timespec")
return function()
  ffi.C.clock_gettime(CLOCK_MONOTONIC, ts)
  return tonumber(ts.tv_sec) + tonumber(ts.tv_nsec) * 1e-9
end
