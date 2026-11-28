-- Q12: shipping modes and order priority.
local l = db.lineitem

local counts = l
  :with(l.shipmode:is_in{"MAIL", "SHIP"}
      & l.shipdate:lt(l.commitdate)
      & l.commitdate:lt(l.receiptdate)
      & l.receiptdate:during(19940101, 19950101))
  :group_by(l.shipmode)
  :select(l.order.priority)
  :reduce(function(priority)
    local high = cond(priority:is_in{"1-URGENT", "2-HIGH"}, 1, 0):sum()
    return high, priority:count() - high
  end)

local rows = counts:rows()
table.sort(rows, function(a, b) return a[1] < b[1] end)
local out = {}
for _, row in ipairs(rows) do
  out[#out + 1] = string.format("%s|%d|%d", row[1], table.unpack(row[2]))
end
return table.concat(out, "\n")
