-- Q8: national market share.
local l, o = db.lineitem, db.order

local year = l.order
  :with(o.customer.nation.region.name:eq("AMERICA"))
  .date:between(19950101, 19961231) // 10000

local result = l
  :with(l.part.ty:eq("ECONOMY ANODIZED STEEL"))
  :group_by(year)
  :select(l.extendedprice & l.discount & l.supplier.nation.name)
  :reduce(function(price, disc, nation)
    local volume = price * (1 - disc)
    return cond(nation:eq("BRAZIL"), volume, 0):sum() / volume:sum()
  end)

local rows = result:rows()
table.sort(rows, function(a, b) return a[1] < b[1] end)
local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%d|%.2f", row[1], row[2])
end
return table.concat(out, "\n")
