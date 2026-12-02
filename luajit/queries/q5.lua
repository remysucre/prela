-- Q5: local supplier volume.
return function(db)
  local l, n = db.lineitem, db.nation
  local nation = l.supplier.nation:with(n.region.name:eq("ASIA"))
    .. l.order.customer.nation
  local q = l
    :with(l.order.date:during(19940101, 19950101))
    :group_by(nation
      :filt(function(v) return v[1] == v[2] end)
      :map(function(v) return v[1] end)
      :select(n.name))
    :select(l.extendedprice .. l.discount)

  return function()
    local result = q:fold(0, function(a, v) return a + v[1] * (1 - v[2]) end)
    local rows = result:rows()
    table.sort(rows, function(a, b) return a[2] > b[2] end)
    local out = {}
    for _, row in ipairs(rows) do
      out[#out + 1] = string.format("%s|%.2f", row[1], row[2])
    end
    return table.concat(out, "\n")
  end
end
