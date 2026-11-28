-- Q17: small-quantity-order revenue.
local l, p = db.lineitem, db.part

-- Per-part threshold 0.2 * avg(quantity), as one fused (sum, count) fold.
local threshold = l
  :group_by(l.part)
  :select(l.quantity)
  :reduce(function(qty) return 0.2 * qty:sum() / qty:count() end)

local sum = l
  :with(l.part:with(p.brand:eq("Brand#23") & p.container:eq("MED BOX"))
      & l.quantity:lt(l.part:select(threshold)))
  :select(l.extendedprice)
  :flat():sum()

return string.format("%.2f", sum:value() / 7)
