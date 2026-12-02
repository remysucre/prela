# Prela in Chez Scheme: do the combinators fuse?

An experiment: port the static Rust engine's CPS combinators
(`rust/src/engine.rs`) to plain Scheme procedures, write TPC-H queries with
them, `compile` each query at run time, and see whether Chez's optimizer
(cp0 inlining plus closure optimization) fuses them into tight loops the way
rustc's monomorphization does. There is no IR and no code generator, and the
combinators are not macros.

## Layout

| File | Contents |
|---|---|
| `prela/db.sls` | Loader. It mmaps `cache/<Entity>_<field>.bin` and reads it with `foreign-ref`: i64 goes to an `fxvector` (holes read as -1), f64 to an `flvector`, and str to a `vector` of Scheme strings. Part_type.bin (bad magic) is skipped. |
| `prela/engine.ss` | The combinators, about 180 lines. |
| `prela/runtime.sls` | `fmt2` (C's `%.2f`: the exact binary value, rounded half-even), `fmt-date`, `string-join`, `string-contains?`. |
| `queries/q*.ss` | Each query is a `(lambda (db) ...)` that returns its output string. They port `rust/src/tpch_queries/common.rs`. |
| `run.ss` | Harness. It compiles, runs, checks against `rust/dyn/queries/tpch/qN.out`, and times each phase. |
| `bench/access.ss` | Compares column access paths. |

### The engine

A relation is a record of three procedures, mirroring the Rust traits:

- `(drive k)` calls `(k x v)` for every pair.
- `(probe x k)` calls `(k v)` for every value at `x`.
- `(any x p)` is `probe_any`; `member?` is `any` with a predicate that is always true.

The combinators are ordinary procedures:

- relational: `select`, `&` (Rust's `.and`; tuples are left-nested pairs), `with`, `minus`, `filt`, `rmap`, `group-by`, `inv`;
- comparisons: `eq`, `lt`, `le`, `gt`, `during`, `between`;
- base relations: `rows`, `fx-col`, `fl-col`, `str-col`;
- builds: `fold`, `fold!`, `fold-flat`, `collect`, `pairs`.

Hash tables appear only in the builds (`fold`, `collect`). Rust's `.and` and
`.map` become `&` and `rmap`. Field access is an explicit column relation
(`(fx-col db 'lineitem "shipdate")`), as in Rust's destructured struct
fields. Its type (`fx`/`fl`/`str`) is spelled out, so the compiler knows
which vector it reads.

Chez inlines only within one compilation unit, apart from tiny procedures
across libraries. So `engine.ss` is not a library: the harness splices its
definitions and the query into one `(let () ...)` and passes that to
`compile`.

## Running

```
cd chez
scheme -q --optimize-level 3 --libdirs . --script run.ss --cp0 1000 100000 4 q1 q1-cell q6 q3 q5 q9 q18
```

Options:

- `--level N` sets the optimize level for compiling queries (3 = unsafe, the default).
- `--iters N` sets the number of timed runs after the first.
- `--cp0 S E P` sets `cp0-score-limit` to S and `cp0-effort-limit` to E, and runs cp0 P times. Chez's defaults are 20, 200 and 2.
- `--show` writes `(expand/optimize ...)` of each query to `out/<q>.expanded.ss`, to see what was inlined.

## Results

Apple M5, TPC-H SF1, Chez 10.5.0. Times are in seconds.

- **compile**: `compile` of the engine plus the query.
- **first**: the first run.
- **best**: best of 5 runs.
- **alloc**: bytes allocated by one run.

Every run includes building the hash tables, sorting and formatting, and every
output matches `qN.out` exactly.

**Load:** 2.8 s for every TPC-H column. Only about 0.4 s of that is the
numeric columns; turning 20M+ strings into Scheme strings is the rest.

### Default cp0 (`optimize-level 3`)

| Query | compile | first | best | alloc |
|---|---|---|---|---|
| Q1 | 0.003 | 0.333 | 0.315 | 3.6 GB |
| Q6 | 0.002 | 0.060 | 0.058 | 691 MB |
| Q3 | 0.003 | 0.080 | 0.077 | 925 MB |
| Q5 | 0.003 | 0.067 | 0.065 | 639 MB |
| Q9 | 0.004 | 0.298 | 0.295 | 996 MB |
| Q18 | 0.003 | 0.259 | 0.248 | 802 MB |

### Tuned cp0 (`--cp0 1000 100000 4`), against the Rust baselines

| Query | compile | first | best | best, safe (level 2) | alloc | Rust idiomatic | Rust optimized | rust/dyn |
|---|---|---|---|---|---|---|---|---|
| Q1 | 0.003 | 0.218 | 0.217 | 0.250 | 1.7 GB | 0.068 | 0.018 | ~1.28 |
| Q1-cell | 0.003 | 0.191 | 0.189 | 0.223 | 757 MB | | | |
| Q6 | 0.002 | 0.017 | **0.016** | 0.019 | 7 MB | 0.009 | 0.008 | |
| Q3 | 0.003 | 0.022 | **0.018** | 0.022 | 7 MB | 0.044 | 0.035 | |
| Q5 | 0.003 | 0.022 | **0.020** | 0.026 | 47 MB | 0.059 | 0.046 | |
| Q9 | 0.005 | 0.244 | 0.238 | 0.251 | 179 MB | 0.123 | 0.059 | |
| Q18 | 0.003 | 0.194 | 0.211 | 0.220 | 418 MB | 0.100 | 0.049 | |

Q1-cell is Q1 using `fold!` with an flvector accumulator per group. It is the
one idiomatic fix for boxed float state.

Q18 spends 0.13 s per run in GC: 1.5M groups, each holding a boxed flonum, in
an `eqv` hashtable.

## Findings

**1. With default settings Chez does not fuse the combinators.** In the
`expand/optimize` output:

- cp0 inlines the small constructors (`select`, `with`, …) into the query.
- It does not inline `column`, `&` or `filt`, which have many call sites and exceed `cp0-score-limit` 20.
- It never turns `((rel-drive a) k)` into the known lambda, even when `a` is a let-bound `$record` built a few lines up.

Every row therefore goes through a chain of indirect closure calls. Every
value crossing a continuation is boxed: flonums, and tuple `cons`es. Q6
allocates 691 MB per run and is 6x slower than Rust.

**2. Raising cp0's limits and running it 4 times does fuse them.** Two
standard parameters (`cp0-score-limit`, `cp0-effort-limit`) plus a `run-cp0`
that iterates are enough. Q6 becomes one `do` loop over the row index, with
these properties:

- `fxvector-ref`/`flvector-ref` are inlined.
- The generic `<` in `lt` is specialized to `fl<`.
- The comparisons are nested `if`s.
- There are no closure calls.
- It allocates 7 MB per run, against 691 MB before.

Q1, Q3, Q5, Q9 and Q18 also fuse into one loop per build. Both knobs are
needed:

- 2 passes leave Q6 at 0.044 s and 563 MB even with huge limits.
- 3 passes give 0.029 s.
- 4 or more passes give 0.016 s.
- Four passes with the default limits (20/200) do not fuse at all: 691 MB.

Compile time stays at 2–5 ms per query, including the whole engine.

**3. Once fused, the remaining gap to Rust is data structures, not control
flow.**

- **Q3 and Q5 beat idiomatic Rust (and optimized Rust)**: 18 and 20 ms against 44 and 59 ms. Their work is mostly a fused scan with FK probes, and the groups are few or the predicates selective. In Rust these queries go through `HashMap`s with tuple keys and the `Row` wrapper.
- **Q6 is 1.8x Rust.** The fused loop still conses the `(price . discount)` tuple and boxes the `set!` accumulator for qualifying rows. cp0 does not scalar-replace the pair.
- **Q1 is 3x Rust; Q9 and Q18 are 2x.** Each is dominated by Chez hashtables, as listed below.

Where the hashtable time goes:

- **`equal-hash` on composite keys.** Q1's group key is a `(flag . status)` pair of strings. Building that pair and doing an `equal-hash` lookup costs about 130 ms of Q1's ~190 ms; the same loop without the table takes 4 ms. Q9 probes its `(part . supplier)` index once per lineitem: about 160 ms of its 238 ms, against 37 ms to build the index.
- **`equal-hash` on fixnums.** 6M updates over 1.5M fixnum keys take 776 ms with `equal-hash`/`equal?` tables, against 156 ms with `make-eqv-hashtable`. `fold`/`collect` therefore choose an `eqv` table when the first key is a fixnum. That stands in for Rust picking a hash per key type, and it took Q18 from 1.0 s to 0.21 s.
- **Boxed state.** Functional `fold` (Rust's `fold(init, op)`) allocates a new state on every row. For Q1 that is a 6-vector plus 5 boxed flonums, 1.7 GB per run. `fold!` with an flvector cell cuts this to 757 MB, but saves only 13%, because hashing dominates.
- **GC.** It is cheap when nothing survives. It is not cheap when a build holds millions of entries, each pointing at a boxed flonum: Q18 spends 0.13 s of 0.21 s in GC.

**4. Safe vs. unsafe.** `optimize-level 2` costs 5–25% once fused. Q1 goes
from 0.217 to 0.250 s and Q3 from 0.018 to 0.022 s.

**5. Column access paths** (`bench/access.ss`; a Q6-shaped hand-written loop
over 6M rows):

| Access path | level 3 | level 2 |
|---|---|---|
| fxvector / flvector | 14 ms | 17 ms |
| bytevector refs | 16 ms | 23 ms |
| `foreign-ref` on the mmap | 17 ms | 156 ms (allocates) |

Load cost:

- `foreign-ref` copy from the mmap: about 10 ms per 48 MB column.
- memcpy into a bytevector: 8 ms.
- Port read: 17 ms.

Vectors are used throughout.

### Verdict

Chez can fuse the Rust-style CPS combinators. It needs a non-default
compilation profile, but no code changes: cp0 limits raised from 20/200 to
1000/100000 and four cp0 passes instead of two. With that profile,
scan-and-probe queries reach or beat Rust, at about 3 ms compile latency per
query. Aggregation-heavy queries are 2–3x slower than Rust. The cause is
Chez's generic hashtables and boxed values, not fusion: `equal-hash` on
tuple or string keys, boxed flonum state, and consed tuples that escape into
closures. Closing that gap would mean specialized hash tables (packed fixnum
keys, open addressing on fxvectors) and accumulator layouts. That machinery
is exactly what a simple combinator port does not have.

What fusion depends on is fragile:

- It hinges on cp0's inlining heuristics. With the defaults nothing fuses, and nothing warns you. The only way to tell is `expand/optimize` and the allocation counters.
- Whether a given query fuses is checked by inspection, not guaranteed by types as in Rust.

## Not done

- Only Q1, Q3, Q5, Q6, Q9 and Q18 are ported.
- The other queries would need `opt` (Q13), `union`, `count-distinct` (Q16, Q21) and `min`/`max`/`value` subqueries (Q2, Q11, Q15, Q22). They are small additions to `engine.ss` in the same style.
- Regexes are handled as plain substring checks (`string-contains?`).
- The cross-library variant was not measured: combinators in a compiled library, imported into the query. From the default-limit result it would at best match the default-cp0 table, since cross-library inlining is restricted to even smaller procedures.
