-- Q10: returned item reporting.
local l, c = db.lineitem, db.customer

local revenue = l
  :with(l.returnflag:eq("R") & l.order.date:during(19931001, 19940101))
  :group_by(l.order.customer)
  :select(l.extendedprice * (1 - l.discount))
  :sum()
  & c.name & c.acctbal & c.nation.name & c.address & c.phone & c.comment

local rows = revenue:rows()
table.sort(rows, function(a, b) return a[2][1] > b[2][1] end)

local out = {}
for i = 1, math.min(20, #rows) do
  local rev, name, acctbal, nation, address, phone, comment = table.unpack(rows[i][2])
  out[#out + 1] = string.format("%d|%s|%.2f|%.2f|%s|%s|%s|%s",
    rows[i][1] + 1, name, rev, acctbal, nation, address, phone, comment)
end
return table.concat(out, "\n")
