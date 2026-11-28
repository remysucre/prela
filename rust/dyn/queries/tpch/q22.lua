-- Q22: global sales opportunity.
local c, o = db.customer, db.order

local prefix = c.phone:sub(1, 2)
local prefix_ok = c:with(prefix:is_in{"13", "31", "23", "29", "30", "18", "17"})

-- Scalar subquery: avg balance over positive-balance prefix-ok customers.
local avg = prefix_ok
  :with(c.acctbal:gt(0))
  :select(c.acctbal)
  :flat()
  :reduce(function(bal) return bal:sum() / bal:count() end)
  :value()

local custs_with_orders = o.customer:inv():collect()
local counts = prefix_ok
  :with(c.acctbal:gt(avg))
  :minus(custs_with_orders)
  :group_by(prefix)
  :select(c.acctbal)
  :reduce(function(bal) return bal:count(), bal:sum() end)

local rows = counts:rows()
table.sort(rows, function(a, b) return a[1] < b[1] end)
local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%s|%d|%.2f", row[1], table.unpack(row[2]))
end
return table.concat(out, "\n")
