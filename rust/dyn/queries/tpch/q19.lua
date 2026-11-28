-- Q19: discounted revenue.
local l, p = db.lineitem, db.part

-- 3-branch disjunctive predicate folded into a single closure filter over
-- (brand, container, size, quantity) per lineitem.
local pred = (l.part:select(p.brand & p.container & p.size) & l.quantity)
  :filter(function(brand, container, size, qty)
    return (brand:eq("Brand#12")
         & container:is_in{"SM CASE", "SM BOX", "SM PACK", "SM PKG"}
         & qty:between(1, 11)
         & size:between(1, 5))
      | (brand:eq("Brand#23")
         & container:is_in{"MED BAG", "MED BOX", "MED PKG", "MED PACK"}
         & qty:between(10, 20)
         & size:between(1, 10))
      | (brand:eq("Brand#34")
         & container:is_in{"LG CASE", "LG BOX", "LG PACK", "LG PKG"}
         & qty:between(20, 30)
         & size:between(1, 15))
  end)

-- shipmode / shipinstruct are common to all three branches, so they sit
-- outside `pred` as shared conjuncts.
local revenue = l
  :with(l.shipmode:is_in{"AIR", "AIR REG"}
      & l.shipinstruct:eq("DELIVER IN PERSON")
      & pred)
  :select(l.extendedprice * (1 - l.discount))
  :flat():sum()

return string.format("%.2f", revenue:value())
