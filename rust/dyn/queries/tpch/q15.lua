-- Q15: top supplier.
local l, s = db.lineitem, db.supplier

local revenue = l
  :with(l.shipdate:during(19960101, 19960401))
  :group_by(l.supplier)
  :select(l.extendedprice * (1 - l.discount))
  :sum()
local max_rev = revenue:flat():max():value()

local rows = (revenue:eq(max_rev) & s.name & s.address & s.phone):rows()
table.sort(rows, function(a, b) return a[1] < b[1] end)

local out = {}
for _, row in ipairs(rows) do
  local rev, name, address, phone = table.unpack(row[2])
  out[#out + 1] = string.format("%d|%s|%s|%s|%.2f", row[1] + 1, name, address, phone, rev)
end
return table.concat(out, "\n")
