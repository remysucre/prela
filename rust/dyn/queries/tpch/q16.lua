-- Q16: parts/supplier relationship.
local ps, p = db.partsupp, db.part

local good_part = p.brand:ne("Brand#45")
  & p.ty:filter(function(ty) return ~ty:rx("^MEDIUM POLISHED") end)
  & p.size:is_in{49, 14, 23, 45, 19, 3, 36, 9}

local counts = ps
  :with(ps.part:with(good_part))
  :minus(ps.supplier.comment:rx("Customer.*Complaints"))
  :group_by(ps.part:select(p.brand & p.ty & p.size))
  :select(ps.supplier)
  :count_distinct()

local rows = counts:rows()
table.sort(rows, function(a, b)
  if a[2] ~= b[2] then return a[2] > b[2] end
  local ka, kb = a[1], b[1]
  if ka[1] ~= kb[1] then return ka[1] < kb[1] end
  if ka[2] ~= kb[2] then return ka[2] < kb[2] end
  return ka[3] < kb[3]
end)

local out = {}
for _, row in ipairs(rows) do
  local brand, ty, size = table.unpack(row[1])
  out[#out + 1] = string.format("%s|%s|%d|%d", brand, ty, size, row[2])
end
return table.concat(out, "\n")
