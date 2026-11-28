-- TPC-H, as laid out in the binary cache. Columns are discovered from the
-- `<file>_*.bin` files; `refs` marks the ones holding row ids of another
-- table. Orders' row ids are gappy: a hole is a row with no customer.
return {
  region   = { file = "Region" },
  nation   = { file = "Nation",   refs = { region = "region" } },
  supplier = { file = "Supplier", refs = { nation = "nation" } },
  customer = { file = "Customer", refs = { nation = "nation" } },
  part     = { file = "Part" },
  partsupp = { file = "PartSupp", refs = { part = "part", supplier = "supplier" } },
  order    = { file = "Order",    refs = { customer = "customer" }, holes = "customer" },
  lineitem = { file = "Lineitem", refs = { order = "order", part = "part", supplier = "supplier" } },
}
