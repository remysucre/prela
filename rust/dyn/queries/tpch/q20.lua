-- Q20: potential part promotion.
local l, ps, p, s = db.lineitem, db.partsupp, db.part, db.supplier

-- Correlated aggregate: per (part, supplier), the 1994 shipped quantity.
local sum_qty = l
  :with(l.shipdate:during(19940101, 19950101))
  :group_by(l.part & l.supplier)
  :select(l.quantity)
  :sum()
local threshold = (ps.part & ps.supplier):select(sum_qty) * 0.5

-- Suppliers in CANADA for which a qualifying forest partsupp exists
-- (availqty over threshold): each supplier's partsupps, indexed for the
-- EXISTS check.
local supplies = ps.supplier:inv()
  :with(ps.part.name:rx("^forest") & ps.availqty:gt(threshold))
  :collect()
local result = s
  :with(s.nation.name:eq("CANADA"))
  :with(supplies)
  :select(s.name & s.address)

local rows = result:rows()
table.sort(rows, function(a, b) return a[2][1] < b[2][1] end)
local out = {}
for _, row in ipairs(rows) do
  local name, address = table.unpack(row[2])
  out[#out + 1] = name .. "|" .. address
end
return table.concat(out, "\n")
