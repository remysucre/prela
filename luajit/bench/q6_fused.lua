-- Q6 written by hand as the one fused loop the closures are meant to
-- become: a ceiling for what LuaJIT does when nothing allocates or creates
-- closures per row. Not part of the engine; run from luajit/.
package.path = "./?.lua;" .. package.path
local clock = require "prela.clock"
local data = require("prela.db").open("../cache", dofile("../rust/dyn/schema/tpch.lua"), { dict = false })
local c = data.tables.lineitem.cols
local ship, disc, qty, price = c.shipdate.ptr, c.discount.ptr, c.quantity.ptr, c.extendedprice.ptr
local n = data.tables.lineitem.len
for run = 1, 4 do
  local t0 = clock()
  local sum = 0
  for i = 0, n - 1 do
    local d = tonumber(ship[i])
    if d >= 19940101 and d < 19950101 then
      local dc = disc[i]
      if dc >= 0.05 and dc <= 0.07 and qty[i] < 24 then sum = sum + price[i] * dc end
    end
  end
  print(("run %d: %.2f in %.4fs"):format(run, sum, clock() - t0))
end
