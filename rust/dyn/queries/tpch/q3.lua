-- Q3: shipping priority.
local l = db.lineitem
local o = l.order

local revenue = l
  :with(l.shipdate:gt(19950315)
      & o.date:lt(19950315)
      & o.customer.mktsegment:eq("BUILDING"))
  :group_by(o & o.date & o.shippriority)
  :select(l.extendedprice & l.discount)
  :reduce(function(price, disc) return (price * (1 - disc)):sum() end)

local rows = revenue:rows()
table.sort(rows, function(a, b)
  if a[2] ~= b[2] then return a[2] > b[2] end
  return a[1][2] < b[1][2]
end)

local out = {}
for i = 1, math.min(10, #rows) do
  local order, date, prio = table.unpack(rows[i][1])
  out[#out + 1] = string.format("%d|%.2f|%04d-%02d-%02d|%d", order + 1, rows[i][2],
    date // 10000, date // 100 % 100, date % 100, prio)
end
return table.concat(out, "\n")
