-- Q13: customer distribution.
local o, c = db.order, db.customer

local orders_per_cust = o
  :minus(o.comment:rx("special.*requests"))
  :group_by(o.customer)
  :count()
-- Left join: customers without a qualifying order count 0.
local c_count = c:select(orders_per_cust:opt()):or_else(0)
local dist = c:group_by(c_count):count()

local rows = dist:rows()
table.sort(rows, function(a, b)
  return a[2] > b[2] or (a[2] == b[2] and a[1] > b[1])
end)

local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%d|%d", row[1], row[2])
end
return table.concat(out, "\n")
