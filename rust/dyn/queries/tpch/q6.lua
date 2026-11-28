-- Q6: forecasting revenue change.
local l = db.lineitem

local revenue = l
  :with(l.shipdate:during(19940101, 19950101)
      & l.discount:between(0.05, 0.07)
      & l.quantity:lt(24))
  :select(l.extendedprice * l.discount)
  :flat():sum()

return string.format("%.2f", revenue:value())
