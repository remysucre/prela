-- Q14: promotion effect.
local l = db.lineitem

local promo = l
  :with(l.shipdate:during(19950901, 19951001))
  :select(l.extendedprice & l.discount & l.part.ty)
  :flat()
  :reduce(function(price, disc, ty)
    local revenue = price * (1 - disc)
    return 100 * cond(ty:rx("^PROMO"), revenue, 0):sum() / revenue:sum()
  end)

return string.format("%.2f", promo:value())
