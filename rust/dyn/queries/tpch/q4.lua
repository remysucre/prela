-- Q4: order priority checking.
local l, o = db.lineitem, db.order

-- Each order's late lineitems, indexed by order for the EXISTS check.
local late = l.order:inv():with(l.commitdate:lt(l.receiptdate)):collect()

local counts = o
  :with(o.date:during(19930701, 19931001))
  :with(late)
  :group_by(o.priority)
  :count()

local rows = counts:rows()
table.sort(rows, function(a, b) return a[1] < b[1] end)
local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%s|%d", row[1], row[2])
end
return table.concat(out, "\n")
