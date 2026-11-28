-- Q2: minimum cost supplier.
local ps, p, s = db.partsupp, db.part, db.supplier

local eu_ps = ps:with(ps.supplier.nation.region.name:eq("EUROPE"))
local min_cost = eu_ps:group_by(ps.part):select(ps.supplycost):min()

local result = eu_ps
  :with(ps.part:with(p.size:eq(15) & p.ty:rx("BRASS$"))
      & ps.supplycost:eq(ps.part:select(min_cost)))
  :select(ps.supplier:select(s.acctbal & s.name & s.nation.name & s.address & s.phone & s.comment)
      & ps.part & ps.part.mfgr)

local rows = {}
for _, row in ipairs(result:rows()) do rows[#rows + 1] = row[2] end
table.sort(rows, function(a, b)
  if a[1] ~= b[1] then return a[1] > b[1] end
  if a[3] ~= b[3] then return a[3] < b[3] end
  if a[2] ~= b[2] then return a[2] < b[2] end
  return a[7] < b[7]
end)

local out = {}
for i = 1, math.min(100, #rows) do
  local acct, sname, nname, addr, phone, comment, part, mfgr = table.unpack(rows[i])
  out[#out + 1] = string.format("%.2f|%s|%s|%d|%s|%s|%s|%s",
    acct, sname, nname, part + 1, mfgr, addr, phone, comment)
end
return table.concat(out, "\n")
