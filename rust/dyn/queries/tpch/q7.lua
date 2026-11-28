-- Q7: volume shipping.
local l = db.lineitem

local nations = (l.supplier.nation.name & l.order.customer.nation.name)
  :filter(function(s, c)
    return (s:eq("FRANCE") & c:eq("GERMANY")) | (s:eq("GERMANY") & c:eq("FRANCE"))
  end)

local result = l
  :group_by(l.shipdate:between(19950101, 19961231) // 10000 & nations)
  :select(l.extendedprice & l.discount)
  :reduce(function(price, disc) return (price * (1 - disc)):sum() end)

local rows = result:rows()
table.sort(rows, function(a, b)
  local ya, sa, ca = table.unpack(a[1])
  local yb, sb, cb = table.unpack(b[1])
  if sa ~= sb then return sa < sb end
  if ca ~= cb then return ca < cb end
  return ya < yb
end)
local out = {}
for _, row in ipairs(rows) do
  local y, s, c = table.unpack(row[1])
  out[#out + 1] = string.format("%s|%s|%d|%.2f", s, c, y, row[2])
end
return table.concat(out, "\n")
