-- Q6: forecasting revenue change.
return function(db)
  local l = db.lineitem
  local q = l
    :with(l.shipdate:during(19940101, 19950101)
      .. l.discount:between(0.05, 0.07)
      .. l.quantity:lt(24))
    :select(l.extendedprice .. l.discount)

  return function()
    local sum = q:fold_flat(0, function(acc, v) return acc + v[1] * v[2] end)
    return string.format("%.2f", sum)
  end
end
