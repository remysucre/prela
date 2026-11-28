-- Q1: pricing summary report.
local l = db.lineitem

local summary = l
  :with(l.shipdate:le(19980902))
  :group_by(l.returnflag & l.status)
  :select(l.quantity & l.extendedprice & l.discount & l.tax)
  :reduce(function(qty, price, disc, tax)
    local disc_price = price * (1 - disc)
    return qty:sum(), price:sum(), disc_price:sum(), (disc_price * (1 + tax)):sum(),
           qty:avg(), price:avg(), disc:avg(), qty:count()
  end)

local rows = summary:rows()
table.sort(rows, function(a, b)
  local ka, kb = a[1], b[1]
  return ka[1] < kb[1] or (ka[1] == kb[1] and ka[2] < kb[2])
end)

local out = {}
for _, row in ipairs(rows) do
  local flag, status = table.unpack(row[1])
  out[#out + 1] = string.format("%s|%s|%.2f|%.2f|%.2f|%.2f|%.2f|%.2f|%.2f|%d",
    flag, status, table.unpack(row[2]))
end
return table.concat(out, "\n")
