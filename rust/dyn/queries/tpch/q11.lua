-- Q11: important stock identification.
local ps = db.partsupp

local value_per_part = ps
  :with(ps.supplier.nation.name:eq("GERMANY"))
  :group_by(ps.part)
  :select(ps.supplycost * ps.availqty)
  :sum()
local threshold = 0.0001 * value_per_part:flat():sum():value()

local rows = value_per_part:gt(threshold):rows()
table.sort(rows, function(a, b) return a[2] > b[2] end)

local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%d|%.2f", row[1] + 1, row[2])
end
return table.concat(out, "\n")
