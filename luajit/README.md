# Prela on LuaJIT: closures and the trace compiler

This experiment asks one question: if Prela's evaluation strategy is ported to
LuaJIT as plain closures, does the trace compiler fuse them into tight loops the
way rustc does when it monomorphizes the static engine?

**Answer: no.** All six queries are correct, but they run 3–17× slower than the
naive rust/dyn interpreter and 40–90× slower than static Rust. `-jv` shows why:
no hot scan loop is ever compiled. CPS creates a closure per row, and the trace
recorder does not support closure creation (`NYI: bytecode FNEW`). With the JIT
switched off entirely, the run times are about the same.

## Design

The implementation is about 570 lines of LuaJIT. There is no IR and no code
generation.

- **`prela/db.lua`** opens the cache with `mmap` through the FFI. Each column
  becomes a typed pointer: `int64_t*` for ints and foreign keys (a hole is -1),
  `double*` for floats, and `uint32_t*` offsets plus `uint8_t*` bytes for
  strings.
  - String columns with at most 4096 distinct values are dictionary-encoded at
    load, the obvious way: `ffi.string` per row, then a table lookup. Each row
    gets an `int32_t` id into one global string table, so reading such a
    column returns an existing interned Lua string.
  - Other string columns call `ffi.string` on every read.
- **`prela/engine.lua`** is a port of `rust/src/engine.rs`. A relation is a
  table of three closures:
  - `drive(f)` calls `f(x, y)` for every pair;
  - `probe(x, f)` calls `f(y)` for every value at `x`, and stops early when
    `f` returns true;
  - `member(x)` says whether `x` has a value.

  Combinators build new closures over their operands' closures when the query
  is built: `select` (compose), `..` (`and`), `with`, `minus`, `filt`, `map`,
  `inv`, `group_by`, `fold`, `fold_flat`, `collect`, and comparisons such as
  `eq`, `lt` and `during`. `l.order.date` is sugar for
  `l:select(order):select(date)`, as in rust/dyn.
  - Values are plain Lua values. Numbers are doubles, which covers ints, floats
    and row ids; ints are exact below 2^53, which is enough for TPC-H.
  - Tuples are small flat tables.
  - `fold` and `collect` build the only hash tables: plain Lua tables with one
    nested level per key component.
- **`run.lua`** is the harness. It builds each query, runs it once, then runs it
  N more times, and checks the output against `rust/dyn/queries/tpch/qN.out`.

### Syntax substitutions

LuaJIT is Lua 5.1. The queries follow the static engine's style: an explicit
`fold` instead of rust/dyn's `reduce`, and plain Lua functions in `filt` and
`map`.

| rust/dyn (Lua 5.4)         | here                                   |
|----------------------------|----------------------------------------|
| `a & b` (product)          | `a .. b` (`__concat`), or `a:and_(b)`  |
| `x // 10000`               | `x:map(function(d) return math.floor(d / 10000) end)` |
| `x:rx("green")`            | `x:filt(function(s) return s:find("green", 1, true) end)` |
| `:reduce(function(q) return q:sum() end)` | `:fold(0, function(a, v) return a + v end)` |
| `table.unpack`             | `unpack`                               |

`..` binds more loosely than arithmetic, as `&` does. Because products flatten,
its right associativity does not matter.

## Running

```
cd luajit
~/.local/bin/luajit run.lua -n 5                 # q1 q6 q3 q5 q9 q18
~/.local/bin/luajit run.lua q3                   # one query
~/.local/bin/luajit -jv run.lua -n 0 q6          # trace compiler log
~/.local/bin/luajit bench/q6_fused.lua           # hand-fused Q6, for scale
```

## Results (SF1, Apple arm64, seconds)

| query | build    | first run | warm (best of 5) | rust/dyn interp | static Rust (idiomatic) | static Rust (optimized) |
|-------|----------|-----------|------------------|-----------------|-------------------------|-------------------------|
| Q1    | <0.0001  | 5.87      | 5.98             | 1.32            | 0.068                   | 0.018                   |
| Q6    | <0.0001  | 0.84      | 0.81             | 0.17            | 0.009                   | 0.008                   |
| Q3    | <0.0001  | 1.47      | 1.49             | 0.17            | 0.044                   | 0.035                   |
| Q5    | <0.0001  | 1.9–2.5   | 1.9–2.5          | 0.18            | 0.059                   | 0.046                   |
| Q9    | <0.0001  | 3.0–4.0   | 3.2–4.4          | 0.50            | 0.123                   | 0.059                   |
| Q18   | 0.0001   | 1.52      | 1.47             | 0.34            | 0.100                   | 0.049                   |

- All six outputs match the `.out` files exactly.
- Loading takes 0.010 s for the mmaps and 0.29 s for dictionary encoding.
- **Build** only composes closures, so it is effectively free. The aggregate
  and `collect` builds are counted in the run columns.
- **First run** and **warm** are the same: nothing is compiled, so there is no
  warmup to pay or recover.
- Q5 and Q9 vary by about 30% from run to run, mostly because of the GC.
- With `-joff`, the times are Q1 8.8, Q6 0.96 and Q18 1.31. The JIT buys at
  most about 30%.
- The rust/dyn interpreter column was measured on this machine with `ITERS=3`.

**For scale**, `bench/q6_fused.lua` is Q6 written by hand as the single loop
that the closures are meant to collapse into. It uses the same FFI columns and
the same LuaJIT. It runs in **0.019 s**, which is 43× faster than the closure
version and about 2× static Rust. LuaJIT can therefore run a fused loop well;
it just does not produce one from this code.

## What `-jv` shows

These counts are for `run.lua -n 0 qN`. They exclude the loader's traces.

| query | traces | aborts | `NYI: FNEW` | `NYI: UCLO` | "fallback to interpreter" |
|-------|--------|--------|-------------|-------------|---------------------------|
| Q1    | 32     | 137    | 128         | 4           | 5                         |
| Q6    | 27     | 132    | 117         | 1           | 8                         |
| Q3    | 44     | 186    | 161         | 4           | 13                        |
| Q5    | 34     | 179    | 158         | 8           | 9                         |
| Q9    | 50     | 216    | 162         | 18          | 11                        |
| Q18   | 43     | 80     | 57          | 19          | 7                         |

The only loops that compile are tiny ones: `cat` (tuple concatenation), the
nested-key `find`, and the loop that drives a finished index. The scan loop in
`rows`/`col` `drive` never gets a trace. Its body is a chain of continuations,
and each one runs a `function(z) f(x, z) end` (compose, prod, group_by) or a
`function(y) ... end` (restrict, filter) that is **created anew for every row**,
because it closes over that row's `x` or `y`.

LuaJIT 2.1 cannot record `FNEW` (closure creation), nor `UCLO` (closing the
upvalues that closure captures). Every attempt to trace the loop aborts. After
repeated aborts the starting points are blacklisted ("fallback to interpreter"),
and the loop stays in the interpreter. That interpreter also allocates a
closure and a tuple table per row per combinator level, so the result is slower
than rust/dyn's tree-walking interpreter.

## Analysis

- **Where LuaJIT would win.** When a loop is already fused and allocation-free,
  LuaJIT runs it within about 2× of Rust (Q6 hand-fused: 0.019 s against
  0.009 s). FFI loads from mmapped columns, `tonumber` on `int64_t` and
  arithmetic on doubles all compile to good code.
  - "Compile latency" is zero in practice: there is nothing to compile ahead of
    time, and traces form within the first few thousand iterations.
  - Simple code also beat tuned code on the loader. My first dictionary encoder
    avoided per-row strings with packed keys and memcmp, but it caused trace
    aborts ("mixed sparse/dense table") and blacklisting, and took 0.45–2.6 s.
    The obvious `ffi.string` plus table-lookup version takes 0.29 s.
- **Where it loses.** Static Prela's design relies on the compiler inlining
  continuation closures. A tracing JIT can inline calls to closures that
  already exist, but not closures created inside the loop. CPS creates exactly
  those: each continuation captures the current row's values. Neither
  allocation sinking nor inlining gets a chance, because recording aborts
  before either.
- **What would be needed.** One option is to generate fused source per query
  and `load()` it. That was this experiment's original plan, and it was dropped
  to test the closure design directly. The other is to rework the engine so no
  continuation captures per-row state: pass `x`, `y` and `f` as extra arguments
  down every `probe` and `drive` call instead of closing over them, and hand
  tuples over as multiple values rather than tables. Both amount to doing by
  hand what rustc's monomorphization does automatically. By the criterion set
  for this experiment, that makes LuaJIT the wrong tool for a closure-composed
  Prela.

## Not done

- Only Q1, Q6, Q3, Q5, Q9 and Q18 are ported; the other 16 queries are not.
  - Q13 would need `opt`, which is not implemented.
  - Q7, Q19 and Q21 would need only the existing combinators, plus
    `count_distinct` written as a `fold` over per-group sets.
