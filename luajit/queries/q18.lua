-- Q18: large volume customer.
return function(db)
  local l, o = db.lineitem, db.order
  local per_order = l:group_by(l.order):select(l.quantity)
  local attrs = o.totalprice .. o.date .. o.customer.name .. o.customer

  return function()
    local result = per_order:fold(0, function(a, q) return a + q end):gt(300) .. attrs
    local rows = result:rows()
    table.sort(rows, function(a, b)
      local va, vb = a[2], b[2]
      return va[2] > vb[2] or (va[2] == vb[2] and va[3] < vb[3])
    end)
    local out = {}
    for i = 1, math.min(100, #rows) do
      local order = rows[i][1]
      local sum_qty, totalprice, date, name, cust = unpack(rows[i][2])
      out[#out + 1] = string.format("%s|%d|%d|%04d-%02d-%02d|%.2f|%.2f",
        name, cust + 1, order + 1, math.floor(date / 10000), math.floor(date / 100) % 100,
        date % 100, totalprice, sum_qty)
    end
    return table.concat(out, "\n")
  end
end
