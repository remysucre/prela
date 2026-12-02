# Staged queries in Chez

Can a front end generate Scheme for each query and have Chez compile it on the fly, at speeds close to the static Rust engine? Here `q1.ss` and `q9.ss` are written by hand as such a generator would emit them:
- one fused loop per scan, with tuple components in locals and no closures;
- composite group keys packed into one fixnum;
- accumulators in flvector and fxvector columns indexed by group number.

They are compiled with `compile` at Chez's **default** cp0 settings: nothing here depends on inlining, unlike the combinator port in `../prela/engine.ss`.

Run it with:

```
cd chez && scheme -q --libdirs . --script staged/run.ss [--level 2] q1 q1-dense q9
```

## Pieces

- **`store.sls`:** loads columns lazily from the cache and times the loading separately.
  - i64 columns become fxvectors and f64 columns flvectors.
  - Strings stay as raw bytes: offsets plus one bytevector.
  - String columns used as group keys are dictionary-encoded on request.
- **`table.sls`:** the one hash table generated code uses.
  - Keys are fixnums, with open addressing and linear probing.
  - Groups are numbered densely, and payload columns grow with the table.
  - `collect` indexes chain multiple values per key.
- **`q1.ss` and `q9.ss`:** the staged queries.
- **`q1-dense.ss`:** Q1 with the packed key used directly as an array index. A generator can do this when the key's domain is small and known; here it is 3 × 2 dictionary codes.

## Results

SF1, Apple M5, seconds, best of 10.
- "Load" is the one-off column load the query triggers; it is not part of the run times.
- "Compile" is Chez compiling the staged lambda.

| Query | compile | load | run | run, safe (level 2) | combinator port, tuned cp0 | Rust idiomatic | Rust optimized |
|---|---|---|---|---|---|---|---|
| Q1 (hash table) | 0.0012 | 0.19 | 0.047 | 0.107 | 0.20 | 0.068 | 0.018 |
| Q1 (dense array) | 0.0013 | — | **0.018** | | | | |
| Q9 | 0.0014 | 0.065 | 0.117 | 0.136 | 0.22 | 0.123 | 0.059 |

- **Allocation:** at most 10 MB per run, against 0.2–1.7 GB for the combinator port.
- **Q1 with a hash table:** almost all of its time is the hash-table call per row (6M calls).
- **Q1 with a dense array:** removing that call makes it match optimized Rust.
- **Q9:**
  - 0.046 s goes to building the cost index. That is a naive byte-by-byte search for "green" in the part name of each of 800K partsupp rows, as the query is written; Rust may filter the 200K parts once.
  - 0.072 s is the lineitem scan, with one hash probe per row.
- **Safe mode** (optimize-level 2) costs 15–130%. Q1 suffers most, since bounds checks sit in its tightest loop.
