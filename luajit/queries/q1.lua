-- Q1: pricing summary report.
-- A query file returns a function that builds the query (closures only, no
-- data touched) and returns a function that runs it and formats the result.
return function(db)
  local l = db.lineitem
  local q = l
    :with(l.shipdate:le(19980902))
    :group_by(l.returnflag .. l.status)
    :select(l.quantity .. l.extendedprice .. l.discount .. l.tax)

  return function()
    local sums = q:fold(function() return { 0, 0, 0, 0, 0, 0 } end, function(a, v)
      local qty, price, disc, tax = v[1], v[2], v[3], v[4]
      local disc_price = price * (1 - disc)
      a[1] = a[1] + qty
      a[2] = a[2] + price
      a[3] = a[3] + disc_price
      a[4] = a[4] + disc_price * (1 + tax)
      a[5] = a[5] + disc
      a[6] = a[6] + 1
      return a
    end)
    local rows = sums:rows()
    table.sort(rows, function(a, b)
      local ka, kb = a[1], b[1]
      return ka[1] < kb[1] or (ka[1] == kb[1] and ka[2] < kb[2])
    end)
    local out = {}
    for _, row in ipairs(rows) do
      local k, a = row[1], row[2]
      local n = a[6]
      out[#out + 1] = string.format("%s|%s|%.2f|%.2f|%.2f|%.2f|%.2f|%.2f|%.2f|%d",
        k[1], k[2], a[1], a[2], a[3], a[4], a[1] / n, a[2] / n, a[5] / n, n)
    end
    return table.concat(out, "\n")
  end
end
