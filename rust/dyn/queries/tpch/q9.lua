-- Q9: product type profit measure.
local l, ps = db.lineitem, db.partsupp

local cost = ps
  :with(ps.part.name:rx("green"))
  :group_by(ps.part & ps.supplier)
  :select(ps.supplycost)
  :collect()
-- The cost probe misses on non-green parts, so restricting by it culls most
-- of the scan before the group key's navigation; the payload re-probes it.
local cost_per_li = (l.part & l.supplier):select(cost)

local amount = l.extendedprice * (1 - l.discount) - cost_per_li * l.quantity

local profit = l
  :with(cost_per_li)
  :group_by(l.supplier.nation.name & l.order.date // 10000)
  :select(amount)
  :sum()

local rows = profit:rows()
table.sort(rows, function(a, b)
  local ka, kb = a[1], b[1]
  return ka[1] < kb[1] or (ka[1] == kb[1] and ka[2] > kb[2])
end)

local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%s|%d|%.2f", row[1][1], row[1][2], row[2])
end
return table.concat(out, "\n")
