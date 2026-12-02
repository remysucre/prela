# Prela in Rhombus, compiled through Chez

Queries are written in Rhombus with infix operators. At run time each query is staged into one Chez lambda of fused loops, and Racket CS's embedded Chez compiler (`vm-eval`) compiles it.

```rhombus
def summary:
  l.rows
    .with(l.shipdate <= 19980902)
    .group_by(l.returnflag & l.status)
    .select(l.quantity & l.extendedprice & l.discount & l.tax)
    .reduce(fun (qty, price, disc, tax):
              def disc_price = price * (1 - disc)
              [qty.sum(), price.sum(), disc_price.sum(), (disc_price * (1 + tax)).sum(),
               qty.avg(), price.avg(), disc.avg(), qty.count()])
```

Run with Racket v9.3 (which bundles Rhombus) on the `PATH`:

```
racket run.rkt [-n iters] q1 q3 q6 q9 q18
```

`PRELA_CACHE` overrides the cache directory, which defaults to `../cache`.

## The language (`prela.rhm`)

**Relations.** A relation is a `Rel` with the static engine's methods:
- `select`, `with`, `minus`, `group_by`, `flat` and `collect`;
- `filter`, `map` and `reduce`, which take a closure;
- `sum`, `avg`, `min`, `max` and `count`;
- `between`, `during` and `contains`;
- `rows`, `value` and `explain`, which print the generated code.

As in Rust, navigation is `select`, e.g. `l.order.select(order.date)`. There is no overloaded `.`.

**Operators.** The module redefines `+ - * / div mod < <= > >= == != && || !` and adds `&`.
- On relations and closure arguments they build the query; on other values they compute as usual.
- `&` pairs two relations, and as a filter it is a conjunction.
- `div` is integer division, because `//` starts a comment in Rhombus.
- Precedence uses Rhombus's named operator orders, so `l.shipdate > 19950315 & date < 19950315` parses as intended.
- **Caveat:** importing `prela.rhm` takes `&` away from Rhombus's call-site splicing (`f(& xs)`), and the plain-value `&&` and `||` evaluate both sides.

**Closures.** Closure arguments are `Scalar`s, with `sum`, `avg`, `min`, `max`, `count`, `contains` and `between`. `cond(c, a, b)` is the conditional.

**Schemas.** A schema (`tpch.rhm`) declares one namespace per table with the `table` macro. A table's columns are relations from row to value, `rows` maps each row to itself, and `ref t` types a foreign key.

## The backend (`prela/`, Racket)

- **`ir.rkt`:** a typed IR of relations and scalar expressions, checked as it is built, as in rust/dyn. A type is a list of component types, so tuples flatten.
- **`stage.rkt`:** the code generator.
  - It is the drive/probe evaluation of `rust/dyn/src/interp.rs`, run at code-generation time. Continuations receive *code* for values and return code, so the query always comes out as one set of fused loops.
  - A probe's code evaluates to "stop?", the interpreter's `ControlFlow`.
  - Ints and row ids are fixnums and floats are flonums. Strings are dictionary codes: comparing with a constant compares codes, and `contains` is evaluated once over the dictionary, leaving one table lookup per row.
  - Group and index keys are packed into one fixnum from their components' ranges: table sizes, dictionary sizes, column min/max, propagated through arithmetic.
  - Key domains of up to 65536 values use plain arrays; larger ones use the hash table in `runtime.ss`.
  - Accumulators are flvector/fxvector columns. `avg` is lowered to sum/count, and all counts share one counter.
- **`runtime.ss`:** the hash table and index chains, spliced into every generated lambda.
- **`store.rkt`:** loads columns lazily from the binary cache into fxvectors, flvectors and dictionary-encoded strings, and records each int column's range.
- **`api.rkt`:** the backend under Rhombus-friendly names.

## Results

SF1, Apple M5, seconds, best of 5.
- **Load** is the one-off column load each query triggers; columns already loaded by an earlier query aren't counted again.
- **Codegen** is staging.
- **Compile** is Chez compiling the lambda.
- **Run** is executing it.
- **Total** is the whole `run()`: building the query in Rhombus, staging, compiling, executing, sorting and formatting.

| Query | load | codegen | compile | run | total | Rust idiomatic | Rust optimized |
|---|---|---|---|---|---|---|---|
| Q1 | 0.25 | 0.0000 | 0.0013 | 0.019 | 0.020 | 0.068 | 0.018 |
| Q3 | 0.11 | 0.0000 | 0.0027 | 0.019 | 0.034 | 0.044 | 0.035 |
| Q6 | — | 0.0000 | 0.0007 | 0.015 | 0.016 | 0.009 | 0.008 |
| Q9 | 0.14 | 0.0117 | 0.0044 | 0.063 | 0.079 | 0.123 | 0.059 |
| Q18 | 0.08 | 0.0000 | 0.0028 | 0.109 | 0.112 | 0.100 | 0.049 |

- **Compile:** at most 5 ms. Codegen is negligible, except Q9's 12 ms, which evaluates `contains("green")` over the 200K part-name dictionary.
- **Q3:** 15 of its 34 ms are Rhombus sorting 11K result rows.
- **Q18:** aggregates 6M rows into 1.5M groups through the hash table, about 2× optimized Rust.

## Not done

- Only Q1, Q3, Q6, Q9 and Q18 are ported.
  - `union`, `inv`, `opt` and `count_distinct` are not implemented.
  - Comparing strings from different columns is not supported.
  - Keys must have known ranges; a float key is an error rather than a fallback.
- Generated code is compiled unsafe (optimize-level 3). A code-generation bug would be a crash, not an exception.
