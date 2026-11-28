-- Q21: suppliers who kept orders waiting.
local l, o, s = db.lineitem, db.order, db.supplier

local late = l:with(l.commitdate:lt(l.receiptdate))
-- multi_supp: order has >1 distinct supplier across all its lines.
local multi_supp = l:group_by(l.order):select(l.supplier):count_distinct():gt(1)
-- only_late: among the order's LATE lines, exactly one distinct supplier.
local only_late = late:group_by(l.order):select(l.supplier):count_distinct():eq(1)

local counts = late
  :with(l.supplier.nation.name:eq("SAUDI ARABIA")
      & l.order:with(o.status:eq("F") & multi_supp & only_late))
  :group_by(l.supplier)
  :count()
  & s.name

local rows = counts:rows()
table.sort(rows, function(a, b)
  local va, vb = a[2], b[2]
  return va[1] > vb[1] or (va[1] == vb[1] and va[2] < vb[2])
end)
local out = {}
for i = 1, math.min(100, #rows) do
  local count, name = table.unpack(rows[i][2])
  out[#out + 1] = string.format("%s|%d", name, count)
end
return table.concat(out, "\n")
