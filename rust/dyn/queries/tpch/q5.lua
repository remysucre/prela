-- Q5: local supplier volume.
local l = db.lineitem

local nation = l.supplier.nation:with(db.nation.region.name:eq("ASIA"))
  & l.order.customer.nation

local result = l
  :with(l.order.date:during(19940101, 19950101))
  :group_by(nation
    :filter(function(s, c) return s:eq(c) end)
    :map(function(s, c) return s end)
    .name)
  :select(l.extendedprice & l.discount)
  :reduce(function(price, disc) return (price * (1 - disc)):sum() end)

local rows = result:rows()
table.sort(rows, function(a, b) return a[2] > b[2] end)
local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%s|%.2f", row[1], row[2])
end
return table.concat(out, "\n")
