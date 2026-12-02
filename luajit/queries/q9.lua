-- Q9: product type profit measure.
return function(db)
  local l, ps = db.lineitem, db.partsupp
  local green = ps
    :with(ps.part.name:filt(function(name) return name:find("green", 1, true) ~= nil end))
    :group_by(ps.part .. ps.supplier)
    :select(ps.supplycost)
  local year = l.order.date:map(function(d) return math.floor(d / 10000) end)

  return function()
    local cost = green:collect()
    -- The cost probe misses on non-green parts, so restricting by it culls
    -- most of the scan; the payload re-probes it.
    local cost_per_li = (l.part .. l.supplier):select(cost)
    local profit = l
      :with(cost_per_li)
      :group_by(l.supplier.nation.name .. year)
      :select(cost_per_li .. l.extendedprice .. l.discount .. l.quantity)
      :fold(0, function(a, v)
        local c, price, disc, qty = v[1], v[2], v[3], v[4]
        return a + (price * (1 - disc) - c * qty)
      end)
    local rows = profit:rows()
    table.sort(rows, function(a, b)
      local ka, kb = a[1], b[1]
      return ka[1] < kb[1] or (ka[1] == kb[1] and ka[2] > kb[2])
    end)
    local out = {}
    for _, row in ipairs(rows) do
      out[#out + 1] = string.format("%s|%d|%.2f", row[1][1], row[1][2], row[2])
    end
    return table.concat(out, "\n")
  end
end
